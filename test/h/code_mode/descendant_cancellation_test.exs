defmodule H.CodeMode.DescendantCancellationTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon}
  alias H.Provider.Fake
  alias H.Session.CodeMode.LiveSubagents
  alias H.Session.Server

  setup do
    n = System.unique_integer([:positive])
    root = Path.join("/private/tmp", "h-descendant-cancel-#{n}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    registry = :"H.Descendant.Registry.#{n}"
    pubsub = :"H.Descendant.Pubsub.#{n}"
    catalog = :"H.Descendant.Catalog.#{n}"
    table = :"h_descendant_catalog_#{n}"
    lease = :"H.Descendant.Lease.#{n}"
    runtime = :"H.Descendant.Runtime.#{n}"
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: Path.join(root, "data"), name: catalog, table: table})
    start_supervised!({H.WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})
    fake = start_supervised!({Fake, script: []})

    opts = [
      registry: registry,
      pubsub: pubsub,
      catalog: catalog,
      catalog_table: table,
      workspace_lease: lease,
      runtime_sup: runtime,
      data_dir: Path.join(root, "data"),
      provider: Fake,
      provider_config: %{server: fake},
      storage_mod: H.Storage.File,
      storage_opts: [sync: :sync],
      default_model: "fake:coder"
    ]

    sid = "owned-child-#{n}"
    grand_sid = "grandchild-#{n}"

    for {id, parent} <- [{sid, nil}, {grand_sid, %{"session_id" => sid}}] do
      assert {:ok, _} =
               Daemon.create_session(
                 %{
                   "session_id" => id,
                   "cwd" => root,
                   "parent" => parent,
                   "agent" => %{"instructions" => "fixture"}
                 },
                 opts
               )
    end

    [{server, _}] = Registry.lookup(registry, {:session, sid})
    [{grand_server, _}] = Registry.lookup(registry, {:session, grand_sid})

    %{
      opts: opts,
      sid: sid,
      server: server,
      grand_sid: grand_sid,
      grand_server: grand_server,
      fake: fake,
      registry: registry,
      pubsub: pubsub
    }
  end

  for mode <- ["wait", "await"] do
    @mode mode
    test "exact cancellation through direct #{@mode} leaves a later active request alive", s do
      {tool, first} = park(s, @mode)
      gate(s.fake, "unrelated")
      assert {:ok, %{status: "queued"}} = submit_grandchild(s, "unrelated")

      # Fence the race: cancellation is queued before settlement reaches the
      # parked coordinator, but the grandchild has advanced by effect time.
      :sys.suspend(s.server)
      on_exit(fn -> if Process.alive?(s.server), do: :sys.resume(s.server) end)
      cancel = Task.async(fn -> cancel(s) end)

      await(fn ->
        {:messages, messages} = Process.info(s.server, :messages)
        Enum.any?(messages, &match?({:"$gen_call", _, {:code_subagent_target, _}}, &1))
      end)

      send(first, :release)
      assert_receive {:entered, "unrelated", unrelated}, 2000
      ref = Process.monitor(unrelated)
      :sys.resume(s.server)
      assert {:ok, _} = Task.await(cancel)
      await_cleanup(s, tool.id)

      assert {:ok, %{status: "done"}} =
               Server.get_submission_outcome(s.grand_server, tool.memos["child_request_id"])

      assert {:ok, %{status: "placed"}} =
               Server.get_submission_outcome(s.grand_server, "unrelated")

      assert Process.alive?(unrelated)
      refute_receive {:DOWN, ^ref, :process, ^unrelated, _}, 0
      assert_detached(s, tool)
    end

    test "ordinary abort through direct #{@mode} retains legacy propagation", s do
      {tool, grandchild} = park(s, @mode)
      ref = Process.monitor(grandchild)
      assert {:ok, _} = command(s, "stop", "abort", %{"reason" => "user_cancelled"})
      assert_receive {:DOWN, ^ref, :process, ^grandchild, _}, 2000

      assert {:ok, %{status: "unanswered", reason: "parent_aborted"}} =
               Server.get_submission_outcome(s.grand_server, tool.memos["child_request_id"])

      assert_detached(s, tool)
    end
  end

  test "direct await only detaches even while its observed request is active", s do
    {tool, grandchild} = park(s, "await")
    assert {:ok, _} = cancel(s)
    assert_detached(s, tool)
    refute LiveSubagents.pending?(:sys.get_state(s.server).tasks[tool.id])
    assert Process.alive?(grandchild)

    assert {:ok, %{status: "placed"}} =
             Server.get_submission_outcome(s.grand_server, "observed")
  end

  test "direct wait cancels its exact active request without a new ownership record", s do
    {tool, grandchild} = park(s, "wait")
    ref = Process.monitor(grandchild)
    assert {:ok, _} = cancel(s)
    assert_receive {:DOWN, ^ref, :process, ^grandchild, _}, 2000
    task = await_cleanup(s, tool.id)
    assert task.memos == Map.put(tool.memos, "code_subagent_cleanup", "done")

    assert {:ok, %{status: "unanswered", reason: "code_scope_closed"}} =
             Server.get_submission_outcome(s.grand_server, tool.memos["child_request_id"])

    assert_detached(s, tool)
  end

  test "direct wait withdraws only its queued request", s do
    gate(s.fake, "blocker")
    assert {:ok, _} = submit_grandchild(s, "blocker")
    assert_receive {:entered, "blocker", blocker}, 2000
    tool_turn(s, "wait")
    assert {:ok, _} = submit_owned(s)
    tool = waiting_tool(s)
    assert {:ok, %{status: "queued"}} = submit_grandchild(s, "unrelated")
    assert {:ok, _} = cancel(s)
    await_cleanup(s, tool.id)

    assert {:ok, %{status: "withdrawn"}} =
             Server.get_submission_outcome(s.grand_server, tool.memos["child_request_id"])

    assert {:ok, %{status: "queued"}} =
             Server.get_submission_outcome(s.grand_server, "unrelated")

    assert Process.alive?(blocker)
  end

  test "ambiguous direct wait fails closed rather than aborting a merged run", s do
    gate(s.fake, "blocker")
    assert {:ok, _} = submit_grandchild(s, "blocker")
    assert_receive {:entered, "blocker", blocker}, 2000
    tool_turn(s, "wait")
    assert {:ok, _} = submit_owned(s)
    tool = waiting_tool(s)
    assert {:ok, %{status: "queued"}} = submit_grandchild(s, "unrelated")
    gate(s.fake, "merged")
    send(blocker, :release)
    assert_receive {:entered, "merged", grandchild}, 2000

    state = :sys.get_state(s.grand_server)
    run = Enum.find(Map.values(state.tasks), &(&1.status == "running"))
    assert length(run.checkpoint["submission_ids"]) == 2
    refute run.checkpoint["isolated_submission"]

    assert {:ok, _} = cancel(s)

    await(fn ->
      jobs = Map.get(:sys.get_state(s.server), :code_subagent_cleanup_jobs, %{})
      Enum.any?(jobs, fn {_, job} -> is_nil(job.pid) and job.failures > 0 end)
    end)

    state = :sys.get_state(s.server)
    assert LiveSubagents.pending?(state.tasks[tool.id])
    assert H.Session.Server.State.derive_catalog_runtime(state).active
    assert Process.alive?(grandchild)

    assert {:ok, %{status: "placed"}} =
             Server.get_submission_outcome(s.grand_server, tool.memos["child_request_id"])
  end

  test "blocked exact descendant cleanup never blocks the coordinator and resumes after crash",
       s do
    {tool, grandchild} = park(s, "wait")
    :sys.suspend(s.grand_server)
    on_exit(fn -> if Process.alive?(s.grand_server), do: :sys.resume(s.grand_server) end)
    assert {:ok, _} = cancel(s)

    await(fn ->
      jobs = Map.get(:sys.get_state(s.server), :code_subagent_cleanup_jobs, %{})
      Enum.any?(jobs, fn {_, job} -> is_pid(job.pid) end)
    end)

    assert {:ok, _} = Server.get_seq(s.server)
    assert LiveSubagents.pending?(:sys.get_state(s.server).tasks[tool.id])

    ref = Process.monitor(s.server)
    Process.exit(s.server, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 2000

    next =
      await(fn ->
        case Registry.lookup(s.registry, {:session, s.sid}) do
          [{pid, _}] when pid != s.server -> pid
          _ -> nil
        end
      end)

    assert LiveSubagents.pending?(:sys.get_state(next).tasks[tool.id])
    ref = Process.monitor(grandchild)
    :sys.resume(s.grand_server)
    assert_receive {:DOWN, ^ref, :process, ^grandchild, _}, 2000
    task = await_cleanup(%{s | server: next}, tool.id)
    assert task.memos == Map.put(tool.memos, "code_subagent_cleanup", "done")
    assert length(Fake.requests(s.fake)) == 2
  end

  defp park(s, "await") do
    gate(s.fake, "observed")
    assert {:ok, _} = submit_grandchild(s, "observed")
    assert_receive {:entered, "observed", worker}, 2000
    tool_turn(s, "await")
    assert {:ok, _} = submit_owned(s)
    {waiting_tool(s), worker}
  end

  defp park(s, "wait") do
    tool_turn(s, "wait")
    gate(s.fake, "waited")
    assert {:ok, _} = submit_owned(s)
    assert_receive {:entered, "waited", worker}, 2000
    {waiting_tool(s), worker}
  end

  defp tool_turn(s, mode) do
    args = %{"mode" => mode, "session_id" => s.grand_sid, "prompt" => "work"}
    args = if mode == "await", do: Map.put(args, "request_id", "observed"), else: args

    Fake.push_step(
      s.fake,
      {:reply, [],
       %{
         content: [],
         tool_calls: [%{id: "direct", name: "subagent", arguments: args}],
         finish_reason: "tool_calls"
       }}
    )
  end

  defp waiting_tool(s) do
    await(fn ->
      s.server
      |> :sys.get_state()
      |> Map.fetch!(:tasks)
      |> Map.values()
      |> Enum.find(&(&1.kind == "tool_call" and &1.status == "waiting"))
    end)
  end

  defp assert_detached(s, tool) do
    state = :sys.get_state(s.server)
    assert state.tasks[tool.id].status == "terminal"
    assert state.subagent_watches == %{}
    refute {s.server, nil} in Registry.lookup(s.pubsub, {:submission_runtime, s.grand_sid})

    refute {s.server, nil} in Registry.lookup(
             s.pubsub,
             {:submission, s.grand_sid, tool.memos["child_request_id"]}
           )
  end

  defp await_cleanup(s, tid) do
    await(fn ->
      task = :sys.get_state(s.server).tasks[tid]
      if not LiveSubagents.pending?(task), do: task
    end)
  end

  defp submit_owned(s),
    do: Server.code_subagent_target(s.server, {:submit, identity(s), "owned", true})

  defp cancel(s), do: Server.code_subagent_target(s.server, {:cancel, identity(s)})

  defp identity(s),
    do: %{"session_id" => s.sid, "conversation_id" => 1, "request_id" => "owned"}

  defp submit_grandchild(s, rid) do
    Daemon.execute_command(
      s.grand_sid,
      %{
        "version" => 1,
        "request_id" => rid,
        "conversation_id" => 1,
        "command" => "submit",
        "args" => %{"type" => "input", "content" => rid, "when_busy" => "follow_up"}
      },
      s.opts
    )
  end

  defp command(s, rid, command, args) do
    Daemon.execute_command(
      s.sid,
      %{
        "version" => 1,
        "request_id" => rid,
        "conversation_id" => 1,
        "command" => command,
        "args" => args
      },
      s.opts
    )
  end

  defp gate(fake, label) do
    owner = self()

    Fake.push_step(fake, fn _request, _emit ->
      send(owner, {:entered, label, self()})
      receive do: (:release -> :ok)
      {:ok, %{content: [%{type: "text", text: label}], tool_calls: [], finish_reason: "stop"}}
    end)
  end

  defp await(fun) do
    deadline = System.monotonic_time(:millisecond) + 5000

    loop = fn loop ->
      case fun.() do
        value when value not in [nil, false] ->
          value

        _ ->
          assert System.monotonic_time(:millisecond) < deadline
          loop.(loop)
      end
    end

    loop.(loop)
  end
end
