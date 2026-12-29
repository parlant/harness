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

  test "draining prevents starting another inner effect" do
    {request, state} = fixture()
    table = :ets.new(:code_drain_test, [:set, :public])
    :ets.insert(table, {:draining, true})
    state = Map.put(state, :maintenance_table, table)
    assert {{:error, "stale_invocation", _}, ^state} = Live.authorize(request, self(), state)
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
end
