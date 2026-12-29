defmodule H.CodeMode.SignalsTest do
  use ExUnit.Case, async: true

  alias H.Session.CodeMode.{Live, Signals}
  alias H.Session.Server
  alias H.Session.Server.{Effects, Worker}
  alias H.Storage

  setup do
    root = Path.join("/private/tmp", "h-live-signals-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    sup = start_supervised!(Task.Supervisor)

    server =
      start_supervised!(
        {Server,
         session_id: "signals",
         cwd: root,
         task_sup: sup,
         storage_mod: H.Storage.Memory,
         provider: H.Provider.Fake,
         default_model: "fake:test",
         tools: [H.Tools.Code, H.Tools.WaitSignal],
         catalog: nil,
         pubsub: nil}
      )

    state = :sys.get_state(server)

    task =
      H.Task.new(%{
        id: 20,
        kind: "tool_call",
        owner: {:task, 10},
        status: "running",
        checkpoint: %{
          "name" => "code",
          "conversation_id" => 1,
          "attempt_id" => 30,
          "replay" => "unsafe"
        }
      })

    worker = %Worker{
      task_id: 20,
      conv_id: 1,
      kind: :tool_call,
      pid: self(),
      monitor_ref: make_ref(),
      started_at: 0,
      deadline_mono_ms: System.monotonic_time(:millisecond) + 60_000
    }

    state = %{state | tasks: %{20 => task}, workers: %{30 => worker}}
    state = put_in(state.docs[1]["agent"]["tools"], ["code", "wait_signal"])
    :sys.replace_state(server, fn _ -> state end)
    fence = %{server: server, incarnation: state.incarnation, task_id: 20, attempt_id: 30}
    %{server: server, fence: fence, state: state}
  end

  test "pending queues are bounded without losing duplicate receipts or consumed capacity", ctx do
    assert {:ok, _} = deliver(ctx.server, "seed")

    :sys.replace_state(ctx.server, fn state ->
      signal = hd(state.signals["unconsumed"]["build"])
      put_in(state.signals["unconsumed"]["build"], List.duplicate(signal, 1024))
    end)

    assert {:ok, _} = deliver(ctx.server, "seed")
    assert {:error, {:conflict, "signal_queue_full"}} = deliver(ctx.server, "overflow")
    assert {:ok, _} = Signals.call(ctx.fence, %{"topic" => "build"})
    assert {:ok, _} = deliver(ctx.server, "after-consume")
    assert length(:sys.get_state(ctx.server).signals["unconsumed"]["build"]) == 1024
  end

  test "queued signal is committed before return with only outer task attribution", ctx do
    assert {:ok, %{status: "queued"}} = deliver(ctx.server, "queued")
    assert {:ok, output} = Signals.call(ctx.fence, %{"topic" => "build"})
    assert output["details"]["request_id"] == "queued"
    state = :sys.get_state(ctx.server)
    assert state.tasks == ctx.state.tasks
    assert state.held_leases == %{}
    assert state.code_signal_waiters == %{}
    assert {:ok, doc, _} = Storage.get_doc(state.store, {:session, "signals"})
    record = H.Session.Signals.from_doc(doc)["records"]["queued"]
    assert record["consumed_by_task_id"] == "20"
    assert record["status"] == "delivered"
    assert {:ok, entries, _} = Storage.list_entries(state.store)
    assert entries == []

    assert {:ok, %{status: "delivered", consumed_by_task_id: "20"}} =
             deliver(ctx.server, "queued")

    assert H.Session.Signals.consume_queued(state, "build", 99) == :empty
  end

  test "delivery staging does not reply until its durable commit", ctx do
    {request, state} = prepare(ctx)
    tag = make_ref()
    assert {:noreply, state} = Signals.register(request, {self(), tag}, state)
    assert map_size(state.code_signal_waiters) == 1
    assert {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("parked"), state)
    refute_receive {^tag, _}
    assert state.code_signal_waiters == %{}
    assert {:ok, %{seqs: [_]}, store} = Storage.commit(state.store, [staged.writes])
    assert {:ok, doc, _} = Storage.get_doc(store, {:session, "signals"})
    assert H.Session.Signals.from_doc(doc)["records"]["parked"]["consumed_by_task_id"] == "20"
    Effects.apply_effects_list(staged.effects, %{state | store: store})
    assert_receive {^tag, {:ok, %{"details" => %{"request_id" => "parked"}}}}
    assert Process.info(self(), :monitors) == {:monitors, []}
  end

  test "parallel callbacks consume once each in registration order", ctx do
    {request, state} = prepare(ctx)

    {tags, state} =
      Enum.map_reduce(1..32, state, fn _, acc ->
        tag = make_ref()
        {:noreply, next} = Signals.register(request, {self(), tag}, acc)
        {tag, next}
      end)

    assert map_size(state.code_signal_waiters) == 32

    state =
      Enum.reduce(Enum.with_index(tags), state, fn {tag, n}, acc ->
        id = "parallel-#{n}"
        {:batch, staged, next} = H.Session.Signals.stage_deliver(nil, params(id), acc)
        {:ok, _, store} = Storage.commit(next.store, [staged.writes])
        next = Effects.apply_effects_list(staged.effects, %{next | store: store})
        assert_receive {^tag, {:ok, %{"details" => %{"request_id" => ^id}}}}
        next
      end)

    assert state.code_signal_waiters == %{}
    assert state.tasks == ctx.state.tasks
    assert state.held_leases == %{}
  end

  test "timeout, callback death and outer death remove ephemeral monitors and timers", ctx do
    {request, state} = prepare(ctx, %{"topic" => "build", "timeout_ms" => 100})
    tag = make_ref()
    {:noreply, state} = Signals.register(request, {self(), tag}, state)
    [waiter] = Map.values(state.code_signal_waiters)
    assert_receive {:code_signal_timeout, id}, 1000
    assert id == waiter.id
    state = Signals.timeout(id, state)
    assert_receive {^tag, {:error, "signal_timeout", _}}
    assert Signals.timeout(id, state) == state
    assert state.code_signal_waiters == %{}
    assert Process.read_timer(waiter.timer) == false

    for monitor_key <- [:monitor, :owner_monitor] do
      tag = make_ref()
      {:noreply, waiting} = Signals.register(request, {self(), tag}, state)
      [waiter] = Map.values(waiting.code_signal_waiters)
      cleaned = Signals.down(waiter[monitor_key], waiting)
      assert cleaned.code_signal_waiters == %{}
      assert_receive {^tag, {:error, "interrupted", _}}
      assert Process.read_timer(waiter.timer) == false
    end

    assert Process.info(self(), :monitors) == {:monitors, []}
  end

  test "current execution fence and grants are checked before queue consumption", ctx do
    assert {:ok, _} = deliver(ctx.server, "fenced")
    state = :sys.get_state(ctx.server)
    {request, state} = prepare(%{ctx | state: state})

    for invalid <- [put_in(request.fence.incarnation, -1), %{request | fingerprint: "changed"}] do
      assert {:reply, {:error, _, _}, unchanged} =
               Signals.register(invalid, {self(), make_ref()}, state)

      assert unchanged.signals == state.signals
      assert unchanged.code_signal_waiters == %{}
    end

    revoked = put_in(state.docs[1]["agent"]["tools"], ["code"])

    assert {:reply, {:error, "function_unavailable", _}, ^revoked} =
             Signals.register(request, {self(), make_ref()}, revoked)
  end

  test "revoked or expired parked calls cannot steal a later delivery", ctx do
    {request, state} = prepare(ctx)
    tag = make_ref()
    {:noreply, state} = Signals.register(request, {self(), tag}, state)
    state = put_in(state.docs[1]["agent"]["tools"], ["code"])

    assert {:batch, staged, state} =
             H.Session.Signals.stage_deliver(nil, params("revoked"), state)

    assert staged.receipt.status == "queued"
    refute_receive {^tag, _}
    {:ok, _, store} = Storage.commit(state.store, [staged.writes])
    Effects.apply_effects_list(staged.effects, %{state | store: store})
    assert_receive {^tag, {:error, "function_unavailable", _}}
    assert state.code_signal_waiters == %{}
  end

  test "invalid arguments and unprepared requests cannot register a waiter", ctx do
    assert {:error, "invalid_arguments", _} =
             Signals.call(ctx.fence, %{"topic" => "invalid topic"})

    assert {:reply, {:error, "invalid_arguments", _}, _} =
             Signals.register(%{}, {self(), make_ref()}, ctx.state)

    assert :sys.get_state(ctx.server).code_signal_waiters == %{}
  end

  test "older outer registering after a younger direct wait consumes second", ctx do
    {request, state} = prepare(ctx)
    {direct, state} = direct_wait(state, 25)

    state =
      H.Session.Signals.dispatch_wait_signal(
        1,
        direct,
        %{"topic" => "build"},
        state,
        &Effects.apply_effects_list/2
      )

    assert state.direct_signal_orders[25] == 1
    tag = make_ref()
    {:noreply, state} = Signals.register(request, {self(), tag}, state)
    assert state.signal_wait_order == 2
    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("direct-first"), state)
    assert staged.receipt.consumed_by_task_id == "25"
    state = commit(staged, state)
    refute_receive {^tag, _}
    assert state.direct_signal_orders == %{}
    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("live-second"), state)
    assert staged.receipt.consumed_by_task_id == "20"
    commit(staged, state)
    assert_receive {^tag, {:ok, %{"details" => %{"request_id" => "live-second"}}}}
  end

  test "live registration precedes a later direct wait even with an older task ID", ctx do
    {request, state} = prepare(ctx)
    tag = make_ref()
    {:noreply, state} = Signals.register(request, {self(), tag}, state)
    {direct, state} = direct_wait(state, 15)

    state =
      H.Session.Signals.dispatch_wait_signal(
        1,
        direct,
        %{"topic" => "build"},
        state,
        &Effects.apply_effects_list/2
      )

    assert state.direct_signal_orders[15] == 2
    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("live-first"), state)
    assert staged.receipt.consumed_by_task_id == "20"
    state = commit(staged, state)
    assert_receive {^tag, {:ok, _}}
    assert state.tasks[15].status == "waiting"
  end

  test "live waits from different outer tasks use registration order", ctx do
    younger = %{ctx.state.tasks[20] | id: 25}
    younger = put_in(younger.checkpoint["attempt_id"], 35)
    worker = %{ctx.state.workers[30] | task_id: 25}

    state = %{
      ctx.state
      | tasks: Map.put(ctx.state.tasks, 25, younger),
        workers: Map.put(ctx.state.workers, 35, worker)
    }

    fence = %{ctx.fence | task_id: 25, attempt_id: 35}
    {request, state} = prepare(%{ctx | state: state, fence: fence})
    first = make_ref()
    {:noreply, state} = Signals.register(request, {self(), first}, state)
    {request, state} = prepare(%{ctx | state: state})
    second = make_ref()
    {:noreply, state} = Signals.register(request, {self(), second}, state)
    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("younger-live"), state)
    assert staged.receipt.consumed_by_task_id == "25"
    state = commit(staged, state)
    assert_receive {^first, {:ok, _}}
    refute_receive {^second, _}
    Signals.close(state)
    assert_receive {^second, {:error, "interrupted", _}}
  end

  test "direct waiters also consume in registration rather than task-ID order", ctx do
    {younger, state} = direct_wait(ctx.state, 25)

    state =
      H.Session.Signals.dispatch_wait_signal(
        1,
        younger,
        %{"topic" => "build"},
        state,
        &Effects.apply_effects_list/2
      )

    {older, state} = direct_wait(state, 15)

    state =
      H.Session.Signals.dispatch_wait_signal(
        1,
        older,
        %{"topic" => "build"},
        state,
        &Effects.apply_effects_list/2
      )

    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("younger-first"), state)
    assert staged.receipt.consumed_by_task_id == "25"
    state = commit(staged, state)
    assert state.tasks[15].status == "waiting"
  end

  test "recovered direct waits precede fresh live registrations", ctx do
    {direct, state} = direct_wait(ctx.state, 25)

    state =
      H.Session.Signals.dispatch_wait_signal(
        1,
        direct,
        %{"topic" => "build"},
        state,
        &Effects.apply_effects_list/2
      )

    {:ok, bootstrap, _} = Storage.read_bootstrap(state.store)
    refute Map.has_key?(bootstrap.tasks[25].checkpoint, "signal_wait_order")
    # Recovery discards all runtime registration metadata, not durable waits.
    state = %{state | direct_signal_orders: %{}, signal_wait_order: 0}
    {request, state} = prepare(%{ctx | state: state})
    tag = make_ref()
    {:noreply, state} = Signals.register(request, {self(), tag}, state)

    {:batch, staged, state} =
      H.Session.Signals.stage_deliver(nil, params("recovered-first"), state)

    assert staged.receipt.consumed_by_task_id == "25"
    state = commit(staged, state)
    refute_receive {^tag, _}
    Signals.close(state)
    assert_receive {^tag, {:error, "interrupted", _}}
  end

  test "direct timeout is an error with timed_out details, matching live rejection", ctx do
    {direct, state} = direct_wait(ctx.state, 25)

    state =
      H.Session.Signals.dispatch_wait_signal(
        1,
        direct,
        %{"topic" => "build"},
        state,
        &Effects.apply_effects_list/2
      )

    {:batch, staged, state} = H.Session.Signals.stage_timeout(state.tasks[25], state)
    assert state.direct_signal_orders == %{}
    assert {:append_entry, entry} = Enum.find(staged.writes, &match?({:append_entry, _}, &1))
    assert entry.data["is_error"]
    assert entry.data["diagnostic"] == "signal_timeout"
    assert entry.data["details"]["timed_out"]
  end

  test "callback death through Server leaves the signal available for the next consumer", ctx do
    parent = self()

    child =
      spawn(fn ->
        receive do
          :start -> send(parent, {:wait_result, Signals.call(ctx.fence, %{"topic" => "build"})})
        end
      end)

    on_exit(fn -> if Process.alive?(child), do: Process.exit(child, :kill) end)
    assert :ok = Server.delegate_code_call(ctx.server, ctx.fence, child)
    ref = Process.monitor(child)
    send(child, :start)
    await_waiters(ctx.server, 1)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^ref, :process, ^child, :killed}
    await_waiters(ctx.server, 0)
    assert {:ok, %{status: "queued"}} = deliver(ctx.server, "after-death")

    assert {:ok, %{"details" => %{"request_id" => "after-death"}}} =
             Signals.call(ctx.fence, %{"topic" => "build"})
  end

  test "file reopen never requeues a consumption committed before callback reply", ctx do
    root = Path.join("/private/tmp", "h-signal-commit-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, store} = Storage.open(H.Storage.File, dir: root, session_id: "crash", sync: :none)
    {request, state} = prepare(%{ctx | state: %{ctx.state | store: store}})
    tag = make_ref()
    {:noreply, state} = Signals.register(request, {self(), tag}, state)
    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("committed"), state)
    {:ok, _, store} = Storage.commit(state.store, [staged.writes])
    # Deliberately omit post-commit effects: the coordinator can crash here.
    refute_receive {^tag, _}
    assert :ok = Storage.close(store)
    {:ok, store} = Storage.open(H.Storage.File, dir: root, session_id: "crash", sync: :none)
    {:ok, doc, store} = Storage.get_doc(store, {:session, "signals"})
    signals = H.Session.Signals.from_doc(doc)
    assert signals["records"]["committed"]["consumed_by_task_id"] == "20"
    assert signals["unconsumed"] == %{}
    assert H.Session.Signals.consume_queued(%{state | signals: signals}, "build", 99) == :empty
    assert {:ok, entries, store} = Storage.list_entries(store)
    assert entries == []
    Storage.close(store)
    # Test-owned timers and monitors are not allowed to leak after this probe.
    [{:code_signal_reply, waiter, _}] = staged.effects
    Signals.finish(waiter, {:error, "interrupted", "test cleanup"}, state)
    assert_receive {^tag, {:error, "interrupted", _}}
  end

  test "Server timeout replies once and late delivery stays queued", ctx do
    assert {:error, "signal_timeout", _} =
             Signals.call(ctx.fence, %{"topic" => "build", "timeout_ms" => 100})

    state = :sys.get_state(ctx.server)
    assert state.code_signal_waiters == %{}
    assert state.tasks == ctx.state.tasks
    assert state.workers[30].code_mode_calls == 1
    assert {:ok, %{status: "queued"}} = deliver(ctx.server, "late")
    assert {:ok, _} = Signals.call(ctx.fence, %{"topic" => "build"})
    assert :sys.get_state(ctx.server).workers[30].code_mode_calls == 2
  end

  test "wait without timeout still ends at the outer invocation deadline", ctx do
    state = ctx.state
    state = put_in(state.workers[30].deadline_mono_ms, System.monotonic_time(:millisecond) + 100)

    :sys.replace_state(ctx.server, fn _ -> state end)
    assert {:error, "invocation_expired", _} = Signals.call(ctx.fence, %{"topic" => "build"})
    assert :sys.get_state(ctx.server).code_signal_waiters == %{}
  end

  test "failed consumption commit never returns success or advances the queue", ctx do
    {:batch, staged, state} = H.Session.Signals.stage_deliver(nil, params("failed"), ctx.state)
    {:ok, _, store} = Storage.commit(state.store, [staged.writes])
    {request, state} = prepare(%{ctx | state: %{state | store: store}})
    state = %{state | store: {H.Test.CodeModeSignalFailedStore, nil}}

    assert {:stop, {:shutdown, {:storage_failed, :eio}}, failed} =
             Signals.register(request, {self(), make_ref()}, state)

    assert failed.storage_failed
    assert failed.signals == state.signals
    assert failed.tasks == state.tasks
  end

  test "queued dedup keys survive more than 512 deliveries and settled-history trimming", ctx do
    state =
      Enum.reduce(1..520, ctx.state, fn n, state ->
        {:batch, staged, next} =
          H.Session.Signals.stage_deliver(nil, params("queued-#{n}"), state)

        {:ok, _, store} = Storage.commit(next.store, [staged.writes])
        %{next | store: store}
      end)

    assert map_size(state.signals["records"]) == 520

    assert {:immediate, nil, {:ok, %{status: "queued"}}, [], ^state} =
             H.Session.Signals.stage_deliver(nil, params("queued-1"), state)

    assert {:immediate, nil, {:error, {:conflict, _}}, [], ^state} =
             H.Session.Signals.stage_deliver(nil, %{params("queued-1") | payload: false}, state)

    state =
      Enum.reduce(1..519, state, fn _, acc ->
        {:ok, _, doc, write} = H.Session.Signals.consume_queued(acc, "build", 20)
        {:ok, _, store} = Storage.commit(acc.store, [[write]])
        %{acc | signals: doc, store: store}
      end)

    assert map_size(state.signals["records"]) == 513
    assert state.signals["records"]["queued-520"]["status"] == "queued"
    assert length(state.signals["unconsumed"]["build"]) == 1

    assert {:immediate, nil, {:ok, %{status: "queued"}}, [], ^state} =
             H.Session.Signals.stage_deliver(nil, params("queued-520"), state)

    # Recover a legacy queue whose dedup index was already trimmed.
    legacy = Map.put(state.signals, "records", %{})
    restored = H.Session.Signals.from_doc(legacy)
    assert restored["records"]["queued-520"]["status"] == "queued"
  end

  defp direct_wait(state, id) do
    direct =
      H.Task.new(%{
        id: id,
        kind: "tool_call",
        owner: {:task, 10},
        checkpoint: %{
          "name" => "wait_signal",
          "conversation_id" => 1,
          "call_id" => "direct-#{id}"
        }
      })

    generation =
      H.Task.new(%{
        id: 10,
        kind: "generation",
        owner: {:conversation, 1},
        status: "waiting",
        checkpoint: %{"tool_task_ids" => [20, id], "conversation_id" => 1}
      })

    {direct, %{state | tasks: Map.merge(state.tasks, %{id => direct, 10 => generation})}}
  end

  defp commit(staged, state) do
    {:ok, _, store} = Storage.commit(state.store, [staged.writes])
    Effects.apply_effects_list(staged.effects, %{state | store: store})
  end

  defp await_waiters(server, count) do
    deadline = System.monotonic_time(:millisecond) + 2_000

    await = fn again ->
      state = :sys.get_state(server)

      cond do
        map_size(state.code_signal_waiters) == count -> state
        System.monotonic_time(:millisecond) >= deadline -> flunk("waiter count did not settle")
        true -> again.(again)
      end
    end

    await.(await)
  end

  defp prepare(ctx, args \\ %{"topic" => "build"}) do
    request = %{fence: ctx.fence, function: "signals.wait", args: args, phase: :prepare}
    assert {{:ok, dispatch}, state} = Live.authorize(request, self(), ctx.state)
    {Map.merge(request, %{phase: :execute, fingerprint: dispatch.fingerprint}), state}
  end

  defp params(id), do: %{request_id: id, topic: "build", payload: %{"ready" => true}}
  defp deliver(server, id), do: Server.deliver_signal(server, params(id))
end
