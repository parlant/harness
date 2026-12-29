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

  test "direct and live consumers retain deterministic task-ID ordering", ctx do
    for direct_id <- [15, 25] do
      {request, state} = prepare(ctx)
      tag = make_ref()
      {:noreply, state} = Signals.register(request, {self(), tag}, state)

      direct =
        H.Task.new(%{
          id: direct_id,
          kind: "tool_call",
          owner: {:task, 10},
          status: "waiting",
          checkpoint: %{"name" => "wait_signal", "conversation_id" => 1, "call_id" => "direct"},
          wake: %{"on" => "signal", "topic" => "build"}
        })

      generation =
        H.Task.new(%{
          id: 10,
          kind: "generation",
          owner: {:conversation, 1},
          status: "waiting",
          checkpoint: %{"tool_task_ids" => [20, direct_id], "conversation_id" => 1}
        })

      state = %{state | tasks: Map.merge(state.tasks, %{direct_id => direct, 10 => generation})}
      {:batch, staged, next} = H.Session.Signals.stage_deliver(nil, params("competing"), state)
      assert staged.receipt.consumed_by_task_id == to_string(min(direct_id, 20))
      {:ok, _, store} = Storage.commit(next.store, [staged.writes])
      next = Effects.apply_effects_list(staged.effects, %{next | store: store})

      if direct_id < 20 do
        assert next.tasks[direct_id].status == "terminal"
        assert map_size(next.code_signal_waiters) == 1
        refute_receive {^tag, _}
        Signals.close(next)
        assert_receive {^tag, {:error, "interrupted", _}}
      else
        assert next.tasks[direct_id].status == "waiting"
        assert next.code_signal_waiters == %{}
        assert_receive {^tag, {:ok, _}}
        refute Enum.any?(staged.writes, &match?({:append_entry, _}, &1))
      end
    end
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
