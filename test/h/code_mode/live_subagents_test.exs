defmodule H.CodeMode.LiveSubagentsTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon, Storage, Task}
  alias H.Provider.Fake
  alias H.Session.CodeMode.LiveSubagents
  alias H.Session.Server

  setup_all do
    start_supervised!({Registry, keys: :unique, name: H.Test.LiveSubagentObservers})
    :ok
  end

  setup do
    n = System.unique_integer([:positive])
    root = Path.join("/private/tmp", "h-live-owned-#{n}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    registry = :"H.Owned.Registry.#{n}"
    pubsub = :"H.Owned.Pubsub.#{n}"
    catalog = :"H.Owned.Catalog.#{n}"
    table = :"h_owned_catalog_#{n}"
    lease = :"H.Owned.Lease.#{n}"
    runtime = :"H.Owned.Runtime.#{n}"
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: Path.join(root, "data"), name: catalog, table: table})
    start_supervised!({H.WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

    fake =
      start_supervised!(
        {Fake,
         script: [
           {:reply, [],
            %{
              content: [],
              tool_calls: [%{id: "outer", name: "code", arguments: %{"source" => "fixture"}}],
              finish_reason: "tool_calls"
            }}
         ]}
      )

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
      default_model: "fake:coder",
      tools: [H.Test.LiveSubagentTool, H.Tools.Read, H.Tools.Write, H.Tools.Subagent]
    ]

    sid = "owned-#{n}"
    Registry.register(H.Test.LiveSubagentObservers, sid, nil)

    assert {:ok, _} =
             Daemon.create_session(
               %{"session_id" => sid, "cwd" => root, "agent" => %{"instructions" => "fixture"}},
               opts
             )

    [{server, _}] = Registry.lookup(registry, {:session, sid})

    assert {:ok, _} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "outer-run",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "input", "content" => "run"}
               },
               opts
             )

    assert_receive {:outer_ready, worker}, 2000
    state = :sys.get_state(server)
    {attempt, handle} = Enum.find(state.workers, fn {_, w} -> w.pid == worker end)

    fence = %{
      server: server,
      incarnation: state.incarnation,
      task_id: handle.task_id,
      attempt_id: attempt
    }

    %{
      opts: opts,
      sid: sid,
      server: server,
      fake: fake,
      registry: registry,
      worker: worker,
      fence: fence,
      table: table
    }
  end

  test "wait owns only IDs before admission and parent crash cancels without replay", s do
    owner = self()
    gate(s.fake, "child")

    send(
      s.worker,
      {:invoke, fn -> LiveSubagents.call(s.fence, %{"mode" => "wait", "prompt" => "child"}) end}
    )

    assert_receive {:entered, "child", child}, 2000
    child_ref = Process.monitor(child)
    state = :sys.get_state(s.server)
    [record] = state.tasks[s.fence.task_id].memos["code_subagent_ownership"]

    assert Map.keys(record) |> Enum.sort() == [
             "cleanup",
             "conversation_id",
             "request_id",
             "session_id"
           ]

    assert record["cleanup"] == "pending"
    # Interrupted unsafe code may cause a parent model continuation, never JS replay.
    Fake.push_step(s.fake, fn _, _ ->
      send(owner, :parent_continued)
      {:ok, %{content: [%{type: "text", text: "interrupted"}]}}
    end)

    next = crash(s)
    assert_receive {:DOWN, ^child_ref, :process, ^child, _}, 3000

    state =
      await(fn ->
        st = :sys.get_state(next)
        if not LiveSubagents.pending?(st.tasks[s.fence.task_id]), do: st
      end)

    assert state.tasks[s.fence.task_id].status == "terminal"

    assert {:ok, %{status: "unanswered", reason: "code_scope_closed"}} =
             Daemon.get_submission(record["session_id"], record["request_id"], s.opts)

    children =
      Enum.filter(Catalog.list_sessions(s.table), &(get_in(&1, [:parent, :session_id]) == s.sid))

    assert length(children) == 1
    refute_receive {:outer_ready, _}, 0
  end

  test "start hands off work and await observes without durable ownership", s do
    owner = self()
    gate(s.fake, "background")

    send(
      s.worker,
      {:invoke,
       fn ->
         {:ok, output} =
           LiveSubagents.call(s.fence, %{
             "mode" => "start",
             "prompt" => "background",
             "read_only" => true
           })

         send(owner, {:started, output})
         receive do: (:observe -> :ok)

         LiveSubagents.call(s.fence, %{
           "mode" => "await",
           "session_id" => output.details["session_id"],
           "request_id" => output.details["request_id"]
         })
       end}
    )

    assert_receive {:entered, "background", child}, 2000
    assert_receive {:started, output}, 2000
    assert output.details["conversation_id"] == "1"
    state = :sys.get_state(s.server)
    refute LiveSubagents.pending?(state.tasks[s.fence.task_id])
    [{child_server, _}] = Registry.lookup(s.registry, {:session, output.details["session_id"]})
    child_state = :sys.get_state(child_server)
    assert child_state.docs[1]["agent"]["tools"] == ["read", "search_history"]
    send(s.worker, :observe)
    :sys.get_state(s.server)

    assert {:ok, _} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "stop",
                 "conversation_id" => 1,
                 "command" => "abort",
                 "args" => %{}
               },
               s.opts
             )

    assert Process.alive?(child)

    assert {:ok, %{status: "placed"}} =
             Daemon.get_submission(
               output.details["session_id"],
               output.details["request_id"],
               s.opts
             )

    refute LiveSubagents.pending?(:sys.get_state(s.server).tasks[s.fence.task_id])
  end

  test "recovery of terminal ownership before admission tombstones without submitting", s do
    args = %{"mode" => "wait", "prompt" => "never submitted"}
    owner = self()

    send(
      s.worker,
      {:invoke,
       fn ->
         {:ok, plan} = Server.code_subagent(s.server, {:prepare, s.fence, args})
         {:ok, _} = Daemon.create_session(plan.create_params, plan.opts)
         {:ok, _} = Server.code_subagent(s.server, {:own, s.fence, args, plan.identity})
         send(owner, {:owned, plan.identity})
         receive do: (:never -> :ok)
       end}
    )

    assert_receive {:owned, identity}, 2000
    # Persist a terminal outer before coordinator death: cleanup must survive it.
    :sys.replace_state(s.server, fn state ->
      task =
        Task.abort(state.tasks[s.fence.task_id], "interrupted", System.system_time(:millisecond))

      {:ok, %{seqs: [seq]}, store} = Storage.commit(state.store, [[{:put_task, task}]])
      %{state | tasks: Map.put(state.tasks, task.id, task), store: store, seq: seq}
    end)

    assert H.Session.Server.State.derive_catalog_runtime(:sys.get_state(s.server)).active
    Fake.push_step(s.fake, {:reply, [], %{content: [%{type: "text", text: "done"}]}})
    next = crash(s)
    await(fn -> not LiveSubagents.pending?(:sys.get_state(next).tasks[s.fence.task_id]) end)

    assert {:ok, %{status: "withdrawn"}} =
             Daemon.get_submission(identity["session_id"], identity["request_id"], s.opts)

    [{child, _}] = Registry.lookup(s.registry, {:session, identity["session_id"]})

    assert {:error, {:conflict, _}} =
             Server.code_subagent_target(child, {:submit, identity, "late", true})

    assert Enum.all?(Fake.requests(s.fake), fn req ->
             not String.contains?(inspect(req.messages), "never submitted")
           end)
  end

  test "explicit await and stale authority fail before child creation", s do
    owner = self()

    send(
      s.worker,
      {:invoke,
       fn ->
         send(
           owner,
           {:invalid,
            LiveSubagents.call(s.fence, %{"mode" => "await", "session_id" => "unknown"})}
         )

         send(
           owner,
           {:stale,
            LiveSubagents.call(%{s.fence | incarnation: -1}, %{"mode" => "wait", "prompt" => "no"})}
         )

         receive do: (:never -> :ok)
       end}
    )

    assert_receive {:invalid, {:error, "invalid_arguments", _}}, 2000
    assert_receive {:stale, {:error, "stale_invocation", _}}, 2000
    assert length(Catalog.list_sessions(s.table)) == 1
  end

  test "cleanup persists retry obligation when target is unavailable and parent remains responsive",
       s do
    args = %{"mode" => "wait", "prompt" => "never submitted"}
    owner = self()

    send(
      s.worker,
      {:invoke,
       fn ->
         {:ok, plan} = Server.code_subagent(s.server, {:prepare, s.fence, args})
         {:ok, _} = Daemon.create_session(plan.create_params, plan.opts)
         {:ok, _} = Server.code_subagent(s.server, {:own, s.fence, args, plan.identity})
         send(owner, {:owned, plan.identity})
         receive do: (:never -> :ok)
       end}
    )

    assert_receive {:owned, identity}, 2000
    [{child, _}] = Registry.lookup(s.registry, {:session, identity["session_id"]})
    :sys.suspend(child)
    on_exit(fn -> if Process.alive?(child), do: :sys.resume(child) end)

    assert {:ok, _} =
             Daemon.execute_command(
               s.sid,
               %{
                 "version" => 1,
                 "request_id" => "stop",
                 "conversation_id" => 1,
                 "command" => "abort",
                 "args" => %{}
               },
               s.opts
             )

    state =
      await(fn ->
        st = :sys.get_state(s.server)
        if map_size(Map.get(st, :code_subagent_cleanup_jobs, %{})) > 0, do: st
      end)

    assert LiveSubagents.pending?(state.tasks[s.fence.task_id])
    assert H.Session.Server.State.derive_catalog_runtime(state).active
    assert {:ok, _} = Server.get_seq(s.server)
    assert :sys.get_state(s.server).tasks[s.fence.task_id].status == "terminal"
    :sys.resume(child)
    await(fn -> not LiveSubagents.pending?(:sys.get_state(s.server).tasks[s.fence.task_id]) end)
  end

  test "ownership bound, inherited child budget, and execute authorization at call 256", s do
    owner = self()

    :sys.replace_state(s.server, fn state ->
      state = put_in(state.workers[s.fence.attempt_id].code_mode_calls, 256)
      put_in(state.docs[1]["agent"]["budget"], %{"max_turns" => 2})
    end)

    args = %{"mode" => "wait", "prompt" => "bounded"}

    send(
      s.worker,
      {:invoke,
       fn ->
         {:ok, plan} = Server.code_subagent(s.server, {:prepare, s.fence, args})
         send(owner, {:plan, plan})
         receive do: (:own -> :ok)

         send(
           owner,
           {:capacity, Server.code_subagent(s.server, {:own, s.fence, args, plan.identity})}
         )

         receive do: (:never -> :ok)
       end}
    )

    assert_receive {:plan, plan}, 2000
    assert plan.create_params["agent"]["budget"] == %{"max_turns" => 2}

    :sys.replace_state(s.server, fn state ->
      records = List.duplicate(Map.put(plan.identity, "cleanup", "done"), 32)
      put_in(state.tasks[s.fence.task_id].memos["code_subagent_ownership"], records)
    end)

    send(s.worker, :own)
    assert_receive {:capacity, {:error, "child_limit", _}}, 2000
    assert :sys.get_state(s.server).workers[s.fence.attempt_id].code_mode_calls == 256
  end

  test "cleanup runs four targets concurrently and acknowledges healthy targets incrementally",
       s do
    owner = self()
    args = %{"mode" => "wait", "prompt" => "not admitted"}

    send(
      s.worker,
      {:invoke,
       fn ->
         identities =
           for _ <- 1..6 do
             {:ok, plan} = Server.code_subagent(s.server, {:prepare, s.fence, args})
             {:ok, _} = Daemon.create_session(plan.create_params, plan.opts)
             {:ok, _} = Server.code_subagent(s.server, {:own, s.fence, args, plan.identity})
             plan.identity
           end

         send(owner, {:identities, identities})
         receive do: (:never -> :ok)
       end}
    )

    assert_receive {:identities, identities}, 2000
    # Records are prepended: suspend the first three dispatched targets.
    suspended =
      identities
      |> Enum.reverse()
      |> Enum.take(3)
      |> Enum.map(fn identity ->
        [{pid, _}] = Registry.lookup(s.registry, {:session, identity["session_id"]})
        :sys.suspend(pid)
        pid
      end)

    on_exit(fn ->
      Enum.each(suspended, fn pid -> if Process.alive?(pid), do: :sys.resume(pid) end)
    end)

    # Revocation closes scope without waiting for outer tool completion.
    :sys.replace_state(s.server, &put_in(&1.docs[1]["agent"]["tools"], ["code"]))
    send(s.server, :code_subagent_cleanup)

    state =
      await(fn ->
        state = :sys.get_state(s.server)
        records = state.tasks[s.fence.task_id].memos["code_subagent_ownership"]
        if Enum.count(records, &(&1["cleanup"] == "done")) >= 3, do: state
      end)

    assert Process.alive?(s.worker)
    jobs = Map.values(state.code_subagent_cleanup_jobs)
    assert Enum.count(jobs, &is_pid(&1.pid)) <= 4

    assert Enum.count(
             state.tasks[s.fence.task_id].memos["code_subagent_ownership"],
             &(&1["cleanup"] == "pending")
           ) == 3

    Enum.each(suspended, &:sys.resume/1)
    await(fn -> not LiveSubagents.pending?(:sys.get_state(s.server).tasks[s.fence.task_id]) end)
  end

  test "failed target gets runtime backoff and admission counts all session obligations", s do
    state = :sys.get_state(s.server)

    record = %{
      "session_id" => "missing-child",
      "conversation_id" => 1,
      "request_id" => "missing",
      "cleanup" => "pending"
    }

    task =
      Task.new(%{
        id: 90000,
        kind: "tool_call",
        owner: {:conversation, 1},
        status: "terminal",
        checkpoint: %{"name" => "code", "conversation_id" => 1},
        memos: %{"code_subagent_ownership" => [record]}
      })

    state = %{state | tasks: Map.put(state.tasks, task.id, task)}
    state = LiveSubagents.cleanup(Map.put(state, :code_subagent_cleanup_timer, nil))
    assert_receive {:code_subagent_cleaned, inc, results}, 2000
    state = LiveSubagents.cleaned(inc, results, state)
    key = {task.id, record}
    assert state.code_subagent_cleanup_jobs[key].failures == 1
    assert state.code_subagent_cleanup_jobs[key].next_at > System.monotonic_time(:millisecond)
    assert state.code_subagent_cleanup_jobs[key].pid == nil
    next = LiveSubagents.cleanup(state)
    assert next.code_subagent_cleanup_jobs[key] == state.code_subagent_cleanup_jobs[key]
    # Use completed outer records in other tasks to prove the session cap is
    # independent of the current outer invocation's 32-record bound.
    :sys.replace_state(s.server, fn state ->
      task = %{task | memos: %{"code_subagent_ownership" => List.duplicate(record, 128)}}
      %{state | tasks: Map.put(state.tasks, task.id, task)}
    end)

    owner = self()

    send(
      s.worker,
      {:invoke,
       fn ->
         send(
           owner,
           {:bounded,
            Server.code_subagent(
              s.server,
              {:prepare, s.fence, %{"mode" => "wait", "prompt" => "no"}}
            )}
         )

         receive do: (:never -> :ok)
       end}
    )

    assert_receive {:bounded, {:error, "session_child_limit", _}}, 2000
  end

  test "ambiguous ownership completion write stops acknowledgment reduction immediately", s do
    state = :sys.get_state(s.server)

    record = %{
      "session_id" => "child",
      "conversation_id" => 1,
      "request_id" => "request",
      "cleanup" => "pending"
    }

    task = %{state.tasks[s.fence.task_id] | memos: %{"code_subagent_ownership" => [record]}}
    key = {task.id, record}
    token = make_ref()

    state = %{
      state
      | store: {H.Test.OwnershipFailingStore, self()},
        tasks: Map.put(state.tasks, task.id, task)
    }

    state =
      Map.put(state, :code_subagent_cleanup_jobs, %{
        key => %{pid: nil, token: token, failures: 0, next_at: 0}
      })

    next =
      LiveSubagents.cleaned(state.incarnation, [{key, token, true}, {key, token, true}], state)

    assert next.storage_failed
    assert_receive :ownership_commit_attempt
    refute_receive :ownership_commit_attempt, 0
    assert_receive {:stop_storage_failed, :ambiguous_write}
    assert LiveSubagents.pending?(next.tasks[task.id])
    assert LiveSubagents.cleaned(state.incarnation, [{key, token, true}], next) == next
    refute_receive :ownership_commit_attempt, 0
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

  defp crash(s) do
    ref = Process.monitor(s.server)
    Process.exit(s.server, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 2000

    await(fn ->
      case Registry.lookup(s.registry, {:session, s.sid}) do
        [{pid, _}] when pid != s.server -> pid
        _ -> nil
      end
    end)
  end
end
