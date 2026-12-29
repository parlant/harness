defmodule H.CodeMode.ExecutionTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon}
  alias H.Provider.Fake

  setup_all do
    start_supervised!({Registry, keys: :unique, name: H.CodeMode.TestObservers})
    :ok
  end

  defp stack(calls, agent \\ %{}, extra_opts \\ []) do
    n = System.unique_integer([:positive])
    root = Path.join("/private/tmp", "h-code-live-#{n}")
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
    calls = if is_function(calls, 1), do: calls.(root), else: calls
    {source, extra_opts} = Keyword.pop(extra_opts, :code_source, "live")
    {harness_id, extra_opts} = Keyword.pop(extra_opts, :harness_id, "coding")
    {child_steps, extra_opts} = Keyword.pop(extra_opts, :child_steps, [])

    fake =
      start_supervised!(
        {Fake,
         script:
           [
             {:reply, [],
              %{
                content: [],
                tool_calls: [
                  %{id: "outer", name: "code", arguments: %{"source" => source, "input" => calls}}
                ],
                finish_reason: "tool_calls"
              }}
           ] ++
             child_steps ++
             [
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
      command("run", "submit", %{"type" => "input", "content" => "execute live code"})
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

  defp await_file(path) do
    deadline = System.monotonic_time(:millisecond) + 10_000

    poll = fn poll ->
      cond do
        File.exists?(path) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("concurrent producer did not run")

        true ->
          poll.(poll)
      end
    end

    poll.(poll)
  end

  defp op(function, arguments), do: %{"function" => function, "arguments" => arguments}

  defp await_terminal(server) do
    deadline = System.monotonic_time(:millisecond) + 5000

    await = fn await ->
      state = :sys.get_state(server)

      cond do
        Enum.all?(state.tasks, fn {_, task} -> task.status == "terminal" end) -> state
        System.monotonic_time(:millisecond) >= deadline -> flunk("session did not settle")
        true -> await.(await)
      end
    end

    await.(await)
  end

  if System.get_env("H_CODE_MODE_RUNNER") do
    test "native uncaught failure cancels owned work but leaves background work alive" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil})
      observer = self()

      child = fn request, _emit ->
        prompt =
          request.messages
          |> Enum.filter(&(&1.role == "user"))
          |> List.last()
          |> Map.fetch!(:content)
          |> hd()
          |> Map.fetch!(:text)

        send(observer, {:child_entered, prompt, self()})

        receive do
          :finish ->
            {:ok,
             %{
               content: [%{type: "text", text: "child finished"}],
               tool_calls: [],
               finish_reason: "stop",
               usage: %{}
             }}
        end
      end

      s =
        stack(%{}, %{},
          tools: [H.Tools.Code, H.Tools.Subagent, H.Tools.Read, H.Tools.WaitSignal],
          code_mode_runtime: [admission: admission],
          child_steps: [child, child],
          code_source: """
          const owned = tools.agents.wait({prompt: "owned", read_only: true});
          await tools.agents.start({prompt: "background", read_only: true});
          await tools.signals.wait({topic: "fail", timeout_ms: 10000});
          throw new Error("root failure closes scope");
          """
        )

      assert {:ok, _} = submit(s)
      assert_receive {:child_entered, "owned", owned}, 10_000
      assert_receive {:child_entered, "background", background}, 10_000
      monitor = Process.monitor(owned)

      assert {:ok, _} =
               H.Session.Server.deliver_signal(s.server, %{
                 request_id: "fail",
                 topic: "fail",
                 payload: nil
               })

      assert_receive {:final_request, request}, 10_000
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      assert result.is_error
      assert hd(result.content).text =~ "root failure closes scope"
      assert_receive {:DOWN, ^monitor, :process, ^owned, _}, 5_000
      assert Process.alive?(background)
      send(background, :finish)
      state = await_terminal(s.server)
      [outer] = for {_, task} <- state.tasks, task.kind == "tool_call", do: task
      assert length(outer.memos["code_subagent_ownership"]) == 1
      assert state.code_signal_waiters == %{}
    end

    test "native agents wait/start/await return exact identities without durable inner calls" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil})

      s =
        stack(%{}, %{},
          tools: [H.Tools.Code, H.Tools.Subagent, H.Tools.Read],
          code_mode_runtime: [admission: admission],
          child_steps: [
            {:reply, [], %{content: [%{type: "text", text: "owned answer"}]}},
            {:reply, [], %{content: [%{type: "text", text: "background answer"}]}}
          ],
          code_source: """
          const owned = await tools.agents.wait({prompt: "owned", read_only: true});
          const launched = await tools.agents.start({prompt: "background", read_only: true});
          const observed = await tools.agents.await({
            session_id: launched.value.session_id,
            request_id: launched.value.request_id
          });
          return {owned: owned.value, launched: launched.value, observed: observed.value};
          """
        )

      assert {:ok, _} = submit(s)
      assert_receive {:final_request, request}, 20_000
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      refute result.is_error
      value = JSON.decode!(hd(result.content).text)
      assert value["owned"]["answer"] == "owned answer"
      assert value["observed"]["answer"] == "background answer"
      assert value["launched"]["session_id"] == value["observed"]["session_id"]
      assert value["launched"]["request_id"] == value["observed"]["request_id"]
      assert value["launched"]["conversation_id"] == "1"
      state = await_terminal(s.server)
      [outer] = for {_, t} <- state.tasks, t.kind == "tool_call", do: t
      [owned] = outer.memos["code_subagent_ownership"]
      assert owned["request_id"] == value["owned"]["request_id"]
      refute owned["request_id"] == value["launched"]["request_id"]
      assert Map.keys(owned) |> Enum.sort() == ~w(cleanup conversation_id request_id session_id)
    end

    test "native signal wait and result-dependent write run concurrently without an inner task" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil})

      s =
        stack(%{}, %{},
          tools: [H.Tools.Code, H.Tools.WaitSignal, H.Tools.Write],
          code_mode_runtime: [admission: admission],
          code_source: """
          const signal = tools.signals.wait({topic: "build", timeout_ms: 10000});
          await tools.fs.write({path: "producer", content: "ready"});
          const result = await signal;
          await tools.fs.write({path: "consumed", content: result.value.request_id});
          return result.value;
          """
        )

      assert {:ok, _} = submit(s)
      await_file(Path.join(s.root, "producer"))

      assert {:ok, _} =
               H.Session.Server.deliver_signal(s.server, %{
                 request_id: "ready",
                 topic: "build",
                 payload: %{"ok" => true}
               })

      assert_receive {:final_request, request}, 20_000
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      refute result.is_error
      assert File.read!(Path.join(s.root, "consumed")) == "ready"
      state = await_terminal(s.server)
      assert state.code_signal_waiters == %{}
      assert state.held_leases == %{}
      assert Enum.count(state.tasks, fn {_, t} -> t.kind == "tool_call" end) == 1
    end

    test "uncaught native tool errors fail the outer invocation without undoing prior writes" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil})

      s =
        stack(%{}, %{},
          tools: [H.Tools.Code, H.Tools.Read, H.Tools.Write],
          code_mode_runtime: [admission: admission],
          code_source: """
          await tools.fs.write({path: "kept", content: "partial effect"});
          await tools.fs.read({path: "missing-file.txt"});
          await tools.fs.write({path: "never", content: "bad"});
          return null;
          """
        )

      assert {:ok, _} = submit(s)
      assert_receive {:final_request, request}, 20_000
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      assert result.is_error
      assert hd(result.content).text =~ "Failed to read missing-file.txt: file not found"
      assert File.read!(Path.join(s.root, "kept")) == "partial effect"
      refute File.exists?(Path.join(s.root, "never"))
      state = await_terminal(s.server)
      assert Enum.count(state.tasks, fn {_, task} -> task.kind == "tool_call" end) == 1
    end

    @tag timeout: 30_000
    test "real JavaScript awaits live results and branches before its next host call" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil})

      s =
        stack(%{}, %{},
          tools: [H.Tools.Code, H.Tools.Read, H.Tools.Write, H.Tools.Discover],
          code_mode_runtime: [admission: admission],
          code_source: """
          const catalogue = await api({op: "overview"});
          await tools.fs.write({path: "first", content: "live-result"});
          const read = await tools.fs.read({path: "first"});
          if (read.value.content.includes("live-result")) {
            await tools.fs.write({path: "dependent", content: "branched"});
          }
          try { await tools.fs.read({path: "missing"}); }
          catch (error) { return {caught: true, catalogue: catalogue.results.length}; }
          throw new Error("missing read did not throw");
          """
        )

      assert {:ok, _} = submit(s)
      assert_receive {:final_request, request}, 20_000
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      refute result.is_error
      assert JSON.decode!(hd(result.content).text)["caught"] == true
      assert File.read!(Path.join(s.root, "dependent")) == "branched"
      state = await_terminal(s.server)
      assert Enum.count(state.tasks, fn {_, task} -> task.kind == "tool_call" end) == 1
    end
  end

  test "sequential live results create only the outer durable tool task" do
    s =
      stack([
        op("fs.write", %{"path" => "a", "content" => "live"}),
        op("fs.read", %{"path" => "a"})
      ])

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    refute result.is_error
    assert inspect(result.content) =~ "live"
    assert File.read!(Path.join(s.root, "a")) == "live"
    state = await_terminal(s.server)
    [outer] = Enum.filter(Map.values(state.tasks), &(&1.kind == "tool_call"))
    assert outer.checkpoint["name"] == "code"
    refute Map.has_key?(outer.checkpoint, "code_plan")
    refute Map.has_key?(outer.checkpoint, "code_results")
    assert {:ok, page} = H.Session.Server.scan_entries(s.server, 1, %{limit: 100})
    refute Enum.any?(page.items, &(&1.kind == "code_result"))
    assert Enum.count(page.items, &(&1.kind == "tool_result")) == 1
    assert state.workers == %{}
    assert state.held_leases == %{}
  end

  test "legacy plan-shaped output is data, never an execution request" do
    value = %{
      "type" => "h.code.plan",
      "operations" => [op("fs.write", %{"path" => "never", "content" => "bad"})]
    }

    s = stack(value, %{}, code_source: "literal")
    assert {:ok, _} = submit(s)
    assert_receive {:final_request, _}, 5000
    refute File.exists?(Path.join(s.root, "never"))
    state = await_terminal(s.server)
    assert Enum.count(state.tasks, fn {_, t} -> t.kind == "tool_call" end) == 1
  end

  test "approval-required calls are rejected before effects and with actionable instructions" do
    s =
      stack([op("fs.write", %{"path" => "never", "content" => "bad"})], %{
        "approval_policy" => "mutating"
      })

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    assert inspect(request.messages) =~ "approval_required"
    assert inspect(request.messages) =~ "directly outside code"
    refute File.exists?(Path.join(s.root, "never"))
    state = await_terminal(s.server)
    assert state.workers == %{}
    assert state.held_leases == %{}
  end

  test "invalid wait schemas, bad tool schemas and missing grants fail closed" do
    s =
      stack([
        op("agents.await", %{"session_id" => "missing-request"}),
        op("signals.wait", %{"topic" => "invalid topic"}),
        op("fs.write", %{"path" => "never"}),
        op("exec.bash", %{"command" => "false"})
      ])

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    text = inspect(request.messages)
    assert text =~ "invalid_arguments"
    assert text =~ "function_unavailable"
    state = await_terminal(s.server)
    assert Enum.count(state.tasks, fn {_, t} -> t.kind == "tool_call" end) == 1
  end

  test "each call binds its own cwd and contended leases cause no effects" do
    s =
      stack(fn root ->
        other = Path.join(root, "other")
        File.mkdir_p!(other)

        [
          op("fs.write", %{"path" => "busy", "content" => "bad"}),
          op("fs.write", %{"cwd" => other, "path" => "ok", "content" => "good"}),
          op("fs.write", %{"path" => "still-busy", "content" => "bad"})
        ]
      end)

    other = Path.join(s.root, "other")

    assert :ok =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", s.root},
               {"other", 1},
               self()
             )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    assert inspect(request.messages) =~ "workspace_busy"
    assert File.read!(Path.join(other, "ok")) == "good"
    refute File.exists?(Path.join(s.root, "busy"))
    refute File.exists?(Path.join(s.root, "still-busy"))

    assert :ok =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", other},
               {"probe", 1},
               self()
             )
  end

  test "discovery returns current catalogue data directly and tool failures do not roll back prior effects" do
    s =
      stack(
        [
          op("$discover", %{"op" => "overview"}),
          op("fs.write", %{"path" => "before", "content" => "kept"}),
          op("fs.read", %{"path" => "missing"}),
          op("fs.write", %{
            "cwd" => "/nonexistent-h-code-mode-test-root",
            "path" => "never",
            "content" => "bad"
          })
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Tools.Read, H.Tools.Write, H.Tools.Discover]
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    [discovery, written, failed, invalid_cwd] = JSON.decode!(hd(result.content).text)
    assert is_list(discovery["results"])
    assert is_binary(discovery["revision"])
    assert written["function"] == "fs.write"
    refute Map.has_key?(written, "task_id")
    refute Map.has_key?(written, "entry_id")
    assert is_binary(failed["error"])
    assert invalid_cwd["error"] == "invalid_cwd"
    assert File.read!(Path.join(s.root, "before")) == "kept"
    refute File.exists?(Path.join(s.root, "never"))
  end

  test "read failures reject while bash exit results retain actionable public evidence" do
    s =
      stack(
        [
          op("fs.read", %{"path" => "missing-file.txt"}),
          op("exec.bash", %{"command" => "printf 'fixture: invalid input\\n' >&2; exit 7"})
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Tools.Read, H.Tools.Bash]
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    [read_error, bash_error] = JSON.decode!(hd(result.content).text)
    assert read_error["error"] == "not_found"
    assert read_error["message"] == "Failed to read missing-file.txt: file not found"
    assert bash_error["is_error"]
    assert bash_error["diagnostic"] == "exit_code"
    assert bash_error["value"]["exit_code"] == 7
    assert bash_error["value"]["content"] =~ "fixture: invalid input"
    assert byte_size(read_error["message"]) <= 8192
    assert String.valid?(read_error["message"])
  end

  test "catchable errors project public text only, use a fallback, and bound UTF-8 bytes" do
    s =
      stack(
        [
          op("test.error", %{"mode" => "public"}),
          op("test.error", %{"mode" => "empty"}),
          op("test.error", %{"mode" => "long"})
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeErrorTool]
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    [public, empty, long] = JSON.decode!(hd(result.content).text)
    assert public["message"] == "Visible failure: check the supplied path."
    assert empty["message"] =~ "Host tool call failed"
    assert String.starts_with?(long["message"], "Visible prefix: 🙂")
    assert String.ends_with?(long["message"], "[Error message truncated]")

    for error <- [public, empty, long] do
      assert error["error"] == "fixture_error"
      assert byte_size(error["message"]) <= 8192
      assert String.valid?(error["message"])
      refute error["message"] =~ "PRIVATE_"
    end
  end

  test "outer abort kills inline effects and releases their monitored lease" do
    s =
      stack(
        [
          op("test.gated_write", %{"path" => "counter", "content" => "once"}),
          op("test.gated_write", %{"path" => "never", "content" => "bad"})
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite]
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, worker}, 5000
    state = :sys.get_state(s.server)
    [outer] = Enum.filter(Map.values(state.tasks), &(&1.kind == "tool_call"))
    assert [%{pid: ^worker}] = Map.values(state.workers)

    assert {:error, {:workspace_busy, _}} =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", s.root},
               {"probe", 1},
               self()
             )

    ref = Process.monitor(worker)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("abort", "abort", %{"task_id" => outer.id})
             )

    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5000

    assert :ok =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", s.root},
               {"probe", 1},
               self()
             )

    assert File.read!(Path.join(s.root, "counter")) == "once"
    refute File.exists?(Path.join(s.root, "never"))
  end

  test "workspace stop routes to coordinator, fences the lease, and cancels only its invocation" do
    s =
      stack(
        [
          op("test.gated_write", %{"path" => "counter", "content" => "once"}),
          op("test.gated_write", %{"path" => "never", "content" => "bad"})
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite],
        code_source: "delegated"
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, child}, 5000
    state = :sys.get_state(s.server)
    [outer_task] = Enum.filter(Map.values(state.tasks), &(&1.kind == "tool_call"))
    [%{pid: owner}] = Map.values(state.workers)
    lease = s.opts[:workspace_lease]
    key = {"host", s.root}
    token = make_ref()
    waiter = {"waiting-session", 1}

    assert {:waiting, holder, lease_id} =
             H.WorkspaceLease.acquire_or_wait(lease, key, waiter, self(), token)

    assert {sid, 1, {:code_mode, %{pid: ^child, task_id: tid}}} = holder
    assert sid == s.sid
    assert tid == outer_task.id
    lease_state = :sys.get_state(lease)
    assert lease_state.leases[key].pid == child
    assert lease_state.leases[key].stop_pid == s.server

    send(s.server, {:stop_workspace_holder, key, holder, "stale-generation"})
    assert :sys.get_state(s.server).tasks[tid].status == "running"
    assert Process.alive?(child)
    assert Process.alive?(owner)
    owner_ref = Process.monitor(owner)
    child_ref = Process.monitor(child)
    assert :ok = H.WorkspaceLease.stop_holder(lease, key, waiter, token, lease_id)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 5000
    assert_receive {:DOWN, ^child_ref, :process, ^child, _}, 5000
    assert_receive {:workspace_lease_granted, ^token}, 5000
    state = :sys.get_state(s.server)
    assert state.tasks[tid].status == "terminal"
    assert state.tasks[tid].outcome["reason"] == "workspace_handoff"
    refute File.exists?(Path.join(s.root, "never"))
    assert File.read!(Path.join(s.root, "counter")) == "once"
    assert_receive {:final_request, _}, 5000
    settled = await_terminal(s.server)
    send(s.server, {:stop_workspace_holder, key, holder, lease_id})
    after_stale = :sys.get_state(s.server)
    assert after_stale.tasks == settled.tasks
    assert after_stale.seq == settled.seq
  end

  test "outer abort kills delegated callback and releases its worker-monitored lease" do
    s =
      stack(
        [
          op("test.gated_write", %{"path" => "counter", "content" => "once"}),
          op("test.gated_write", %{"path" => "never", "content" => "bad"})
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite],
        code_source: "delegated"
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, child}, 5000
    state = :sys.get_state(s.server)
    [outer_task] = Enum.filter(Map.values(state.tasks), &(&1.kind == "tool_call"))
    [%{pid: owner, code_mode_call_pids: delegates}] = Map.values(state.workers)
    assert Map.has_key?(delegates, child)
    refute owner == child

    fence = %{
      server: s.server,
      incarnation: state.incarnation,
      task_id: outer_task.id,
      attempt_id: outer_task.checkpoint["attempt_id"]
    }

    assert {:error, "stale_invocation", _} =
             H.Session.Server.delegate_code_call(s.server, fence, self())

    assert {:error, "stale_invocation", _} =
             H.Session.Server.authorize_code_call(s.server, %{
               fence: fence,
               function: "test.gated_write",
               args: %{"path" => "forged", "content" => "bad"},
               phase: :prepare
             })

    assert Process.info(child, :trap_exit) == {:trap_exit, false}

    assert {:error, {:workspace_busy, _}} =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", s.root},
               {"probe", 1},
               self()
             )

    owner_ref = Process.monitor(owner)
    child_ref = Process.monitor(child)

    assert {:ok, _} =
             H.Session.Server.execute_command(
               s.server,
               command("abort", "abort", %{"task_id" => outer_task.id})
             )

    assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 5000
    assert_receive {:DOWN, ^child_ref, :process, ^child, _}, 5000

    assert :ok =
             H.WorkspaceLease.acquire(
               s.opts[:workspace_lease],
               {"host", s.root},
               {"probe", 1},
               self()
             )

    assert File.read!(Path.join(s.root, "counter")) == "once"
    refute File.exists?(Path.join(s.root, "never"))
  end

  test "sequential delegated callbacks share only the outer durable invocation" do
    s =
      stack(
        [
          op("fs.write", %{"path" => "delegated", "content" => "done"}),
          op("fs.read", %{"path" => "delegated"})
        ],
        %{},
        code_source: "delegated"
      )

    assert {:ok, _} = submit(s)
    assert_receive {:final_request, request}, 5000
    [result] = Enum.filter(request.messages, &(&1.role == "tool"))
    [written, read] = JSON.decode!(hd(result.content).text)
    assert written["function"] == "fs.write"
    assert read["value"]["content"] =~ "done"
    state = await_terminal(s.server)
    assert Enum.count(state.tasks, fn {_, task} -> task.kind == "tool_call" end) == 1
    assert state.workers == %{}
  end

  test "worker crash interrupts outer unsafe invocation without replaying live inner effects" do
    s =
      stack(
        [
          op("test.gated_write", %{"path" => "counter", "content" => "once"}),
          op("test.gated_write", %{"path" => "never", "content" => "bad"})
        ],
        %{},
        tools: [H.Test.CodeModeTool, H.Test.CodeModeGatedWrite]
      )

    Registry.register(H.CodeMode.TestObservers, s.sid, nil)
    assert {:ok, _} = submit(s)
    assert_receive {:effect_written, worker}, 5000
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
    assert_receive {:final_request, request}, 5000
    assert inspect(request.messages) =~ "interrupted"
    state = await_terminal(s.server)
    [outer] = Enum.filter(Map.values(state.tasks), &(&1.kind == "tool_call"))
    assert outer.outcome["diagnostic"] == "interrupted"
    assert File.read!(Path.join(s.root, "counter")) == "once"
    refute File.exists?(Path.join(s.root, "never"))
  end
end
