defmodule H.Test.CodeModeSignalVm do
  @moduledoc false

  import ExUnit.Assertions

  alias H.{Daemon, Storage}
  alias H.Provider.Fake

  def run(mode) do
    Process.flag(:trap_exit, true)
    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:crypto)
    root = System.fetch_env!("H_SIGNAL_VM_ROOT")
    data_dir = Path.join(root, "data")
    cwd = Path.join(root, "work")

    children = [
      {H.StoreLock, data_dir: data_dir},
      Supervisor.child_spec({Registry, keys: :unique, name: H.Registry}, id: :registry),
      Supervisor.child_spec({Registry, keys: :duplicate, name: H.PubSub}, id: :pubsub),
      Supervisor.child_spec({Registry, keys: :unique, name: H.Test.SignalVmObservers},
        id: :observer
      ),
      {H.Catalog, data_dir: data_dir, name: H.Catalog, table: :h_catalog},
      {H.WorkspaceLease, name: H.WorkspaceLease},
      {DynamicSupervisor, strategy: :one_for_one, name: H.Session.RuntimeSupervisor},
      {Fake, name: H.Test.SignalVmFake, script: []}
    ]

    {:ok, sup} = Supervisor.start_link(children, strategy: :one_for_one)

    opts = [
      data_dir: data_dir,
      provider: Fake,
      provider_config: %{server: H.Test.SignalVmFake},
      storage_mod: H.Storage.File,
      storage_opts: [sync: :datasync],
      default_model: "fake:coder",
      tools: [H.Test.CodeModeSignalVmTool, H.Tools.WaitSignal]
    ]

    Registry.register(H.Test.SignalVmObservers, "signals-vm", nil)

    case mode do
      :consume -> consume(opts, cwd)
      :recover -> recover(opts, cwd)
    end

    Supervisor.stop(sup)
  end

  defp consume(opts, cwd) do
    :ok =
      Fake.push_step(
        H.Test.SignalVmFake,
        {:reply, [],
         %{
           content: [],
           finish_reason: "tool_calls",
           tool_calls: [
             %{id: "outer", name: "code", arguments: %{"source" => "fixture"}}
           ]
         }}
      )

    assert {:ok, _} =
             Daemon.create_session(
               %{
                 "session_id" => "signals-vm",
                 "cwd" => cwd,
                 "agent" => %{"instructions" => "fixture", "tools" => ["code", "wait_signal"]}
               },
               opts
             )

    assert {:ok, _} =
             Daemon.execute_command(
               "signals-vm",
               %{
                 "version" => 1,
                 "request_id" => "run",
                 "command" => "submit",
                 "conversation_id" => "1",
                 "args" => %{"type" => "input", "content" => "consume and wait"}
               },
               opts
             )

    assert_receive {:evaluator_started, worker}, 3000
    server = server()

    await(server, fn state ->
      match?([%{topic: "consume"}], Map.values(state.code_signal_waiters))
    end)

    assert {:ok, receipt} = Daemon.deliver_signal("signals-vm", signal(), opts)
    assert receipt.status == "delivered"
    assert_receive {:signal_observed, result, ^worker}, 3000
    assert result["value"]["request_id"] == "once"

    state =
      await(server, fn state ->
        match?([%{topic: "pending"}], Map.values(state.code_signal_waiters))
      end)

    assert Process.alive?(worker)
    assert state.held_leases == %{}
    assert map_size(state.workers) == 1
    assert length(Fake.requests(H.Test.SignalVmFake)) == 1
    {boot, entries, signals} = persisted(opts)
    [outer] = Enum.filter(Map.values(boot.tasks), &(&1.kind == "tool_call"))
    assert outer.status == "running"
    assert outer.checkpoint["name"] == "code"
    assert outer.checkpoint["replay"] == "unsafe"
    assert signals["records"]["once"]["consumed_by_task_id"] == to_string(outer.id)
    assert signals["unconsumed"] == %{}
    assert Enum.map(entries, & &1.kind) == ["user", "assistant"]
    IO.puts("READY:" <> System.pid())
    receive do: (:never -> :ok)
  end

  defp recover(opts, cwd) do
    {before, entries, signals} = persisted(opts)
    [outer] = Enum.filter(Map.values(before.tasks), &(&1.kind == "tool_call"))
    assert outer.status == "running"
    assert Enum.map(entries, & &1.kind) == ["user", "assistant"]
    assert signals["unconsumed"] == %{}
    assert signals["records"]["once"]["status"] == "delivered"
    assert File.read!(Path.join(cwd, "evaluator-runs")) == "run\n"

    :ok =
      Fake.push_step(
        H.Test.SignalVmFake,
        {:reply, [],
         %{
           content: [%{type: "text", text: "Recovered interrupted code"}],
           tool_calls: [],
           finish_reason: "stop"
         }}
      )

    assert :ok = Daemon.recover_active_sessions(opts)
    server = server()

    state =
      await(server, fn state ->
        state.workers == %{} and
          Enum.all?(state.tasks, fn {_, task} -> task.status == "terminal" end)
      end)

    assert state.code_signal_waiters == %{}
    assert state.wake_timers == %{}
    assert state.held_leases == %{}
    [request] = Fake.requests(H.Test.SignalVmFake)
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    assert result.name == "code"
    assert result.is_error
    assert inspect(result.content) =~ "interrupted"
    {boot, entries, recovered_signals} = persisted(opts)
    [done] = Enum.filter(Map.values(boot.tasks), &(&1.kind == "tool_call"))
    assert done.id == outer.id
    assert done.status == "terminal"
    assert done.outcome["diagnostic"] == "interrupted"
    assert recovered_signals == signals
    assert Enum.map(entries, & &1.kind) == ["user", "assistant", "tool_result", "assistant"]
    assert File.read!(Path.join(cwd, "evaluator-runs")) == "run\n"
    refute_received {:evaluator_started, _}

    # Redelivery retains the original durable receipt without requeueing.
    assert {:ok, receipt} = Daemon.deliver_signal("signals-vm", signal(), opts)
    assert receipt.status == "delivered"
    assert receipt.consumed_by_task_id == to_string(outer.id)
    assert receipt.signal_id == signals["records"]["once"]["id"]
    # The second pre-crash wait was ephemeral: a new delivery stays queued.
    assert {:ok, receipt} =
             Daemon.deliver_signal(
               "signals-vm",
               %{
                 "request_id" => "after-restart",
                 "topic" => "pending",
                 "payload" => nil
               },
               opts
             )

    assert receipt.status == "queued"
    assert receipt.consumed_by_task_id == nil
    state = :sys.get_state(server)
    assert state.code_signal_waiters == %{}

    assert state.signals["unconsumed"] == %{
             "pending" => [state.signals["records"]["after-restart"]]
           }

    assert File.read!(Path.join(cwd, "evaluator-runs")) == "run\n"
    assert length(Fake.requests(H.Test.SignalVmFake)) == 1
    IO.puts("RECOVERED:" <> System.pid())
  end

  defp signal,
    do: %{"request_id" => "once", "topic" => "consume", "payload" => %{"ready" => true}}

  defp server do
    [{server, _}] = Registry.lookup(H.Registry, {:session, "signals-vm"})
    server
  end

  defp persisted(opts) do
    {:ok, store} =
      H.Storage.File.open_read_only(dir: Path.join([opts[:data_dir], "sessions", "signals-vm"]))

    {:ok, boot, store} = Storage.read_bootstrap(store)
    {:ok, entries, store} = Storage.list_entries(store)
    {:ok, doc, store} = Storage.get_doc(store, {:session, "signals"})
    :ok = Storage.close(store)
    {boot, entries, H.Session.Signals.from_doc(doc)}
  end

  defp await(server, predicate),
    do: await(server, predicate, System.monotonic_time(:millisecond) + 3000)

  defp await(server, predicate, deadline) do
    state = :sys.get_state(server)

    cond do
      predicate.(state) ->
        state

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("session did not reach expected checkpoint")

      true ->
        await(server, predicate, deadline)
    end
  end
end
