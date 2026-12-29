defmodule H.Session.CodeMode.Signals do
  @moduledoc false

  alias H.Session.CodeMode.Live
  alias H.Session.{Server, Signals}
  alias H.Storage

  # Preparation counts the host call. Execution, queue inspection and waiter
  # registration share one coordinator callback, closing the lost-wakeup gap.
  def call(fence, args) do
    request = %{fence: fence, function: "signals.wait", args: args, phase: :prepare}

    with {:ok, dispatch} <- Server.authorize_code_call(fence.server, request) do
      request =
        Map.merge(request, %{
          phase: :execute,
          fingerprint: dispatch.fingerprint,
          args: dispatch.args
        })

      Server.wait_code_signal(fence.server, request)
    end
  end

  def register(%{function: "signals.wait", phase: :execute} = request, {pid, _} = from, state) do
    case Live.authorize(request, pid, state) do
      {:ok, state} ->
        # Authorization resolves and validates the same arguments under the
        # pinned contract. WaitSignal has no dispatch-specific argument defaults.
        case Signals.consume_queued(state, request.args["topic"], request.fence.task_id) do
          :empty -> park(request, from, state)
          {:ok, signal, doc, write} -> consume(signal, doc, write, state)
        end

      {error, state} ->
        {:reply, error, state}
    end
  end

  def register(_request, _from, state) do
    {:reply, {:error, "invalid_arguments", "Expected a prepared signals.wait call."}, state}
  end

  def oldest(state, topic) do
    {waiters, effects, state} =
      state.code_signal_waiters
      |> Map.values()
      |> Enum.sort_by(&{&1.request.fence.task_id, &1.order})
      |> Enum.reduce({[], [], state}, fn waiter, {valid, effects, acc} ->
        case valid_waiter(waiter, acc) do
          :ok ->
            {[waiter | valid], effects, acc}

          error ->
            effect = {:code_signal_reply, waiter, error}
            acc = %{acc | code_signal_waiters: Map.delete(acc.code_signal_waiters, waiter.id)}
            {valid, [effect | effects], acc}
        end
      end)

    {waiters |> Enum.reverse() |> Enum.find(&(&1.topic == topic)), Enum.reverse(effects), state}
  end

  # Removing only the staged map entry prevents a second delivery in the same
  # drain from selecting it. Timer/monitor cleanup and reply happen after commit.
  def stage_consumed(waiter, signal, state) do
    effect = {:code_signal_reply, waiter, {:ok, Signals.signal_output(signal)}}
    {[effect], %{state | code_signal_waiters: Map.delete(state.code_signal_waiters, waiter.id)}}
  end

  def finish(waiter, reply, state) do
    Process.cancel_timer(waiter.timer)
    Process.demonitor(waiter.monitor, [:flush])
    Process.demonitor(waiter.owner_monitor, [:flush])
    GenServer.reply(waiter.from, reply)
    %{state | code_signal_waiters: Map.delete(state.code_signal_waiters, waiter.id)}
  end

  def timeout(id, state) do
    case state.code_signal_waiters[id] do
      nil -> state
      waiter -> finish(waiter, timeout_error(waiter), state)
    end
  end

  def down(ref, state) do
    Enum.reduce(state.code_signal_waiters, state, fn {_id, waiter}, acc ->
      if ref in [waiter.monitor, waiter.owner_monitor],
        do: finish(waiter, interrupted(), acc),
        else: acc
    end)
  end

  def close(state) do
    Enum.reduce(state.code_signal_waiters, state, fn {_id, waiter}, acc ->
      finish(waiter, interrupted(), acc)
    end)
  end

  defp park(request, {pid, _} = from, state) do
    worker = state.workers[request.fence.attempt_id]
    now = System.monotonic_time(:millisecond)
    requested = request.args["timeout_ms"]

    deadline =
      if requested,
        do: min(now + requested, worker.deadline_mono_ms),
        else: worker.deadline_mono_ms

    id = make_ref()
    order = state.code_signal_order + 1

    waiter = %{
      id: id,
      order: order,
      request: request,
      from: from,
      owner: worker.pid,
      topic: request.args["topic"],
      deadline: deadline,
      invocation_deadline?: deadline == worker.deadline_mono_ms,
      monitor: Process.monitor(pid),
      owner_monitor: Process.monitor(worker.pid),
      timer: Process.send_after(self(), {:code_signal_timeout, id}, max(0, deadline - now))
    }

    {:noreply,
     %{
       state
       | code_signal_waiters: Map.put(state.code_signal_waiters, id, waiter),
         code_signal_order: order
     }}
  end

  defp consume(signal, doc, write, state) do
    case Storage.commit(state.store, [[write]]) do
      {:ok, %{seqs: [seq], refused: nil}, store} ->
        {:reply, {:ok, Signals.signal_output(signal)},
         %{state | store: store, seq: seq, signals: doc}}

      {:error, reason} ->
        {:stop, {:shutdown, {:storage_failed, reason}}, %{state | storage_failed: true}}
    end
  end

  defp valid_waiter(waiter, state) do
    cond do
      not Process.alive?(elem(waiter.from, 0)) or not Process.alive?(waiter.owner) ->
        interrupted()

      System.monotonic_time(:millisecond) >= waiter.deadline ->
        timeout_error(waiter)

      true ->
        case Live.authorize(waiter.request, elem(waiter.from, 0), state) do
          {:ok, _state} -> :ok
          {error, _state} -> error
        end
    end
  end

  defp timeout_error(%{invocation_deadline?: true}),
    do:
      {:error, "invocation_expired",
       "Code invocation exceeded its execution deadline. Submit new code."}

  defp timeout_error(waiter),
    do: {:error, "signal_timeout", "Timed out waiting for signal on topic \"#{waiter.topic}\"."}

  defp interrupted,
    do: {:error, "interrupted", "Code invocation is no longer available. Submit new code."}
end
