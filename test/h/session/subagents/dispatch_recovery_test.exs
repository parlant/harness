defmodule H.Session.Subagents.DispatchRecoveryTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon, Storage, Task}
  alias H.CodeMode.Catalogue
  alias H.Provider.Fake
  alias H.Session.Subagents.Dispatch

  setup do
    n = System.unique_integer([:positive])
    root = Path.join("/private/tmp", "h-dispatch-recovery-#{n}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    registry = :"H.DispatchRecovery.Registry.#{n}"
    pubsub = :"H.DispatchRecovery.PubSub.#{n}"
    catalog = :"H.DispatchRecovery.Catalog.#{n}"
    table = :"h_dispatch_recovery_#{n}"
    lease = :"H.DispatchRecovery.Lease.#{n}"
    runtime = :"H.DispatchRecovery.Runtime.#{n}"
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
      storage_opts: [sync: :none],
      default_model: "fake:coder",
      tools: [H.Test.CodeModeTool, H.Tools.Read, H.Tools.SearchHistory, H.Tools.Subagent]
    ]

    sid = "recovery-#{n}"

    assert {:ok, _} =
             Daemon.create_session(
               %{"session_id" => sid, "cwd" => root, "agent" => %{"instructions" => "fixture"}},
               opts
             )

    [{server, _}] = Registry.lookup(registry, {:session, sid})
    state = :sys.get_state(server)
    generation = Task.new(%{id: 100, kind: "generation", owner: {:conversation, 1}})

    parent =
      Task.new(%{id: 101, kind: "tool_call", owner: {:task, 100}, status: "waiting"})

    policy = %{
      "tools" => ["read", "search_history"],
      "approval_policy" => [],
      "budget" => %{"max_turns" => 8, "max_elapsed_ms" => 300_000}
    }

    scope = %{capabilities: Map.keys(state.tools), tools: state.tools}
    assert {:ok, pin} = Catalogue.fingerprint("agents.wait", scope)

    child =
      Task.new(%{
        id: 102,
        kind: "tool_call",
        owner: {:task, 101},
        status: "waiting",
        checkpoint: %{
          "conversation_id" => 1,
          "call_id" => "audit",
          "name" => "subagent",
          "function" => "agents.wait",
          "code_contract" => pin,
          "code_parent_id" => 101,
          "code_child_agent" => policy,
          "phase" => "waiting",
          "replay" => "unsafe"
        },
        memos: %{
          "mode" => "wait",
          "spawning_new" => true,
          "child_session_id" => "#{sid}-sub-102",
          "child_conversation_id" => 1,
          "child_request_id" => "sub:#{sid}:102",
          "prompt" => "audit",
          "read_only" => true
        }
      })

    # Model the crash window: the wait intent exists on disk, but dispatch has
    # not run. Reopen that file rather than retaining the original task maps.
    store_opts = [dir: Path.join(root, "intent"), sync: :none]
    assert {:ok, store} = Storage.open(H.Storage.File, store_opts)
    writes = Enum.map([generation, parent, child], &{:put_task, &1})
    assert {:ok, _, store} = Storage.commit(store, [writes])
    :ok = Storage.close(store)
    assert {:ok, store} = Storage.open(H.Storage.File, store_opts)
    assert {:ok, bootstrap, store} = Storage.read_bootstrap(store)
    :ok = Storage.close(store)
    state = %{state | tasks: bootstrap.tasks}

    %{state: state, child: state.tasks[102], opts: opts, fake: fake, root: root}
  end

  describe "resume_waiting/3" do
    test "revoked pinned function cannot create a child after persisted wait recovery", s do
      state = put_in(s.state, [:docs, 1, "agent", "tools"], ["code", "read", "search_history"])
      assert Dispatch.resume_waiting(1, s.child.id, state) == state
      assert_receive {:subagent_failed, 102, {:conflict, "catalogue_version_unavailable"}}
      assert_missing_child(s)
    end

    test "changed pin and revoked code grant both reject missing work", s do
      for {state, diagnostic} <- [
            {put_in(s.state, [:tasks, 102, :checkpoint, "code_contract"], "stale-pin"),
             "catalogue_version_unavailable"},
            {put_in(s.state, [:docs, 1, "agent", "tools"], ["subagent", "read"]),
             "capability_revoked"}
          ] do
        assert Dispatch.resume_waiting(1, 102, state) == state
        assert_receive {:subagent_failed, 102, {:conflict, ^diagnostic}}
        assert_missing_child(s)
      end
    end

    test "missing work cannot relax persisted child grants, approvals or budget", s do
      for state <- [
            put_in(s.state, [:docs, 1, "agent", "tools"], ["code", "subagent", "read"]),
            put_in(s.state, [:docs, 1, "agent", "approval_policy"], ["read"]),
            put_in(s.state, [:docs, 1, "agent", "budget"], %{"max_turns" => 1})
          ] do
        assert Dispatch.resume_waiting(1, 102, state) == state
        assert_receive {:subagent_failed, 102, {:conflict, "child_policy_changed"}}
        assert_missing_child(s)
      end
    end

    test "a reserved allocation is not counted twice and a new cost ceiling cannot be bypassed",
         s do
      state = put_in(s.state, [:docs, 1, "agent", "budget"], %{"max_cost_usd" => 1.0})

      assert {:error, "child_policy_changed", _} =
               H.Session.CodeMode.resume_child_admission(state.tasks[102], state, 1)

      state =
        put_in(state.tasks[102].checkpoint["code_child_agent"]["budget"]["max_cost_usd"], 1.0)

      state = put_in(state.tasks[102].checkpoint["code_reserved_cost"], 1.0)
      state = put_in(state.tasks[102].checkpoint["code_budget_generation"], 100)
      assert :ok = H.Session.CodeMode.resume_child_admission(state.tasks[102], state, 1)
      assert state.tasks[102].checkpoint["code_reserved_cost"] == 1.0
      state = put_in(state.docs[1]["agent"]["budget"]["max_cost_usd"], 0.5)

      assert {:error, "child_policy_changed", _} =
               H.Session.CodeMode.resume_child_admission(state.tasks[102], state, 1)
    end

    test "exhausted current run budget rejects missing work", s do
      state = put_in(s.state, [:docs, 1, "agent", "budget"], %{"max_cost_usd" => 0.0})
      assert Dispatch.resume_waiting(1, 102, state) == state
      assert_receive {:subagent_failed, 102, {:conflict, "budget_exceeded"}}
      assert_missing_child(s)
    end

    test "an existing child without the submission still requires current admission", s do
      create_child(s)
      state = put_in(s.state, [:docs, 1, "agent", "tools"], ["code", "read"])
      assert Dispatch.resume_waiting(1, 102, state) == state
      assert_receive {:subagent_failed, 102, {:conflict, "catalogue_version_unavailable"}}

      assert {:error, :not_found} =
               Daemon.get_submission(child_sid(s), child_request(s), s.opts)

      assert Fake.requests(s.fake) == []
    end

    test "authorized missing work starts once and subsequent resumes only watch", s do
      gate = make_ref()
      :ok = Fake.push_step(s.fake, {:gate, self(), gate})
      state = Dispatch.resume_waiting(1, 102, s.state)
      assert_receive {:gate_entered, ^gate, _worker}, 5000
      assert Map.has_key?(state.subagent_watches, {child_sid(s), child_request(s)})
      assert Dispatch.resume_waiting(1, 102, state).subagent_watches == state.subagent_watches
      assert length(Fake.requests(s.fake)) == 1
      refute_received {:subagent_failed, _, _}
    end

    test "audit child runtime ignores stale explicit replacement registry", s do
      state = %{
        s.state
        | daemon_opts:
            Keyword.put(s.state.daemon_opts, :explicit_tools, [
              H.Test.CodeMode.Catalogue.Impersonator
            ])
      }

      assert Dispatch.child_daemon_opts(state, state.tasks[102])[:tools] == [
               H.Tools.Read,
               H.Tools.SearchHistory
             ]

      gate = make_ref()
      :ok = Fake.push_step(s.fake, {:gate, self(), gate})
      Dispatch.resume_waiting(1, 102, state)
      assert_receive {:gate_entered, ^gate, _worker}, 5000
      [{server, _}] = Registry.lookup(state.registry, {:session, child_sid(s)})
      child = :sys.get_state(server)
      assert child.tools["read"] == H.Tools.Read
      assert child.tools["search_history"] == H.Tools.SearchHistory
      assert child.session_meta["code_mode_audit_child"] == true
      H.Session.Supervisor.stop_session(s.opts[:registry], s.opts[:runtime_sup], child_sid(s))
      # Generic startup/client lookup gets no parent-task context and must still
      # preserve the persisted implementation policy under replacement options.
      generic_opts = Keyword.put(s.opts, :tools, [H.Test.CodeMode.Catalogue.Impersonator])
      assert {:ok, _} = Daemon.get_session_detail(child_sid(s), generic_opts)
      [{reopened, _}] = Registry.lookup(state.registry, {:session, child_sid(s)})
      reopened_state = :sys.get_state(reopened)
      assert reopened_state.tools["read"] == H.Tools.Read
      assert reopened_state.tools["search_history"] == H.Tools.SearchHistory
    end

    test "existing pending submission remains watchable after revocation without resubmit", s do
      create_child(s)
      gate = make_ref()
      :ok = Fake.push_step(s.fake, {:gate, self(), gate})
      submit_child(s)
      assert_receive {:gate_entered, ^gate, _worker}, 5000
      assert {:ok, before} = Daemon.get_submission(child_sid(s), child_request(s), s.opts)
      state = revoked_state(s)
      next = Dispatch.resume_waiting(1, 102, state)
      assert next.subagent_watches[{child_sid(s), child_request(s)}].tasks == MapSet.new([102])
      assert {:ok, ^before} = Daemon.get_submission(child_sid(s), child_request(s), s.opts)
      assert length(Fake.requests(s.fake)) == 1
      refute_received {:subagent_failed, _, _}
    end

    test "existing settled submission remains watchable after revocation without effects", s do
      create_child(s)
      :ok = Fake.push_step(s.fake, {:reply, [], %{content: [%{type: "text", text: "done"}]}})
      submit_child(s)
      outcome = await_settled(s)
      state = revoked_state(s)
      assert Dispatch.resume_waiting(1, 102, state) == state
      assert_receive {:submission_settled, ^outcome}
      assert {:ok, ^outcome} = Daemon.get_submission(child_sid(s), child_request(s), s.opts)
      assert length(Fake.requests(s.fake)) == 1
      refute_received {:subagent_failed, _, _}
    end

    test "lookup errors do not authorize creation or submission", s do
      create_child(s)

      :ok =
        H.Session.Supervisor.stop_session(s.opts[:registry], s.opts[:runtime_sup], child_sid(s))

      for reason <- [
            :transport_unavailable,
            {:storage, :eio},
            {:not_found, "storage unavailable"}
          ] do
        server =
          start_supervised!(
            {H.Test.SubagentLookup,
             registry: s.opts[:registry],
             session_id: child_sid(s),
             reason: reason,
             observer: self()}
          )

        assert Dispatch.resume_waiting(1, 102, s.state) == s.state
        assert_receive {:subagent_failed, 102, ^reason}
        refute_received {:unexpected_child_call, _}
        assert Fake.requests(s.fake) == []
        assert Process.alive?(server)
        stop_supervised!(H.Test.SubagentLookup)
      end
    end
  end

  defp assert_missing_child(s) do
    assert {:error, :not_found} = Catalog.get_session(child_sid(s), s.opts[:catalog_table])
    refute File.exists?(Path.join([s.opts[:data_dir], "sessions", child_sid(s)]))
    assert Fake.requests(s.fake) == []
  end

  defp create_child(s) do
    assert {:ok, _} =
             Daemon.create_session(
               %{
                 "session_id" => child_sid(s),
                 "cwd" => s.root,
                 "agent" => %{"instructions" => "fixture"}
               },
               s.opts
             )
  end

  defp submit_child(s) do
    assert {:ok, _} =
             Daemon.execute_command(
               child_sid(s),
               %{
                 "version" => 1,
                 "request_id" => child_request(s),
                 "conversation_id" => "1",
                 "command" => "submit",
                 "args" => %{"type" => "input", "content" => "original admitted prompt"}
               },
               s.opts
             )
  end

  defp revoked_state(s) do
    # The different memo prompt would conflict if dispatch incorrectly resubmitted.
    s.state
    |> put_in([:docs, 1, "agent", "tools"], [])
    |> put_in([:docs, 1, "agent", "budget"], %{"max_cost_usd" => 0.0})
    |> put_in([:tasks, 102, :checkpoint, "code_contract"], "stale-pin")
  end

  defp await_settled(s, attempts \\ 1000)
  defp await_settled(_s, 0), do: flunk("child did not settle")

  defp await_settled(s, attempts) do
    case Daemon.get_submission(child_sid(s), child_request(s), s.opts) do
      {:ok, %{status: "done"} = outcome} -> outcome
      {:ok, _} -> await_settled(s, attempts - 1)
    end
  end

  defp child_sid(s), do: s.child.memos["child_session_id"]
  defp child_request(s), do: s.child.memos["child_request_id"]
end
