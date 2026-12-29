defmodule H.WorkspaceLeaseTest do
  use ExUnit.Case, async: true

  alias H.WorkspaceLease

  setup do
    server = start_supervised!({WorkspaceLease, name: nil})
    {:ok, server: server}
  end

  test "separate stop routing retains callback monitoring, unique holders and lease fencing", %{
    server: server
  } do
    owner = self()

    callback =
      spawn(fn ->
        receive do
          :stop -> :ok
          message -> send(owner, {:wrong_destination, message})
        end
      end)

    on_exit(fn -> Process.exit(callback, :kill) end)
    cwd = {"host", "/tmp/code-mode-lease"}
    holder = {"session", 1, {:code_mode, make_ref()}}
    sibling = {"session", 1, {:code_mode, make_ref()}}
    waiter = {"waiter", 1}
    token = make_ref()

    assert :ok = WorkspaceLease.safe_acquire(server, cwd, holder, callback, self())

    assert {:error, {:workspace_busy, ^holder}} =
             WorkspaceLease.safe_acquire(server, cwd, sibling, self(), self())

    assert :ok = WorkspaceLease.safe_release(server, cwd, sibling)

    assert {:error, {:workspace_busy, ^holder}} =
             WorkspaceLease.safe_acquire(server, cwd, sibling, self(), self())

    assert {:waiting, ^holder, lease_id} =
             WorkspaceLease.acquire_or_wait(server, cwd, waiter, self(), token)

    assert {:error, :stale_wait} = WorkspaceLease.stop_holder(server, cwd, waiter, token, "old")
    assert :ok = WorkspaceLease.stop_holder(server, cwd, waiter, token, lease_id)
    assert_receive {:stop_workspace_holder, ^cwd, ^holder, ^lease_id}
    refute_received {:wrong_destination, _}
    assert WorkspaceLease.current?(server, cwd, holder, lease_id)
    refute_received {:workspace_lease_granted, _}

    monitor = Process.monitor(callback)
    send(callback, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^callback, :normal}
    assert_receive {:workspace_lease_granted, ^token}
    refute WorkspaceLease.current?(server, cwd, holder, lease_id)

    assert {:error, :stale_wait} =
             WorkspaceLease.stop_holder(server, cwd, waiter, token, lease_id)
  end

  describe "acquire/4" do
    test "grants a lease on an unheld workspace and allows same holder re-entry", %{
      server: server
    } do
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, self())
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, self())
    end

    test "canonicalizes cwd so equivalent paths contend on the same lease", %{server: server} do
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/a/../repo/", {:conv, 1}, self())

      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 2}, self())
    end

    test "allows distinct canonical cwds concurrently", %{server: server} do
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo-a", {:conv, 1}, self())
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo-b", {:conv, 2}, self())
    end

    test "isolates identical cwds across different env_ids", %{server: server} do
      assert :ok =
               WorkspaceLease.acquire(server, {"host", "/workspace/app"}, {:conv, 1}, self())

      assert :ok =
               WorkspaceLease.acquire(server, {"vm-1", "/workspace/app"}, {:conv, 2}, self())

      assert :ok =
               WorkspaceLease.acquire(server, {"vm-2", "/workspace/app"}, {:conv, 3}, self())
    end

    test "contends on same non-host env_id and canonicalizes trailing slashes without host Path.expand",
         %{server: server} do
      assert :ok =
               WorkspaceLease.acquire(server, {"vm-1", "/workspace/app/"}, {:conv, 1}, self())

      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, {"vm-1", "/workspace/app"}, {:conv, 2}, self())

      # Non-host environments do not collapse ".." using local Path.expand/1
      assert :ok =
               WorkspaceLease.acquire(
                 server,
                 {"vm-1", "/workspace/a/../app"},
                 {:conv, 3},
                 self()
               )

      assert :ok = WorkspaceLease.acquire(server, {"vm-1", "/"}, {:conv, 4}, self())

      assert {:error, {:workspace_busy, {:conv, 4}}} =
               WorkspaceLease.acquire(server, {"vm-1", "/"}, {:conv, 5}, self())
    end

    test "treats bare cwd string and {\"host\", cwd} as the exact same lease", %{server: server} do
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, self())

      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(
                 server,
                 {"host", "/tmp/work/a/../repo/"},
                 {:conv, 2},
                 self()
               )
    end

    test "auto-releases non-host {env_id, cwd} lease on holder :DOWN", %{server: server} do
      parent = self()

      holder =
        spawn(fn ->
          send(parent, {:ready, self()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:ready, ^holder}
      assert :ok = WorkspaceLease.acquire(server, {"vm-1", "/workspace/app"}, {:conv, 1}, holder)

      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, {"vm-1", "/workspace/app"}, {:conv, 2}, self())

      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, :process, ^holder, :killed}

      assert :ok = WorkspaceLease.acquire(server, {"vm-1", "/workspace/app"}, {:conv, 2}, self())
    end

    test "automatically releases the lease when the holder process exits", %{server: server} do
      parent = self()

      holder =
        spawn(fn ->
          send(parent, {:ready, self()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:ready, ^holder}
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, holder)

      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 2}, self())

      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, :process, ^holder, :killed}

      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 2}, self())
    end

    test "replaces monitor cleanly when same holder_key re-acquires from a new pid", %{
      server: server
    } do
      holder1 = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder1, :kill) end)

      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, holder1)
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, self())

      ref = Process.monitor(holder1)
      Process.exit(holder1, :kill)
      assert_receive {:DOWN, ^ref, :process, ^holder1, :killed}

      # Old pid dying must not release the new pid's lease for the same holder_key.
      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 2}, self())
    end
  end

  describe "acquire_or_wait/5" do
    test "hands off FIFO by signal and reserves the lease before notifying", %{server: server} do
      cwd = "/tmp/work/repo"
      assert :ok = WorkspaceLease.acquire(server, cwd, {"owner", 1}, self())
      first = make_ref()
      second = make_ref()

      assert {:waiting, {"owner", 1}, _} =
               WorkspaceLease.acquire_or_wait(server, cwd, {"first", 1}, self(), first)

      assert {:waiting, {"owner", 1}, _} =
               WorkspaceLease.acquire_or_wait(server, cwd, {"second", 1}, self(), second)

      assert :ok = WorkspaceLease.release(server, cwd, {"owner", 1})
      assert_receive {:workspace_lease_granted, ^first}
      refute_receive {:workspace_lease_granted, ^second}, 0

      assert {:error, {:workspace_busy, {"first", 1}}} =
               WorkspaceLease.acquire(server, cwd, {"outsider", 1}, self())

      assert_receive {:workspace_lease_blocked, ^second, {"first", 1}, _}
      assert :ok = WorkspaceLease.release(server, cwd, {"first", 1})
      assert_receive {:workspace_lease_granted, ^second}
    end

    test "cancel removes a waiter, including a grant not yet consumed", %{server: server} do
      cwd = "/tmp/work/repo"
      :ok = WorkspaceLease.acquire(server, cwd, {"owner", 1}, self())
      cancelled = make_ref()
      next = make_ref()

      {:waiting, _, _} =
        WorkspaceLease.acquire_or_wait(server, cwd, {"cancel", 1}, self(), cancelled)

      {:waiting, _, _} = WorkspaceLease.acquire_or_wait(server, cwd, {"next", 1}, self(), next)
      :ok = WorkspaceLease.release(server, cwd, {"cancel", 1})
      :ok = WorkspaceLease.release(server, cwd, {"owner", 1})
      assert_receive {:workspace_lease_granted, ^next}
      refute_receive {:workspace_lease_granted, ^cancelled}, 0
      :ok = WorkspaceLease.release(server, cwd, {"next", 1})
      assert :ok = WorkspaceLease.acquire(server, cwd, {"other", 1}, self())
    end

    test "owner death signals the waiter; dead waiters never acquire", %{server: server} do
      owner = spawn(fn -> Process.sleep(:infinity) end)
      waiter = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Enum.each([owner, waiter], &Process.exit(&1, :kill)) end)
      cwd = {"remote", "/repo"}
      :ok = WorkspaceLease.acquire(server, cwd, {"owner", 1}, owner)

      {:waiting, _, _} =
        WorkspaceLease.acquire_or_wait(server, cwd, {"dead", 1}, waiter, make_ref())

      next = make_ref()
      {:waiting, _, _} = WorkspaceLease.acquire_or_wait(server, cwd, {"next", 1}, self(), next)
      Process.exit(waiter, :kill)
      Process.exit(owner, :kill)
      assert_receive {:workspace_lease_granted, ^next}
    end

    test "stop request targets the current lease, never releases it, and prioritizes its waiter",
         %{server: server} do
      cwd = "/tmp/work/repo"
      :ok = WorkspaceLease.acquire(server, cwd, {"owner", 1}, self())
      first = make_ref()
      chosen = make_ref()

      {:waiting, _, lease_id} =
        WorkspaceLease.acquire_or_wait(server, cwd, {"first", 1}, self(), first)

      {:waiting, _, ^lease_id} =
        WorkspaceLease.acquire_or_wait(server, cwd, {"chosen", 1}, self(), chosen)

      assert :ok = WorkspaceLease.stop_holder(server, cwd, {"chosen", 1}, chosen, lease_id)
      assert_receive {:stop_workspace_holder, {"host", ^cwd}, {"owner", 1}, ^lease_id}

      assert {:error, {:workspace_busy, {"owner", 1}}} =
               WorkspaceLease.acquire(server, cwd, {"other", 1}, self())

      :ok = WorkspaceLease.release(server, cwd, {"owner", 1})
      assert_receive {:workspace_lease_granted, ^chosen}

      assert {:error, :stale_wait} =
               WorkspaceLease.stop_holder(server, cwd, {"first", 1}, first, lease_id)

      refute_receive {:stop_workspace_holder, _, _, _}, 0
    end
  end

  describe "release/3" do
    test "frees the lease only when called by the current holder_key", %{server: server} do
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 1}, self())

      assert :ok = WorkspaceLease.release(server, "/tmp/work/repo", {:conv, 2})

      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 2}, self())

      assert :ok = WorkspaceLease.release(server, "/tmp/work/repo/", {:conv, 1})
      assert :ok = WorkspaceLease.acquire(server, "/tmp/work/repo", {:conv, 2}, self())
    end

    test "releases {env_id, cwd} across normalized forms without affecting other envs", %{
      server: server
    } do
      assert :ok = WorkspaceLease.acquire(server, {"host", "/workspace/app"}, {:conv, 1}, self())
      assert :ok = WorkspaceLease.acquire(server, {"vm-1", "/workspace/app/"}, {:conv, 2}, self())

      assert :ok = WorkspaceLease.release(server, {"vm-1", "/workspace/app"}, {:conv, 2})
      assert :ok = WorkspaceLease.acquire(server, {"vm-1", "/workspace/app"}, {:conv, 3}, self())

      # Host lease must still be held.
      assert {:error, {:workspace_busy, {:conv, 1}}} =
               WorkspaceLease.acquire(server, "/workspace/app", {:conv, 4}, self())

      assert :ok = WorkspaceLease.release(server, "/workspace/app", {:conv, 1})
      assert :ok = WorkspaceLease.acquire(server, {"host", "/workspace/app"}, {:conv, 4}, self())
    end
  end

  describe "guard boundaries, safe_* fallbacks, and file_review holder priority" do
    test "rejects relative, empty, or malformed workspace keys and non-pid holders", %{
      server: server
    } do
      for bad_key <- [
            "",
            "relative/dir",
            {"host", "relative"},
            {"remote", ""},
            {"remote", "rel"},
            {"", "/abs"},
            123,
            nil
          ] do
        assert_raise FunctionClauseError, fn ->
          WorkspaceLease.acquire(server, bad_key, {:conv, 1}, self())
        end

        assert_raise FunctionClauseError, fn ->
          WorkspaceLease.acquire_or_wait(server, bad_key, {:conv, 1}, self(), make_ref())
        end

        assert_raise FunctionClauseError, fn ->
          WorkspaceLease.release(server, bad_key, {:conv, 1})
        end

        assert_raise FunctionClauseError, fn ->
          WorkspaceLease.stop_holder(server, bad_key, {:conv, 1}, make_ref(), "lease-1")
        end

        assert_raise FunctionClauseError, fn ->
          WorkspaceLease.current?(server, bad_key, {:conv, 1}, "lease-1")
        end

        assert {:error, :stale_wait} =
                 WorkspaceLease.safe_stop_holder(
                   server,
                   bad_key,
                   {:conv, 1},
                   make_ref(),
                   "lease-1"
                 )

        refute WorkspaceLease.safe_current?(server, bad_key, {:conv, 1}, "lease-1")
      end

      non_pid = Process.get(:non_pid_fixture, :not_a_pid)

      assert_raise FunctionClauseError, fn ->
        WorkspaceLease.acquire(server, "/abs/path", {:conv, 1}, non_pid)
      end
    end

    test "safe_* and acquire_or_wait_or_unmanaged handle nil and stopped servers cleanly" do
      dead_pid = spawn(fn -> :ok end)
      ref = Process.monitor(dead_pid)
      assert_receive {:DOWN, ^ref, :process, ^dead_pid, _}

      for target <- [nil, dead_pid, :unregistered_workspace_lease_server] do
        assert {:error, :workspace_unavailable} =
                 WorkspaceLease.safe_acquire(target, "/tmp/work", {:c, 1}, self())

        assert :ok = WorkspaceLease.safe_release(target, "/tmp/work", {:c, 1})

        assert {:error, :stale_wait} =
                 WorkspaceLease.safe_stop_holder(target, "/tmp/work", {:c, 1}, make_ref(), "l1")

        refute WorkspaceLease.safe_current?(target, "/tmp/work", {:c, 1}, "l1")

        assert :unmanaged =
                 WorkspaceLease.acquire_or_wait_or_unmanaged(
                   target,
                   "/tmp/work",
                   {:c, 1},
                   self(),
                   make_ref()
                 )
      end
    end

    test "current?/4 tracks active lease_id and stop_holder does not message :file_review holders",
         %{server: server} do
      cwd = "/tmp/work/review-repo"
      review_holder = {"s1", :file_review, make_ref()}
      :ok = WorkspaceLease.acquire(server, cwd, review_holder, self())

      waiter_token = make_ref()

      {:waiting, ^review_holder, lease_id} =
        WorkspaceLease.acquire_or_wait(server, cwd, {"s2", 1}, self(), waiter_token)

      assert WorkspaceLease.current?(server, cwd, review_holder, lease_id)
      refute WorkspaceLease.current?(server, cwd, {"other", 1}, lease_id)

      # stop_holder prioritizes waiter without sending {:stop_workspace_holder, ...} to :file_review
      assert :ok =
               WorkspaceLease.stop_holder(server, cwd, {"s2", 1}, waiter_token, lease_id)

      refute_receive {:stop_workspace_holder, _, _, _}, 0

      :ok = WorkspaceLease.release(server, cwd, review_holder)
      assert_receive {:workspace_lease_granted, ^waiter_token}
      refute WorkspaceLease.current?(server, cwd, review_holder, lease_id)
    end
  end
end
