defmodule H.CodeMode.VmRestartTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon, Storage, StoreLock, WorkspaceLease}
  alias H.Provider.Fake

  @tag timeout: 30_000
  test "SIGKILL preserves a plan's ambiguous unsafe effect and an independent parked signal plan" do
    id = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "h-code-vm-#{id}")
    data_dir = Path.join(root, "data")
    cwd = Path.join(root, "work")
    File.mkdir_p!(cwd)

    on_exit(fn ->
      File.rm(StoreLock.socket_path(data_dir))
      File.rm_rf!(root)
    end)

    unsafe_plan =
      plan([
        op("test.vm_write", %{"path" => "counter", "content" => "tick"}),
        op("test.vm_write", %{"path" => "never", "content" => "bad"})
      ])

    signal_plan =
      plan([
        op("signals.wait", %{"topic" => "after.restart"}),
        op("test.vm_write", %{"path" => "after-signal", "content" => "once"})
      ])

    port = start_vm(data_dir, cwd, unsafe_plan, signal_plan)
    {:os_pid, spawned_pid} = Port.info(port, :os_pid)

    # Own the child from spawn, including failures before READY. Never signal an
    # already-reaped PID (which could subsequently belong to an unrelated process).
    try do
      assert await_ready(port) == Integer.to_string(spawned_pid)
      assert {:error, :store_locked} = StoreLock.start_link(data_dir: data_dir)
      assert File.read!(Path.join(cwd, "counter")) == "tick"
      refute File.exists?(Path.join(cwd, "never"))
      refute File.exists?(Path.join(cwd, "after-signal"))

      {_, 0} = System.cmd("kill", ["-9", Integer.to_string(spawned_pid)])
      assert_receive {^port, {:exit_status, status}}, 5_000
      assert status != 0
      assert Port.info(port) == nil

      # Inspect the WAL before any coordinator can reconcile it. This proves
      # intent/ownership/plan were committed, but the executed write's result was not.
      {unsafe_boot, unsafe_entries} = persisted(data_dir, "unsafe")
      {parent, [effect, future]} = plan_tasks(unsafe_boot.tasks)
      assert parent.status == "waiting"
      assert parent.checkpoint["code_plan"] == unsafe_plan
      assert parent.checkpoint["code_results"] == []
      assert effect.owner == {:task, parent.id}
      assert effect.checkpoint["code_parent_id"] == parent.id
      assert effect.checkpoint["replay"] == "unsafe"
      assert effect.status == "running"
      assert is_integer(effect.checkpoint["attempt_id"])
      assert effect.outcome == nil
      assert future.owner == {:task, parent.id}
      assert future.checkpoint["code_parent_id"] == parent.id
      assert future.status == "pending"
      assert future.checkpoint["attempt_id"] == nil
      assert Enum.map(unsafe_entries, & &1.kind) == ["user", "assistant"]

      {signal_boot, signal_entries} = persisted(data_dir, "signal")
      {signal_parent, [wait, after_signal]} = plan_tasks(signal_boot.tasks)
      assert signal_parent.checkpoint["code_plan"] == signal_plan
      assert signal_parent.status == "waiting"
      assert wait.status == "waiting"
      assert wait.checkpoint["name"] == "wait_signal"
      assert after_signal.status == "pending"
      assert Enum.map(signal_entries, & &1.kind) == ["user", "assistant"]

      {opts, fake} = recovery_stack(data_dir, id)
      Registry.register(H.CodeMode.VmTestObservers, "unsafe", nil)
      Registry.register(H.CodeMode.VmTestObservers, "signal", nil)
      assert Registry.lookup(opts[:registry], {:session, "unsafe"}) == []
      assert Registry.lookup(opts[:registry], {:session, "signal"}) == []

      # Boot recovery, not a client lookup, must wake both catalog-active sessions.
      assert :ok = Daemon.recover_active_sessions(opts)
      [{unsafe_server, _}] = Registry.lookup(opts[:registry], {:session, "unsafe"})
      [{signal_server, _}] = Registry.lookup(opts[:registry], {:session, "signal"})
      await_terminal(unsafe_server)

      [request] = Fake.requests(fake)
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      assert result.name == "code"
      assert result.tool_call_id == "outer-unsafe"
      assert result.is_error
      value = JSON.decode!(hd(result.content).text)
      assert value["complete"] == false
      assert value["planned"] == 2
      assert [%{"diagnostic" => "interrupted", "is_error" => true}] = value["results"]

      {recovered, entries} = persisted(data_dir, "unsafe")
      {done_parent, [done_effect, skipped]} = plan_tasks(recovered.tasks)
      assert done_parent.id == parent.id
      assert done_parent.status == "terminal"
      assert done_parent.checkpoint["code_plan"] == unsafe_plan
      assert done_effect.id == effect.id
      assert done_effect.status == "terminal"
      assert done_effect.checkpoint["attempt_id"] == effect.checkpoint["attempt_id"]
      assert done_effect.outcome["diagnostic"] == "interrupted"
      assert skipped.id == future.id
      assert skipped.status == "terminal"

      assert skipped.outcome == %{
               "status" => "skipped",
               "is_error" => true,
               "diagnostic" => "upstream_failed"
             }

      assert skipped.checkpoint["attempt_id"] == nil

      assert Enum.map(entries, & &1.kind) == [
               "user",
               "assistant",
               "code_result",
               "tool_result",
               "assistant"
             ]

      [inner] = Enum.filter(entries, &(&1.kind == "code_result"))
      [outer] = Enum.filter(entries, &(&1.kind == "tool_result"))
      assert inner.data["tool_call_id"] == effect.checkpoint["call_id"]
      assert inner.data["diagnostic"] == "interrupted"
      assert inner.data["is_error"] == true
      assert outer.data["tool_call_id"] == "outer-unsafe"
      assert outer.data["diagnostic"] == "plan_failed"
      assert outer.data["details"]["code_value"] == value
      assert hd(value["results"])["entry_id"] == to_string(inner.id)
      assert hd(value["results"])["task_id"] == to_string(effect.id)
      assert File.read!(Path.join(cwd, "counter")) == "tick"
      refute File.exists?(Path.join(cwd, "never"))
      refute_received {:effect_written, "unsafe", _, _}

      # The other plan remains parked with no worker or lease until a new signal.
      parked = :sys.get_state(signal_server)
      assert parked.workers == %{}
      assert parked.held_leases == %{}
      assert parked.tasks[wait.id].status == "waiting"
      assert parked.tasks[signal_parent.id].checkpoint["code_plan"] == signal_plan
      assert parked.tasks[after_signal.id].status == "pending"
      refute File.exists?(Path.join(cwd, "after-signal"))

      assert {:ok, _} =
               Daemon.deliver_signal(
                 "signal",
                 %{
                   "request_id" => "wake",
                   "topic" => "after.restart",
                   "payload" => %{"ok" => true}
                 },
                 opts
               )

      assert_receive {:effect_written, "signal", "after-signal", worker}, 5_000
      send(worker, :finish)
      await_terminal(signal_server)
      assert File.read!(Path.join(cwd, "after-signal")) == "once"
      [^request, signal_request] = Fake.requests(fake)
      [signal_result] = Enum.filter(signal_request.messages, &(&1.role == "tool"))
      assert signal_result.name == "code"
      assert signal_result.tool_call_id == "outer-signal"
      refute signal_result.is_error

      assert %{
               "complete" => true,
               "planned" => 2,
               "results" => [
                 %{"function" => "signals.wait", "is_error" => false, "value" => signal_value},
                 %{"function" => "test.vm_write", "is_error" => false}
               ]
             } = JSON.decode!(hd(signal_result.content).text)

      assert signal_value["topic"] == "after.restart"
      assert signal_value["request_id"] == "wake"

      {signal_done, signal_done_entries} = persisted(data_dir, "signal")
      {done_signal_parent, done_signal_children} = plan_tasks(signal_done.tasks)
      assert done_signal_parent.id == signal_parent.id
      assert Enum.map(done_signal_children, & &1.id) == [wait.id, after_signal.id]
      assert Enum.count(signal_done_entries, &(&1.kind == "code_result")) == 2
      assert Enum.count(signal_done_entries, &(&1.kind == "tool_result")) == 1
      assert Fake.remaining(fake) == []

      for {sid, answer} <- [
            {"unsafe", "Recovered unsafe plan"},
            {"signal", "Resumed signal plan"}
          ] do
        assert {:ok, submission} = Daemon.get_submission(sid, "run", opts)
        assert submission.status == "done"
        assert submission.answer_text == answer
      end

      # A further close/open must neither duplicate evidence nor replay preparation,
      # children, or provider continuations after settlement.
      for {sid, expected_entries} <- [{"unsafe", entries}, {"signal", signal_done_entries}] do
        assert :ok = H.Session.Supervisor.stop_session(opts[:registry], opts[:runtime_sup], sid)
        assert {:ok, detail} = Daemon.get_session_detail(sid, opts)
        assert Enum.all?(detail.tasks, &(&1.status == "terminal"))
        {_, reopened_entries} = persisted(data_dir, sid)
        assert reopened_entries == expected_entries
        [{server, _}] = Registry.lookup(opts[:registry], {:session, sid})
        state = :sys.get_state(server)
        assert state.workers == %{}
        assert state.held_leases == %{}
      end

      assert length(Fake.requests(fake)) == 2
      assert File.read!(Path.join(cwd, "counter")) == "tick"
      assert File.read!(Path.join(cwd, "after-signal")) == "once"
      refute File.exists?(Path.join(cwd, "never"))
      refute_received {:effect_written, _, _, _}
    after
      stop_vm(port, spawned_pid)
    end
  end

  defp recovery_stack(data_dir, id) do
    registry = :"H.CodeVm.Registry.#{id}"
    pubsub = :"H.CodeVm.PubSub.#{id}"
    catalog = :"H.CodeVm.Catalog.#{id}"
    table = :"h_code_vm_catalog_#{id}"
    lease = :"H.CodeVm.Lease.#{id}"
    runtime = :"H.CodeVm.Runtime.#{id}"
    start_supervised!({StoreLock, data_dir: data_dir})
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Registry, keys: :unique, name: H.CodeMode.VmTestObservers})
    start_supervised!({Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

    fake =
      start_supervised!(
        {Fake,
         script: [
           {:reply, [], %{content: [%{type: "text", text: "Recovered unsafe plan"}]}},
           {:reply, [], %{content: [%{type: "text", text: "Resumed signal plan"}]}}
         ]}
      )

    opts = [
      registry: registry,
      pubsub: pubsub,
      catalog: catalog,
      catalog_table: table,
      workspace_lease: lease,
      runtime_sup: runtime,
      data_dir: data_dir,
      provider: Fake,
      provider_config: %{server: fake},
      storage_mod: H.Storage.File,
      storage_opts: [sync: :datasync],
      default_model: "fake:coder",
      tools: [H.Test.CodeModeTool, H.Test.CodeModeVmWrite, H.Tools.WaitSignal]
    ]

    {opts, fake}
  end

  defp start_vm(data_dir, cwd, unsafe_plan, signal_plan) do
    script = """
    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:crypto)
    data_dir = System.fetch_env!("H_TEST_DATA_DIR")
    cwd = System.fetch_env!("H_TEST_CWD")
    children = [
      {H.StoreLock, data_dir: data_dir},
      Supervisor.child_spec({Registry, keys: :unique, name: H.Registry}, id: :registry),
      Supervisor.child_spec({Registry, keys: :duplicate, name: H.PubSub}, id: :pubsub),
      Supervisor.child_spec({Registry, keys: :unique, name: H.CodeMode.VmTestObservers}, id: :observers),
      {H.Catalog, data_dir: data_dir, name: H.Catalog, table: :h_catalog},
      {H.WorkspaceLease, name: H.WorkspaceLease},
      {DynamicSupervisor, strategy: :one_for_one, name: H.Session.RuntimeSupervisor},
      {H.Provider.Fake, name: H.CodeVm.Fake, script: []}
    ]
    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
    opts = [
      data_dir: data_dir, provider: H.Provider.Fake,
      provider_config: %{server: H.CodeVm.Fake}, storage_mod: H.Storage.File,
      storage_opts: [sync: :datasync], default_model: "fake:coder",
      tools: [H.Test.CodeModeTool, H.Test.CodeModeVmWrite, H.Tools.WaitSignal]
    ]

    for {sid, plan} <- #{inspect([{"unsafe", unsafe_plan}, {"signal", signal_plan}], limit: :infinity)} do
      Registry.register(H.CodeMode.VmTestObservers, sid, nil)
      :ok = H.Provider.Fake.push_step(H.CodeVm.Fake, {:reply, [], %{
        content: [], finish_reason: "tool_calls", tool_calls: [
          %{id: "outer-" <> sid, name: "code", arguments: %{"source" => "plan", "input" => plan}}
        ]
      }})
      {:ok, _} = H.Daemon.create_session(%{
        "session_id" => sid, "cwd" => cwd, "agent" => %{"instructions" => "fixture"}
      }, opts)
      {:ok, _} = H.Daemon.execute_command(sid, %{
        "version" => 1, "request_id" => "run", "command" => "submit", "conversation_id" => "1",
        "args" => %{"type" => "input", "content" => "execute the plan"}
      }, opts)
      [{server, _}] = Registry.lookup(H.Registry, {:session, sid})
      if sid == "unsafe" do
        receive do
          {:effect_written, "unsafe", "counter", worker} -> true = Process.alive?(worker)
        after
          5_000 -> raise "unsafe effect never reached its result gate"
        end
        state = :sys.get_state(server)
        1 = map_size(state.workers)
        1 = map_size(state.held_leases)
      else
        deadline = System.monotonic_time(:millisecond) + 5_000
        await = fn await ->
          state = :sys.get_state(server)
          parked? = Enum.any?(state.tasks, fn {_, t} ->
            t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
          end)
          cond do
            parked? ->
              0 = map_size(state.workers)
              0 = map_size(state.held_leases)
            System.monotonic_time(:millisecond) >= deadline -> raise "signal never parked"
            true -> await.(await)
          end
        end
        await.(await)
      end
    end
    2 = length(H.Provider.Fake.requests(H.CodeVm.Fake))
    IO.puts("READY:" <> System.pid())
    receive do
      :never -> :ok
    end
    """

    executable = System.find_executable("elixir")
    assert is_binary(executable)

    paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.filter(&File.dir?/1)
      |> Enum.flat_map(&["-pa", &1])

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      {:line, 4096},
      {:args, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script]},
      {:env,
       [
         {~c"H_TEST_DATA_DIR", String.to_charlist(data_dir)},
         {~c"H_TEST_CWD", String.to_charlist(cwd)}
       ]}
    ])
  end

  defp await_ready(port) do
    await_ready(port, System.monotonic_time(:millisecond) + 10_000, [])
  end

  defp await_ready(port, deadline, output) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, {:eol, "READY:" <> pid}}} ->
        pid

      {^port, {:data, {_, line}}} ->
        await_ready(port, deadline, [line | output])

      {^port, {:exit_status, status}} ->
        flunk("child exited #{status}: #{inspect(Enum.reverse(output))}")
    after
      remaining -> flunk("child never reached READY: #{inspect(Enum.reverse(output))}")
    end
  end

  defp stop_vm(port, pid) do
    if Port.info(port) != nil do
      System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        5_000 -> if Port.info(port) != nil, do: Port.close(port)
      end
    end
  end

  defp persisted(data_dir, sid) do
    {:ok, store} = H.Storage.File.open_read_only(dir: Path.join([data_dir, "sessions", sid]))
    {:ok, boot, store} = Storage.read_bootstrap(store)
    {:ok, entries, store} = Storage.list_entries(store)
    :ok = Storage.close(store)
    {boot, entries}
  end

  defp plan_tasks(tasks) do
    [parent] = Enum.filter(Map.values(tasks), &(&1.checkpoint["code_plan"] != nil))
    {parent, Enum.map(parent.checkpoint["code_child_ids"], &Map.fetch!(tasks, &1))}
  end

  defp await_terminal(server) do
    await_terminal(server, System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_terminal(server, deadline) do
    state = :sys.get_state(server)

    cond do
      Enum.all?(state.tasks, fn {_, task} -> task.status == "terminal" end) and
          state.workers == %{} ->
        assert state.held_leases == %{}
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("session did not settle: #{inspect(state.tasks)}")

      true ->
        await_terminal(server, deadline)
    end
  end

  defp plan(operations),
    do: %{
      "type" => "h.code.plan",
      "version" => 1,
      "operations" => operations,
      "on_error" => "stop"
    }

  defp op(function, arguments), do: %{"function" => function, "arguments" => arguments}
end
