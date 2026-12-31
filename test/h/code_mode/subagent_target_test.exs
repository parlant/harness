defmodule H.CodeMode.SubagentTargetTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon}
  alias H.Provider.Fake
  alias H.Session.Server

  setup do
    n = System.unique_integer([:positive])
    root = Path.join("/private/tmp", "h-subtarget-#{n}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    registry = :"H.Target.Registry.#{n}"
    pubsub = :"H.Target.Pubsub.#{n}"
    catalog = :"H.Target.Catalog.#{n}"
    table = :"h_target_catalog_#{n}"
    lease = :"H.Target.Lease.#{n}"
    runtime = :"H.Target.Runtime.#{n}"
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

    sid = "target-#{n}"

    assert {:ok, _} =
             Daemon.create_session(
               %{"session_id" => sid, "cwd" => root, "agent" => %{"instructions" => "fixture"}},
               opts
             )

    [{server, _}] = Registry.lookup(registry, {:session, sid})
    %{opts: opts, sid: sid, server: server, fake: fake, registry: registry}
  end

  test "a queued target submission from a dead callback is not admitted", s do
    :sys.suspend(s.server)
    on_exit(fn -> if Process.alive?(s.server), do: :sys.resume(s.server) end)
    caller = spawn(fn -> submit(s, "dead-owner", true) end)
    monitor = Process.monitor(caller)

    await(fn ->
      {:messages, messages} = Process.info(s.server, :messages)

      Enum.any?(messages, fn
        {:"$gen_call", {^caller, _}, {:code_subagent_target, _}} -> true
        _ -> false
      end)
    end)

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    :sys.resume(s.server)
    assert {:ok, _} = Server.get_seq(s.server)
    assert {:error, :not_found} = Server.get_submission_outcome(s.server, "dead-owner")
    assert Fake.requests(s.fake) == []
  end

  test "cancel before admission persists a tombstone across coordinator crash", s do
    identity = identity(s, "late")
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity})
    server = crash(s)

    assert {:error, {:conflict, _}} =
             Server.code_subagent_target(server, {:submit, identity, "never run", true})

    assert {:ok, %{status: "withdrawn"}} = Server.get_submission_outcome(server, "late")
    assert Fake.requests(s.fake) == []
  end

  test "queued cancellation withdraws only the exact request", s do
    gate(s.fake, "first")
    assert {:ok, _} = submit(s, "first", false)
    assert_receive {:entered, "first", worker}, 2000
    assert {:ok, %{status: "queued"}} = submit(s, "owned", true)
    assert {:ok, %{status: "queued"}} = submit(s, "later", false)
    ref = Process.monitor(worker)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert Process.alive?(worker)
    assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, "later")
    assert {:ok, %{status: "withdrawn"}} = Server.get_submission_outcome(s.server, "owned")
    refute_receive {:DOWN, ^ref, :process, ^worker, _}, 0
  end

  test "active cancellation never consumes unrelated queued followups or steer", s do
    gate(s.fake, "owned")
    assert {:ok, _} = submit(s, "owned", true)
    assert_receive {:entered, "owned", worker}, 2000
    assert {:ok, _} = submit(s, "later", false)

    assert {:ok, _} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "steer",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "input", "content" => "steer", "when_busy" => "steer"}
               },
               s.opts
             )

    ref = Process.monitor(worker)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 2000

    assert {:ok, %{status: "unanswered", reason: "code_scope_closed"}} =
             Server.get_submission_outcome(s.server, "owned")

    for id <- ["later", "steer"] do
      assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, id)
    end
  end

  test "settled request cancellation does not kill a later active run", s do
    gate(s.fake, "first")
    gate(s.fake, "second")
    assert {:ok, _} = submit(s, "first", true)
    assert_receive {:entered, "first", first}, 2000
    assert {:ok, _} = submit(s, "second", false)
    send(first, :release)
    assert_receive {:entered, "second", second}, 2000
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "first")})
    assert Process.alive?(second)
    assert {:ok, %{status: "placed"}} = Server.get_submission_outcome(s.server, "second")
  end

  test "queued isolated requests become separate runs and remain cancellable", s do
    gate(s.fake, "first")
    gate(s.fake, "owned")
    assert {:ok, _} = submit(s, "first", false)
    assert_receive {:entered, "first", first}, 2000
    assert {:ok, _} = submit(s, "owned", true)
    assert {:ok, _} = submit(s, "later", false)
    send(first, :release)
    assert_receive {:entered, "owned", owned}, 2000
    state = :sys.get_state(s.server)

    run =
      Enum.find(Map.values(state.tasks), &(&1.kind == "generation" and &1.status == "running"))

    assert run.checkpoint["isolated_submission"]
    assert length(run.checkpoint["submission_ids"]) == 1
    assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, "later")
    ref = Process.monitor(owned)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^owned, _}, 2000
  end

  test "target cancellation is idempotent and conversation mismatch fails closed", s do
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "missing")})
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "missing")})

    assert {:error, :target_mismatch} =
             Server.code_subagent_target(
               s.server,
               {:cancel, Map.put(identity(s, "missing"), "conversation_id", 2)}
             )
  end

  test "continue explicitly promotes isolated queued work without merging its receipt", s do
    gate(s.fake, "first")
    assert {:ok, _} = submit(s, "first", false)
    assert_receive {:entered, "first", _}, 2000
    gate(s.fake, "owned")
    assert {:ok, _} = submit(s, "owned", true)
    assert {:ok, _} = submit(s, "later", true)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "first")})

    assert {:ok, %{status: "done"}} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "continue",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "continue"}
               },
               s.opts
             )

    assert_receive {:entered, "owned", worker}, 2000
    assert {:ok, %{status: "placed"}} = Server.get_submission_outcome(s.server, "owned")
    assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, "later")
    state = :sys.get_state(s.server)

    run =
      Enum.find(Map.values(state.tasks), &(&1.kind == "generation" and &1.status == "running"))

    assert length(run.checkpoint["submission_ids"]) == 1
    ref = Process.monitor(worker)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 2000
  end

  test "isolated tool rounds do not absorb steering", s do
    owner = self()

    Fake.push_step(s.fake, fn _, _ ->
      send(owner, {:tool_turn, self()})
      receive do: (:release -> :ok)

      {:ok,
       %{
         content: [],
         tool_calls: [%{id: "r", name: "read", arguments: %{"path" => "missing"}}],
         finish_reason: "tool_calls"
       }}
    end)

    gate(s.fake, "second-turn")
    assert {:ok, _} = submit(s, "owned", true)
    assert_receive {:tool_turn, worker}, 2000

    assert {:ok, _} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "steer",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "input", "content" => "unrelated", "when_busy" => "steer"}
               },
               s.opts
             )

    send(worker, :release)
    assert_receive {:entered, "second-turn", second}, 2000
    assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, "steer")
    ref = Process.monitor(second)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^second, _}, 2000
  end

  test "exact active ownership survives target coordinator crash", s do
    gate(s.fake, "before")
    gate(s.fake, "recovered")
    assert {:ok, _} = submit(s, "owned", true)
    assert_receive {:entered, "before", _}, 2000
    server = crash(s)
    assert_receive {:entered, "recovered", worker}, 3000
    ref = Process.monitor(worker)
    assert {:ok, _} = Server.code_subagent_target(server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 2000
    assert {:ok, %{status: "unanswered"}} = Server.get_submission_outcome(server, "owned")
  end

  test "automatic compaction preserves isolation and cancellation targets its exact request", s do
    state = :sys.get_state(s.server)
    File.write!(Path.join(state.cwd, "large.txt"), String.duplicate("detail ", 2000))

    assert {:ok, %{seeded: 1}} =
             Server.seed_entries(s.server, [
               %{
                 "kind" => "user",
                 "data" => %{
                   "content" => [
                     %{"type" => "text", "text" => String.duplicate("history ", 8_250)}
                   ]
                 }
               }
             ])

    :sys.replace_state(s.server, fn state ->
      %{state | auto_compaction: %{default: 20_000}, compaction_keep_recent_chars: 1}
    end)

    Fake.push_step(
      s.fake,
      {:reply, [],
       %{
         content: [],
         tool_calls: [%{id: "r", name: "read", arguments: %{"path" => "large.txt"}}],
         finish_reason: "tool_calls"
       }}
    )

    gate(s.fake, "compaction")
    gate(s.fake, "resumed")
    assert {:ok, _} = submit(s, "owned", true)
    assert_receive {:entered, "compaction", compaction}, 2000
    state = :sys.get_state(s.server)

    assert Enum.any?(state.tasks, fn {_, task} ->
             task.kind == "compaction" and task.status == "running" and
               task.checkpoint["isolated_submission"]
           end)

    assert {:ok, _} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "steer",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "input", "content" => "unrelated", "when_busy" => "steer"}
               },
               s.opts
             )

    send(compaction, :release)
    assert_receive {:entered, "resumed", resumed}, 2000
    assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, "steer")
    ref = Process.monitor(resumed)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^resumed, _}, 2000
  end

  test "cancellation during active automatic compaction kills only that request", s do
    state = :sys.get_state(s.server)
    File.write!(Path.join(state.cwd, "large.txt"), String.duplicate("detail ", 2000))

    assert {:ok, %{seeded: 1}} =
             Server.seed_entries(s.server, [
               %{
                 "kind" => "user",
                 "data" => %{
                   "content" => [
                     %{"type" => "text", "text" => String.duplicate("history ", 8_250)}
                   ]
                 }
               }
             ])

    :sys.replace_state(s.server, fn state ->
      %{state | auto_compaction: %{default: 20_000}, compaction_keep_recent_chars: 1}
    end)

    Fake.push_step(
      s.fake,
      {:reply, [],
       %{
         content: [],
         tool_calls: [%{id: "r", name: "read", arguments: %{"path" => "large.txt"}}],
         finish_reason: "tool_calls"
       }}
    )

    gate(s.fake, "compaction")
    assert {:ok, _} = submit(s, "owned", true)
    assert_receive {:entered, "compaction", worker}, 2000
    assert {:ok, _} = submit(s, "later", true)
    ref = Process.monitor(worker)
    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 2000

    assert {:ok, %{status: "unanswered", reason: "code_scope_closed"}} =
             Server.get_submission_outcome(s.server, "owned")

    assert {:ok, %{status: "queued"}} = Server.get_submission_outcome(s.server, "later")
  end

  test "target cancellation promotes an already queued manual compaction", s do
    gate(s.fake, "owned")
    gate(s.fake, "manual")
    assert {:ok, _} = submit(s, "owned", true)
    assert_receive {:entered, "owned", _}, 2000
    # Give the queued compactor a valid history boundary, as a preceding tool
    # round would. No provider effect is introduced by this fixture append.
    :sys.replace_state(s.server, fn state ->
      {:ok, id, store} = H.Storage.mint_id(state.store)

      entry =
        H.Session.Server.State.build_entry(
          id,
          1,
          "assistant",
          %{"content" => [%{"type" => "text", "text" => "earlier answer"}]},
          System.system_time(:millisecond)
        )

      {:ok, _, store} = H.Storage.commit(store, [[{:append_entry, entry}]])

      state =
        H.Session.Server.State.record_entry(
          %{state | store: store, compaction_keep_recent_chars: 1},
          1,
          id
        )

      {:ok, id, store} = H.Storage.mint_id(state.store)

      entry =
        H.Session.Server.State.build_entry(
          id,
          1,
          "user",
          %{"content" => [%{"type" => "text", "text" => "next turn"}]},
          System.system_time(:millisecond)
        )

      {:ok, _, store} = H.Storage.commit(store, [[{:append_entry, entry}]])
      H.Session.Server.State.record_entry(%{state | store: store}, 1, id)
    end)

    {:ok, seq} = Server.get_seq(s.server)

    assert {:ok, _} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "compact",
                 "conversation_id" => 1,
                 "command" => "compact",
                 "args" => %{"expected_seq" => seq}
               },
               s.opts
             )

    assert {:ok, _} = Server.code_subagent_target(s.server, {:cancel, identity(s, "owned")})
    assert_receive {:entered, "manual", _}, 2000
    state = :sys.get_state(s.server)

    assert Enum.any?(state.tasks, fn {_, task} ->
             task.kind == "compaction" and task.status == "running"
           end)
  end

  defp await(predicate) do
    deadline = System.monotonic_time(:millisecond) + 5000

    poll = fn poll ->
      cond do
        predicate.() -> :ok
        System.monotonic_time(:millisecond) >= deadline -> flunk("condition did not become true")
        true -> poll.(poll)
      end
    end

    poll.(poll)
  end

  defp gate(fake, label) do
    owner = self()

    Fake.push_step(fake, fn _request, _emit ->
      send(owner, {:entered, label, self()})
      receive do: (:release -> :ok)
      {:ok, %{content: [%{type: "text", text: label}], tool_calls: [], finish_reason: "stop"}}
    end)
  end

  defp identity(s, rid), do: %{"session_id" => s.sid, "conversation_id" => 1, "request_id" => rid}

  defp submit(s, rid, owned?),
    do: Server.code_subagent_target(s.server, {:submit, identity(s, rid), rid, owned?})

  defp crash(s) do
    ref = Process.monitor(s.server)
    Process.exit(s.server, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 2000
    deadline = System.monotonic_time(:millisecond) + 5000

    await = fn await ->
      case Registry.lookup(s.registry, {:session, s.sid}) do
        [{pid, _}] when pid != s.server ->
          pid

        _ ->
          assert System.monotonic_time(:millisecond) < deadline
          await.(await)
      end
    end

    await.(await)
  end
end
