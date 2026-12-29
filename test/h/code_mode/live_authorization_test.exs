defmodule H.CodeMode.LiveAuthorizationTest do
  use ExUnit.Case, async: true

  alias H.Session.CodeMode.Live
  alias H.Session.Server.Worker

  defp fixture do
    task =
      H.Task.new(%{
        id: 2,
        kind: "tool_call",
        owner: {:task, 1},
        status: "running",
        checkpoint: %{"name" => "code", "conversation_id" => 1, "attempt_id" => 3}
      })

    worker = %Worker{
      task_id: 2,
      conv_id: 1,
      kind: :tool_call,
      pid: self(),
      monitor_ref: make_ref(),
      started_at: 0,
      deadline_mono_ms: System.monotonic_time(:millisecond) + 60_000
    }

    state = %{
      incarnation: 4,
      tasks: %{2 => task},
      workers: %{3 => worker},
      docs: %{1 => %{"agent" => %{"tools" => ["code", "read", "write", "discover"]}}},
      tools: %{
        "code" => H.Tools.Code,
        "read" => H.Tools.Read,
        "write" => H.Tools.Write,
        "discover" => H.Tools.Discover
      },
      execution_env: nil,
      env_id: "host",
      workspace_lease: nil,
      session_id: "test"
    }

    request = %{
      fence: %{server: self(), incarnation: 4, task_id: 2, attempt_id: 3},
      function: "fs.read",
      args: %{"path" => "file"},
      phase: :prepare
    }

    {request, state}
  end

  test "each authorization is fenced by incarnation, task, attempt and actual worker PID" do
    {request, state} = fixture()
    assert {{:ok, _}, next} = Live.authorize(request, self(), state)
    assert next.workers[3].code_mode_calls == 1
    assert next.tasks == state.tasks

    for key <- [:incarnation, :task_id, :attempt_id] do
      stale = put_in(request.fence[key], 999)
      assert {{:error, "stale_invocation", _}, ^state} = Live.authorize(stale, self(), state)
    end

    other = spawn(fn -> :ok end)
    assert {{:error, "stale_invocation", _}, ^state} = Live.authorize(request, other, state)
    terminal = put_in(state.tasks[2].status, "terminal")

    assert {{:error, "stale_invocation", _}, ^terminal} =
             Live.authorize(request, self(), terminal)
  end

  test "only fenced outer owner can register a delegate, not the delegate or another caller" do
    {request, state} = fixture()
    child = parked_child()
    stranger = parked_child()

    assert {{:error, "stale_invocation", _}, ^state} =
             Live.delegate(request.fence, child, stranger, state)

    assert {{:error, "stale_invocation", _}, ^state} = Live.authorize(request, child, state)

    for key <- [:incarnation, :task_id, :attempt_id] do
      stale = Map.put(request.fence, key, 999)

      assert {{:error, "stale_invocation", _}, ^state} =
               Live.delegate(stale, child, self(), state)
    end

    assert {:ok, delegated} = Live.delegate(request.fence, child, self(), state)
    assert delegated.workers[3].code_mode_call_pids == %{child => true}
    assert delegated.tasks == state.tasks
    assert delegated.workers[3].code_mode_calls == 0
    assert {{:ok, _}, _} = Live.authorize(request, child, delegated)
    assert {{:ok, _}, _} = Live.authorize(request, self(), delegated)

    assert {{:error, "stale_invocation", _}, ^delegated} =
             Live.authorize(request, stranger, delegated)

    assert {{:error, "stale_invocation", _}, ^delegated} =
             Live.delegate(request.fence, stranger, child, delegated)

    assert {:ok, concurrent} = Live.delegate(request.fence, stranger, self(), delegated)
    assert concurrent.workers[3].code_mode_call_pids == %{child => true, stranger => true}
  end

  test "delegation prunes dead children and stale child loses authority" do
    {request, state} = fixture()
    child = parked_child()
    next_child = parked_child()
    assert {:ok, state} = Live.delegate(request.fence, child, self(), state)
    ref = Process.monitor(child)
    send(child, :stop)
    assert_receive {:DOWN, ^ref, :process, ^child, :normal}
    assert {:ok, next} = Live.delegate(request.fence, next_child, self(), state)
    assert {{:error, "stale_invocation", _}, ^next} = Live.authorize(request, child, next)
    assert {{:ok, _}, _} = Live.authorize(request, next_child, next)

    for invalid <- [nil, self(), child] do
      assert {{:error, "invalid_delegate", _}, ^state} =
               Live.delegate(request.fence, invalid, self(), state)
    end
  end

  test "32 live delegates are admitted, with dead delegates pruned before replacement" do
    {request, state} = fixture()
    children = Enum.map(1..32, fn _ -> parked_child() end)

    delegated =
      Enum.reduce(children, state, fn child, state ->
        assert {:ok, next} = Live.delegate(request.fence, child, self(), state)
        next
      end)

    extra = parked_child()

    assert {{:error, "call_limit", _}, ^delegated} =
             Live.delegate(request.fence, extra, self(), delegated)

    Enum.each(children, fn child ->
      assert {{:ok, _}, _} = Live.authorize(request, child, delegated)
    end)

    [first | _] = children
    ref = Process.monitor(first)
    send(first, :stop)
    assert_receive {:DOWN, ^ref, :process, ^first, :normal}
    assert {:ok, replaced} = Live.delegate(request.fence, extra, self(), delegated)
    assert map_size(replaced.workers[3].code_mode_call_pids) == 32
    refute Map.has_key?(replaced.workers[3].code_mode_call_pids, first)
  end

  test "callback leases are not conversation-reentrant or reusable across calls" do
    {request, state} = fixture()
    lease = start_supervised!({H.WorkspaceLease, name: nil})
    first = parked_child()
    second = parked_child()
    assert {:ok, state} = Live.delegate(request.fence, first, self(), state)
    assert {:ok, state} = Live.delegate(request.fence, second, self(), state)
    assert {{:ok, a}, state} = Live.authorize(request, first, state)
    assert {{:ok, b}, state} = Live.authorize(request, second, state)
    assert {{:ok, c}, _} = Live.authorize(request, first, state)
    assert {"test", 1, {:code_mode, %{token: token}}} = a.holder
    assert is_reference(token)
    assert a.holder != b.holder
    assert a.holder != c.holder
    key = {"host", System.tmp_dir!()}
    assert :ok = H.WorkspaceLease.acquire(lease, key, a.holder, first)

    assert {:error, {:workspace_busy, holder}} =
             H.WorkspaceLease.acquire(lease, key, b.holder, second)

    assert holder == a.holder
    assert :ok = H.WorkspaceLease.release(lease, key, b.holder)

    assert {:error, {:workspace_busy, ^holder}} =
             H.WorkspaceLease.acquire(lease, key, c.holder, second)
  end

  test "stop holder validates exact lease and invocation and targets only the outer tool" do
    {request, state} = fixture()
    lease = start_supervised!({H.WorkspaceLease, name: nil})
    state = %{state | workspace_lease: lease}
    child = parked_child()
    assert {:ok, state} = Live.delegate(request.fence, child, self(), state)
    assert {{:ok, dispatch}, state} = Live.authorize(request, child, state)
    holder = dispatch.holder
    cwd = {"host", System.tmp_dir!()}
    assert dispatch.stop_pid == self()
    assert :ok = H.WorkspaceLease.acquire(lease, cwd, holder, child, self())
    token = make_ref()

    assert {:waiting, ^holder, lease_id} =
             H.WorkspaceLease.acquire_or_wait(lease, cwd, {"waiter", 1}, self(), token)

    assert {:ok, 2, 1} = Live.stop_holder_target(cwd, holder, lease_id, state)

    assert :stale = Live.stop_holder_target(cwd, holder, "stale-generation", state)
    assert :stale = Live.stop_holder_target({"host", "/different"}, holder, lease_id, state)
    {sid, cid, {:code_mode, fence}} = holder

    for key <- [:incarnation, :task_id, :attempt_id, :pid, :token] do
      forged = {sid, cid, {:code_mode, Map.put(fence, key, make_ref())}}
      assert :stale = Live.stop_holder_target(cwd, forged, lease_id, state)
    end

    for stale <- [
          %{state | incarnation: 999},
          put_in(state.tasks[2].status, "terminal"),
          put_in(state.tasks[2].checkpoint["attempt_id"], 999),
          put_in(state.workers[3].code_mode_call_pids, %{}),
          %{state | workers: %{}}
        ] do
      assert :stale = Live.stop_holder_target(cwd, holder, lease_id, stale)

      assert {:skip, ^stale} =
               H.Session.Server.WorkspaceWait.stage_code_stop(cwd, holder, lease_id, stale)
    end

    # Expiry, revoked grants and drain must not prevent stopping existing work.
    expired = put_in(state.workers[3].deadline_mono_ms, 0)
    revoked = put_in(expired.docs[1]["agent"]["tools"], [])
    assert {:ok, 2, 1} = Live.stop_holder_target(cwd, holder, lease_id, revoked)
    assert :ok = H.WorkspaceLease.release(lease, cwd, holder)
    assert_receive {:workspace_lease_granted, ^token}
    assert :stale = Live.stop_holder_target(cwd, holder, lease_id, state)
  end

  test "delegation and child calls retain deadline, grants, drain and terminal checks" do
    {request, state} = fixture()
    child = parked_child()
    assert {:ok, state} = Live.delegate(request.fence, child, self(), state)
    table = :ets.new(:code_mode_drain, [:set, :public])
    :ets.insert(table, {:draining, true})

    for {blocked, code} <- [
          {put_in(state.workers[3].deadline_mono_ms, System.monotonic_time(:millisecond)),
           "invocation_expired"},
          {put_in(state.tasks[2].status, "terminal"), "stale_invocation"},
          {put_in(state.docs[1]["agent"]["tools"], ["read"]), "stale_invocation"},
          {Map.put(state, :maintenance_table, table), "stale_invocation"}
        ] do
      assert {{:error, ^code, _}, ^blocked} = Live.authorize(request, child, blocked)
      assert {{:error, ^code, _}, ^blocked} = Live.delegate(request.fence, child, self(), blocked)
    end
  end

  test "elapsed deadline rejects preparation and execution even while the worker is registered" do
    {request, state} = fixture()
    assert {{:ok, dispatch}, state} = Live.authorize(request, self(), state)
    expired = put_in(state.workers[3].deadline_mono_ms, System.monotonic_time(:millisecond))

    for request <- [
          request,
          Map.merge(request, %{phase: :execute, fingerprint: dispatch.fingerprint})
        ] do
      assert {{:error, "invocation_expired", message}, ^expired} =
               Live.authorize(request, self(), expired)

      assert message =~ "deadline"
    end

    assert expired.tasks == state.tasks
    assert expired.workers[3].code_mode_calls == 1
  end

  test "current grants and approval policy are rechecked before inline execution" do
    {request, state} = fixture()
    assert {{:ok, dispatch}, state} = Live.authorize(request, self(), state)
    request = Map.merge(request, %{phase: :execute, fingerprint: dispatch.fingerprint})
    assert {:ok, ^state} = Live.authorize(request, self(), state)

    revoked = put_in(state.docs[1]["agent"]["tools"], ["code"])

    assert {{:error, "function_unavailable", _}, ^revoked} =
             Live.authorize(request, self(), revoked)

    approval = put_in(state.docs[1]["agent"]["approval_policy"], ["read"])
    approval = put_in(approval.tasks[2].memos, %{"approval_decision" => "allow"})

    assert {{:error, "approval_required", message}, ^approval} =
             Live.authorize(request, self(), approval)

    assert message =~ "directly outside code"

    changed = %{request | fingerprint: "different"}
    assert {{:error, "contract_changed", _}, ^state} = Live.authorize(changed, self(), state)
  end

  test "at most 256 calls are admitted and counters are runtime-only" do
    {request, state} = fixture()
    state = put_in(state.workers[3].code_mode_calls, 255)
    assert {{:ok, _}, next} = Live.authorize(request, self(), state)
    assert next.workers[3].code_mode_calls == 256
    assert next.tasks == state.tasks
    assert {{:error, "call_limit", _}, ^next} = Live.authorize(request, self(), next)
  end

  test "discovery requires its own current grant and excludes parked builtins" do
    {request, state} = fixture()
    request = %{request | function: "$discover", args: %{"op" => "overview"}}
    assert {{:ok, dispatch}, _} = Live.authorize(request, self(), state)
    assert dispatch.module == H.Tools.Discover
    refute "subagent" in dispatch.scope.capabilities
    refute "wait_signal" in dispatch.scope.capabilities
    denied = put_in(state.docs[1]["agent"]["tools"], ["code", "read"])

    assert {{:error, "function_unavailable", _}, ^denied} =
             Live.authorize(request, self(), denied)
  end

  defp parked_child do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end
end
