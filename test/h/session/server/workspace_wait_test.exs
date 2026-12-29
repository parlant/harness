defmodule H.Session.Server.WorkspaceWaitTest do
  use ExUnit.Case, async: true

  alias H.{Task, WorkspaceLease}
  alias H.Session.Server.WorkspaceWait

  defmodule FailedStorage do
    def commit(_state, _batches), do: {:error, :eio}
  end

  test "Code Mode contention persists and broadcasts only plain holder coordinates" do
    lease = start_supervised!({WorkspaceLease, name: nil})
    cwd = "/tmp/code-workspace-projection"

    holder =
      {"code-owner", 7,
       {:code_mode,
        %{token: make_ref(), pid: self(), incarnation: make_ref(), task_id: 12, attempt_id: 13}}}

    :ok = WorkspaceLease.acquire(lease, {"host", cwd}, holder, self(), self())

    task =
      Task.new(%{
        id: 2,
        kind: "user_shell",
        owner: {:conversation, 1},
        checkpoint: %{"conversation_id" => 1}
      })

    {:ok, store} = H.Storage.open(H.Storage.Memory, [])

    state = %{
      session_id: "waiter",
      env_id: "host",
      cwd: cwd,
      workspace_lease: lease,
      held_leases: %{},
      workspace_waits: %{},
      storage_failed: false,
      tasks: %{2 => task},
      docs: %{1 => %{"live" => %{"user_shell" => %{"status" => "pending"}}}},
      store: store,
      seq: 0,
      conv_last_seq: %{},
      replay_rings: %{},
      ring_base_seq: %{}
    }

    assert {:waiting, next} = WorkspaceWait.acquire(1, task, {"host", cwd}, state)
    wait = next.docs[1]["live"]["workspace_wait"]
    assert wait["holder_session_id"] == "code-owner"
    assert wait["holder_conversation_id"] == "7"
    assert JSON.encode!(wait)
    assert {:ok, persisted, _store} = H.Storage.get_doc(next.store, {:conversation, 1, "live"})
    assert JSON.encode!(persisted)
    [{_, frame}] = next.replay_rings[1]
    assert {:ok, _} = JSON.decode(frame)
    refute frame =~ "token"
    refute frame =~ "incarnation"
    refute frame =~ "#Reference"
    WorkspaceWait.stop_holder(1, 2, wait["lease_id"], next)
    assert_receive {:stop_workspace_holder, {"host", ^cwd}, ^holder, lease_id}
    assert lease_id == wait["lease_id"]
  end

  test "failed wait checkpoint cannot execute when a grant races the storage failure" do
    lease = start_supervised!({WorkspaceLease, name: nil})
    cwd = "/tmp/workspace-wait"
    :ok = WorkspaceLease.acquire(lease, {"host", cwd}, {"holder", 1}, self())

    task =
      Task.new(%{
        id: 1,
        kind: "user_shell",
        owner: {:conversation, 1},
        checkpoint: %{"conversation_id" => 1}
      })

    state = %{
      session_id: "waiter",
      env_id: "host",
      cwd: cwd,
      workspace_lease: lease,
      held_leases: %{},
      workspace_waits: %{},
      storage_failed: false,
      tasks: %{1 => task},
      docs: %{1 => %{"live" => %{"user_shell" => %{"status" => "pending"}}}},
      store: {FailedStorage, nil}
    }

    {:waiting, state} = WorkspaceWait.acquire(1, task, {"host", cwd}, state)
    assert state.storage_failed
    assert_receive {:stop_storage_failed, :eio}
    token = state.workspace_waits[1].token
    :ok = WorkspaceLease.release(lease, {"host", cwd}, {"holder", 1})
    assert_receive {:workspace_lease_granted, ^token}
    assert {[], state} = WorkspaceWait.granted(token, state)
    assert state.workspace_waits == %{}
    assert state.held_leases == %{}
    assert :ok = WorkspaceLease.acquire(lease, {"host", cwd}, {"probe", 1}, self())
  end
end
