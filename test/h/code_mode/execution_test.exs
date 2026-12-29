defmodule H.CodeMode.ExecutionTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon}
  alias H.Provider.Fake

  setup_all do
    start_supervised!({Registry, keys: :unique, name: H.CodeMode.TestObservers})
    :ok
  end

  defp stack(plan, agent \\ %{}, extra_opts \\ []) do
    n = System.unique_integer([:positive])
    root = Path.join("/private/tmp", "h-code-plan-#{n}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    registry = :"H.Code.Registry.#{n}"
    pubsub = :"H.Code.Pubsub.#{n}"
    catalog = :"H.Code.Catalog.#{n}"
    table = :"h_code_catalog_#{n}"
    lease = :"H.Code.Lease.#{n}"
    runtime = :"H.Code.Runtime.#{n}"
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: Path.join(root, "data"), name: catalog, table: table})
    start_supervised!({H.WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})
    observer = self()
    {source, extra_opts} = Keyword.pop(extra_opts, :code_source, "plan")
    {harness_id, extra_opts} = Keyword.pop(extra_opts, :harness_id, "coding")

    fake =
      start_supervised!(
        {Fake,
         script: [
           {:reply, [],
            %{
              content: [],
              tool_calls: [
                %{id: "outer", name: "code", arguments: %{"source" => source, "input" => plan}}
              ],
              finish_reason: "tool_calls"
            }},
           fn request, _emit ->
             send(observer, {:final_request, request})

             {:ok,
              %{
                content: [%{type: "text", text: "done"}],
                tool_calls: [],
                finish_reason: "stop",
                usage: %{}
              }}
           end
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
      storage_opts: [sync: :none],
      default_model: "fake:coder",
      tools: [
        H.Test.CodeModeTool,
        H.Tools.Read,
        H.Tools.Write,
        H.Tools.WaitSignal,
        H.Tools.SearchHistory,
        H.Tools.Subagent
      ]
    ]

    opts = Keyword.merge(opts, extra_opts)
    sid = "code-#{n}"

    assert {:ok, _} =
             Daemon.create_session(
               %{
                 "session_id" => sid,
                 "harness_id" => harness_id,
                 "cwd" => root,
                 "agent" => Map.put(agent, "instructions", "fixture")
               },
               opts
             )

    [{server, _}] = Registry.lookup(registry, {:session, sid})
    %{opts: opts, sid: sid, root: root, server: server, fake: fake}
  end

  defp submit(s) do
    H.Session.Server.execute_command(
      s.server,
      command("run", "submit", %{"type" => "input", "content" => "execute the plan"})
    )
  end

  defp command(id, command, args) do
    {:ok, envelope} =
      H.Daemon.Validation.validate_envelope(%{
        "version" => 1,
        "request_id" => id,
        "conversation_id" => 1,
        "command" => command,
        "args" => args
      })

    envelope
  end

  defp plan(operations, opts \\ %{}),
    do:
      Map.merge(
        %{
          "type" => "h.code.plan",
          "version" => 1,
          "operations" => operations,
          "on_error" => "stop"
        },
        opts
      )

  defp op(function, arguments), do: %{"function" => function, "arguments" => arguments}

  defp await_state(server, predicate, remaining \\ 1000)
  defp await_state(_server, _predicate, 0), do: flunk("coordinator did not reach expected state")

  defp await_state(server, predicate, remaining) do
    state = :sys.get_state(server)
    if predicate.(state), do: state, else: await_state(server, predicate, remaining - 1)
  end

  defp reopen(s) do
    H.Session.Supervisor.stop_session(s.opts[:registry], s.opts[:runtime_sup], s.sid)
    assert {:ok, _} = Daemon.get_session_detail(s.sid, s.opts)
    [{server, _}] = Registry.lookup(s.opts[:registry], {:session, s.sid})
    %{s | server: server}
  end

  if System.get_env("H_CODE_MODE_RUNNER") do
    @tag timeout: 30_000
    test "real WASM preparation and reduction pass through committed host execution" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil})

      s =
        stack(%{"file" => "actual.txt"}, %{},
          tools: [H.Tools.Code, H.Tools.Read, H.Tools.Write],
          code_mode_runtime: [admission: admission],
          code_source:
            "return h.plan([h.fs.write({path: input.file, content: 'real WASM'}), h.fs.read({path: input.file})], {reduce: 'return results.map(r => ({function:r.function, value:r.value, entry:r.entry_id}));'});"
        )

      assert {:ok, _} = submit(s)
      assert_receive {:final_request, request}, 15_000
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      refute result.is_error
      assert inspect(result.content) =~ "real WASM"
      assert File.read!(Path.join(s.root, "actual.txt")) == "real WASM"
      assert {:ok, page} = H.Session.Server.scan_entries(s.server, 1, %{limit: 100})
      assert Enum.count(page.items, &(&1.kind == "code_result")) == 2
    end
  end

  test "continue admits later operations and reducer receives failures" do
    s =
      stack(
        plan(
          [
            op("fs.read", %{"path" => "missing"}),
            op("fs.write", %{"path" => "after", "content" => "yes"})
          ],
          %{"on_error" => "continue", "reduce" => "reduce"}
        )
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    refute result.is_error
    assert inspect(result.content) =~ "count"
    assert File.read!(Path.join(s.root, "after")) == "yes"
  end

  test "dispatch narrows prepared child grants and reserves cost across plans" do
    s =
      stack(
        plan([
          op("signals.wait", %{"topic" => "gate"}),
          op("agents.wait", %{"prompt" => "audit"})
        ]),
        %{"budget" => %{"max_cost_usd" => 1.0}}
      )

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} ->
        if t.checkpoint["function"] == "agents.wait", do: t
      end)

    state = put_in(state.docs[1]["agent"]["tools"], ["code", "subagent", "search_history"])
    state = put_in(state.docs[1]["agent"]["approval_policy"], ["search_history"])
    prepared = H.Session.CodeMode.prepare_child_dispatch(child, state, 1)
    assert prepared.checkpoint["code_child_agent"]["tools"] == ["search_history"]
    assert prepared.checkpoint["code_child_agent"]["approval_policy"] == ["search_history"]
    assert prepared.checkpoint["code_reserved_cost"] == 0.5
    generation_id = prepared.checkpoint["code_budget_generation"]
    state = put_in(state.tasks[prepared.id], prepared)
    assert H.Session.CodeMode.reserved_cost(state, generation_id) == 0.5
    next = H.Session.CodeMode.prepare_child_dispatch(child, state, 1)
    assert next.checkpoint["code_reserved_cost"] == 0.25
    assert H.Session.CodeMode.reserved_cost(state, generation_id + 1) == 0.0
  end

  test "audit children do not inherit replacement read implementations by name" do
    s = stack(plan([op("signals.wait", %{"topic" => "policy-gate"})]))
    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} ->
        if is_integer(t.checkpoint["code_parent_id"]), do: t
      end)

    state = put_in(state.tools["read"], H.Test.DiscoveryTool)
    state = put_in(state.docs[1]["agent"]["approval_policy"], "mutating")
    narrowed = H.Session.CodeMode.prepare_child_dispatch(child, state, 1)
    refute "read" in narrowed.checkpoint["code_child_agent"]["tools"]
    assert "search_history" in narrowed.checkpoint["code_child_agent"]["tools"]
  end

  test "registered extension plans pin contracts and expose only public evidence" do
    s =
      stack(plan([op("probe.read", %{"value" => "public probe"})]), %{},
        tools: [H.Test.CodeModeTool, H.Test.DiscoveryTool]
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    state = :sys.get_state(s.server)

    child =
      Enum.find_value(state.tasks, fn {_, t} ->
        if t.checkpoint["function"] == "probe.read", do: t
      end)

    assert is_binary(child.checkpoint["code_contract"])
    assert child.status == "terminal"
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    assert inspect(result.content) =~ "public probe"
    refute inspect(result.content) =~ "private_fixture"
    refute inspect(result.content) =~ "must not reach reducer"
  end

  test "changed persisted extension contract fails closed after reopen" do
    s =
      stack(
        plan([
          op("signals.wait", %{"topic" => "contract-gate"}),
          op("probe.read", %{"value" => "should not execute"})
        ]),
        %{},
        tools: [H.Test.CodeModeTool, H.Tools.WaitSignal, H.Test.DiscoveryTool]
      )

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} ->
        if t.checkpoint["function"] == "probe.read", do: t
      end)

    changed = put_in(child.checkpoint["code_contract"], "old-unavailable-version")

    :sys.replace_state(s.server, fn state ->
      {:ok, _, store} =
        case H.Storage.commit(state.store, [[{:put_task, changed}]]) do
          {:ok, info, store} -> {:ok, info, store}
        end

      %{state | store: store, tasks: Map.put(state.tasks, child.id, changed)}
    end)

    s = reopen(s)

    assert {:ok, _} =
             H.Session.Server.deliver_signal(s.server, %{
               request_id: "release-contract",
               topic: "contract-gate",
               payload: nil
             })

    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    assert result.is_error
    assert inspect(result.content) =~ "catalogue_version_unavailable"
    refute inspect(result.content) =~ "should not execute"
  end

  test "code-only exposure preserves grants and regenerates an authorized overview" do
    s =
      stack(plan([op("fs.read", %{"path" => "missing"})]), %{},
        harness_id: "code_mode",
        code_mode_exposure: :only,
        tools: [H.Test.CodeModeTool, H.Tools.Read, H.Tools.Discover]
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    assert Enum.sort(Enum.map(request.tools, & &1.name)) == ["code", "discover"]
    system = Enum.filter(request.messages, &(&1.role == "system")) |> inspect()
    assert system =~ "fs"
    refute system =~ "fs.write"
    state = :sys.get_state(s.server)
    assert "read" in H.Session.CodeMode.capabilities(state, 1)
  end

  test "drain parks the next plan operation and reopen resumes its intent" do
    s =
      stack(
        plan([
          op("test.gated_write", %{"path" => "first", "content" => "once"}),
          op("fs.read", %{"path" => "first"})
        ]),
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite, H.Tools.Read]
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, worker}, 5000
    table = :ets.new(:code_drain, [:set, :public])
    :ets.insert(table, {:draining, true})
    :sys.replace_state(s.server, &Map.put(&1, :maintenance_table, table))
    send(worker, :finish)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "gated_write" and t.status == "terminal"
        end)
      end)

    read = Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["name"] == "read", do: t end)
    assert read.status == "pending"
    assert state.workers == %{}
    s = reopen(s)
    assert_receive {:final_request, _}, 5000
    assert File.read!(Path.join(s.root, "first")) == "once"
  end

  test "deferred subagent resume is inert during drain" do
    s =
      stack(plan([op("agents.wait", %{"prompt" => "audit"})]), %{
        "approval_policy" => ["subagent"]
      })

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        map_size(state.docs[1]["live"]["approvals"] || %{}) == 1
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["name"] == "subagent", do: t end)

    table = :ets.new(:code_resume_drain, [:set, :public])
    :ets.insert(table, {:draining, true})
    :sys.replace_state(s.server, &Map.put(&1, :maintenance_table, table))
    send(s.server, {:resume_subagents, [{:resume_subagent, 1, child.id}]})
    state = :sys.get_state(s.server)
    assert state.tasks[child.id].status == "waiting"
    assert state.docs[1]["live"]["approvals"] != %{}
    refute_received {:final_request, _}
  end

  test "safe child restart exhaustion reconciles the parent using staged evidence" do
    s =
      stack(
        plan([op("signals.wait", %{"topic" => "gate"}), op("fs.read", %{"path" => "missing"})])
      )

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} ->
        if t.checkpoint["name"] == "wait_signal", do: t
      end)

    now = System.system_time(:millisecond)
    {writes, recovered} = H.Session.Server.Recovery.fail_task_restart_limit(child, state, now)
    {next, recovered, _effects} = H.Session.CodeMode.reconcile(recovered, now, writes)
    assert recovered.tasks[child.checkpoint["code_parent_id"]].status == "terminal"

    assert Enum.count(writes ++ next, fn
             {:append_entry, %{kind: "code_result"}} -> true
             _ -> false
           end) == 1

    assert Enum.count(writes ++ next, fn
             {:append_entry, %{kind: "tool_result"}} -> true
             _ -> false
           end) == 1
  end

  test "Code Mode profile hides the direct history descriptor but executes discovered history" do
    s =
      stack(plan([op("history.search", %{"query" => "execute the plan"})]), %{},
        harness_id: "code_mode",
        tools: [H.Test.CodeModeTool, H.Tools.Discover, H.Tools.SearchHistory]
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    assert Enum.map(request.tools, & &1.name) |> Enum.sort() == ["code", "discover"]
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    refute result.is_error
    assert inspect(result.content) =~ "execute the plan"
    state = :sys.get_state(s.server)
    assert state.tools["search_history"] == H.Tools.SearchHistory
    assert {:ok, page} = H.Session.Server.scan_entries(s.server, 1, %{limit: 100})
    inner = Enum.find(page.items, &(&1.kind == "code_result"))
    assert inner.data["details"]["count"] >= 1

    assert {:ok, out} =
             H.Tools.SearchHistory.execute(%{"query" => "execute the plan"}, %{
               scan_entries: fn _ -> {:ok, %{items: [inner], next_cursor: nil}} end
             })

    assert out.details["count"] == 0
  end

  test "final operation publishes removal of consumed steer input" do
    s = stack(plan([op("signals.wait", %{"topic" => "gate"})]))
    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} ->
        if t.checkpoint["name"] == "wait_signal", do: t
      end)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("steer", "submit", %{
                 "type" => "input",
                 "content" => "steered input",
                 "when_busy" => "steer"
               })
             )

    state = :sys.get_state(s.server)
    assert state.docs[1]["inbox"] != []

    {:batch, batch, next} =
      H.Session.Server.Tools.stage_done(
        child.id,
        :none,
        {:tool_result, 0, {:ok, H.Tools.Code.output(nil)}},
        state
      )

    assert next.docs[1]["inbox"] == []
    assert batch.conv_events[1].doc_ops["inbox"] == [["replace", []]]
    assert Enum.any?(batch.conv_events[1].entries, &(&1.kind == "user"))
  end

  test "unsafe effect completed before lost result is not replayed after worker death" do
    s =
      stack(
        plan([
          op("test.gated_write", %{"path" => "counter", "content" => "x"}),
          op("test.gated_write", %{"path" => "never", "content" => "bad"})
        ]),
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite]
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, worker}, 5000
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert_receive {:final_request, request}, 5000
    assert File.read!(Path.join(s.root, "counter")) == "x"
    refute File.exists?(Path.join(s.root, "never"))
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    assert result.is_error
    assert inspect(result.content) =~ "interrupted"
    s = reopen(s)
    assert File.read!(Path.join(s.root, "counter")) == "x"
    assert :sys.get_state(s.server).held_leases == %{}
  end

  test "parent abort reaps running descendant and releases held workspace lease" do
    s =
      stack(plan([op("test.gated_write", %{"path" => "counter", "content" => "x"})]), %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite]
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, worker}, 5000
    monitor = Process.monitor(worker)
    state = :sys.get_state(s.server)

    parent =
      Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["name"] == "code", do: t end)

    assert map_size(state.held_leases) == 1

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("abort", "abort", %{"task_id" => parent.id})
             )

    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 5000
    assert :sys.get_state(s.server).held_leases == %{}

    assert :ok =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", s.root},
               {"next", 1},
               self()
             )

    assert File.read!(Path.join(s.root, "counter")) == "x"
  end

  test "approval survives file-store reopen and does not start the operation" do
    s =
      stack(plan([op("fs.write", %{"path" => "later", "content" => "yes"})]), %{
        "approval_policy" => "mutating"
      })

    assert {:ok, _} = submit(s)

    before =
      await_state(s.server, fn state ->
        map_size(state.docs[1]["live"]["approvals"] || %{}) == 1
      end)

    s = reopen(s)
    after_reopen = :sys.get_state(s.server)
    assert after_reopen.docs[1]["live"]["approvals"] == before.docs[1]["live"]["approvals"]
    assert after_reopen.workers == %{}
    refute File.exists?(Path.join(s.root, "later"))
  end

  test "approval-parked subagent is not dispatched as a recovered wait" do
    s =
      stack(plan([op("agents.wait", %{"prompt" => "audit one file"})]), %{
        "approval_policy" => ["subagent"]
      })

    assert {:ok, _} = submit(s)

    before =
      await_state(s.server, fn state ->
        map_size(state.docs[1]["live"]["approvals"] || %{}) == 1
      end)

    s = reopen(s)
    state = :sys.get_state(s.server)
    assert state.docs[1]["live"]["approvals"] == before.docs[1]["live"]["approvals"]

    assert Enum.count(state.tasks, fn {_, t} ->
             t.status == "waiting" and t.checkpoint["name"] == "subagent"
           end) == 1

    assert state.workers == %{}
    refute_received {:final_request, _}
  end

  test "signal plan survives reopen and continues without replaying preparation" do
    s =
      stack(
        plan([
          op("signals.wait", %{"topic" => "wake"}),
          op("fs.write", %{"path" => "after", "content" => "ok"})
        ])
      )

    assert {:ok, _} = submit(s)

    await_state(s.server, fn state ->
      Enum.any?(state.tasks, fn {_, t} ->
        t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
      end)
    end)

    s = reopen(s)

    assert {:ok, _} =
             H.Session.Server.deliver_signal(s.server, %{
               request_id: "wake",
               topic: "wake",
               payload: nil
             })

    assert_receive {:final_request, _}, 5000
    assert File.read!(Path.join(s.root, "after")) == "ok"
    assert length(Fake.requests(s.fake)) == 2
  end

  test "parent abort removes descendant approval records" do
    s =
      stack(plan([op("fs.write", %{"path" => "never", "content" => "bad"})]), %{
        "approval_policy" => "mutating"
      })

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        map_size(state.docs[1]["live"]["approvals"] || %{}) == 1
      end)

    parent =
      Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["name"] == "code", do: t end)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("abort", "abort", %{"task_id" => parent.id})
             )

    state = :sys.get_state(s.server)
    assert (state.docs[1]["live"]["approvals"] || %{}) == %{}
    refute File.exists?(Path.join(s.root, "never"))
  end

  test "parent abort releases the descendant queued workspace reservation" do
    s = stack(plan([op("fs.write", %{"path" => "never", "content" => "bad"})]))
    key = {"host", s.root}
    :ok = H.WorkspaceLease.acquire(s.opts[:workspace_lease], key, {"other", 1}, self())
    assert {:ok, _} = submit(s)
    state = await_state(s.server, &(map_size(&1.workspace_waits) == 1))

    parent =
      Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["name"] == "code", do: t end)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("abort", "abort", %{"task_id" => parent.id})
             )

    state = :sys.get_state(s.server)
    assert state.workspace_waits == %{}
    assert state.held_leases == %{}
    H.WorkspaceLease.release(s.opts[:workspace_lease], key, {"other", 1})
    assert :ok = H.WorkspaceLease.acquire(s.opts[:workspace_lease], key, {"next", 1}, self())
    refute File.exists?(Path.join(s.root, "never"))
  end

  test "capability revocation after signal prevents later mutation" do
    s =
      stack(
        plan([
          op("signals.wait", %{"topic" => "wake"}),
          op("fs.write", %{"path" => "never", "content" => "bad"})
        ])
      )

    assert {:ok, _} = submit(s)

    await_state(s.server, fn state ->
      Enum.any?(state.tasks, fn {_, t} ->
        t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
      end)
    end)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("revoke", "configure", %{"tools" => ["code", "wait_signal"]})
             )

    assert {:ok, _} =
             H.Session.Server.deliver_signal(s.server, %{
               request_id: "wake",
               topic: "wake",
               payload: nil
             })

    assert_receive {:final_request, _}, 5000
    refute File.exists?(Path.join(s.root, "never"))
  end

  test "sequential plan commits inner evidence and returns only the outer result to the provider" do
    s =
      stack(
        plan([
          op("fs.write", %{"path" => "a.txt", "content" => "hello"}),
          op("fs.read", %{"path" => "a.txt"})
        ])
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    tools = Enum.filter(request.messages, &(&1.role == "tool"))
    assert [%{name: "code", tool_call_id: "outer"}] = tools
    assert File.read!(Path.join(s.root, "a.txt")) == "hello"
    assert {:ok, page} = H.Session.Server.scan_entries(s.server, 1, %{limit: 100})
    assert Enum.count(page.items, &(&1.kind == "code_result")) == 2
    assert Enum.count(page.items, &(&1.kind == "tool_result")) == 1
    assert {:ok, detail} = H.Session.Server.get_detail(s.server)
    assert Enum.all?(detail.tasks, &(&1.status == "terminal"))
  end

  test "approval parks with no worker or parent lease and resumes exactly the approved child" do
    s =
      stack(plan([op("fs.write", %{"path" => "approved.txt", "content" => "yes"})]), %{
        "approval_policy" => "mutating"
      })

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} -> t.checkpoint["phase"] == "approval" end)
      end)

    child =
      Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["phase"] == "approval", do: t end)

    assert state.workers == %{}
    assert state.held_leases == %{}
    refute File.exists?(Path.join(s.root, "approved.txt"))

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("allow", "approve_tool", %{"task_id" => child.id, "decision" => "allow"})
             )

    assert_receive {:final_request, _}, 5000
    assert File.read!(Path.join(s.root, "approved.txt")) == "yes"
  end

  test "signal plan waits without evaluator and runs pure reducer after committed result" do
    s = stack(plan([op("signals.wait", %{"topic" => "ready"})], %{"reduce" => "reduce"}))
    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    assert state.workers == %{}
    assert state.held_leases == %{}

    assert {:ok, _} =
             H.Session.Server.deliver_signal(s.server, %{
               request_id: "signal",
               topic: "ready",
               payload: %{"yes" => true}
             })

    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    assert inspect(result.content) =~ "count"
  end

  test "failed child stops undispatched mutations" do
    s =
      stack(
        plan([
          op("fs.read", %{"path" => "missing"}),
          op("fs.write", %{"path" => "never", "content" => "bad"})
        ])
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    refute File.exists?(Path.join(s.root, "never"))
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    assert result.is_error
  end

  test "outer abort cancels parked children and no following effect runs" do
    s =
      stack(
        plan([
          op("signals.wait", %{"topic" => "never"}),
          op("fs.write", %{"path" => "never", "content" => "bad"})
        ])
      )

    assert {:ok, _} = submit(s)

    state =
      await_state(s.server, fn state ->
        Enum.any?(state.tasks, fn {_, t} ->
          t.checkpoint["name"] == "wait_signal" and t.status == "waiting"
        end)
      end)

    parent =
      Enum.find_value(state.tasks, fn {_, t} -> if t.checkpoint["name"] == "code", do: t end)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("abort", "abort", %{"task_id" => parent.id})
             )

    state = :sys.get_state(s.server)
    assert Enum.all?(parent.checkpoint["code_child_ids"], &(state.tasks[&1].status == "terminal"))
    refute File.exists?(Path.join(s.root, "never"))
  end
end
