defmodule H.Session.Server.Effects do
  @moduledoc false

  alias H.Session.{Subagents, UserShell}
  alias H.Session.Server.{Generation, State, Tools, WorkspaceWait}

  @spec apply_effects_list([term()], map()) :: map()
  def apply_effects_list([], state), do: state

  def apply_effects_list([effect | rest], state) do
    next_state = apply_effect(effect, state)
    apply_effects_list(rest, next_state)
  end

  @spec apply_effect(term(), map()) :: map()
  def apply_effect({:code_signal_reply, waiter, reply}, state) do
    H.Session.CodeMode.Signals.finish(waiter, reply, state)
  end

  def apply_effect({:spawn_generation, cid, tid}, state) do
    if State.draining?(state),
      do: state,
      else: Generation.spawn_generation_worker(cid, tid, state)
  end

  def apply_effect({:spawn_tool, cid, tid}, state) do
    if State.draining?(state),
      do: state,
      else: Tools.spawn_worker(cid, tid, state, &apply_effects_list/2)
  end

  def apply_effect({:spawn_user_shell, cid, tid}, state) do
    case Map.get(state.tasks, tid) do
      %{checkpoint: %{"phase" => "workspace_wait"}} ->
        if State.draining?(state), do: state, else: UserShell.spawn_worker(cid, tid, state)

      _ ->
        UserShell.spawn_worker(cid, tid, state)
    end
  end

  def apply_effect({:spawn_compaction, cid, tid}, state) do
    if State.draining?(state),
      do: state,
      else: Generation.spawn_compaction_worker(cid, tid, state)
  end

  def apply_effect({:arm_wake_timer, tid, delay_ms}, state) do
    if State.draining?(state) do
      cancel_wake_timer(tid, state)
    else
      state = cancel_wake_timer(tid, state)
      token = make_ref()
      ref = Process.send_after(self(), {:wake_task, tid, token}, delay_ms)
      %{state | wake_timers: Map.put(state.wake_timers, tid, {ref, token})}
    end
  end

  def apply_effect({:cancel_wake_timer, tid}, state) do
    cancel_wake_timer(tid, state)
  end

  def apply_effect({:watch_wait_signal, topic}, state) do
    if Generation.valid_wait_topic?(topic) do
      if MapSet.member?(state.wait_watches, topic) do
        state
      else
        if state.pubsub && Process.whereis(state.pubsub) do
          Registry.register(state.pubsub, {:wait_signal, topic}, nil)
        end

        state = %{state | wait_watches: MapSet.put(state.wait_watches, topic)}
        maybe_wake_if_wait_signal_ready(topic, state)
        state
      end
    else
      state
    end
  end

  def apply_effect({:maybe_unwatch_wait_signal, topic}, state) do
    if is_binary(topic) and MapSet.member?(state.wait_watches, topic) and
         not has_wait_task?(state, topic) do
      if state.pubsub && Process.whereis(state.pubsub) do
        Registry.unregister(state.pubsub, {:wait_signal, topic})
      end

      %{state | wait_watches: MapSet.delete(state.wait_watches, topic)}
    else
      state
    end
  end

  def apply_effect({:kill_worker, attempt_id, pid, ref}, state) do
    Process.demonitor(ref, [:flush])
    worker = Map.get(state.workers, attempt_id)
    if worker && worker.abort_ref, do: send(pid, {:abort_exec, worker.abort_ref})
    State.terminate_worker_pid(state.task_sup, pid)
    %{state | workers: Map.delete(state.workers, attempt_id)}
  end

  def apply_effect({:stop_workspace_holder, cid, task_id, lease_id}, state) do
    WorkspaceWait.stop_holder(cid, task_id, lease_id, state)
  end

  def apply_effect({:release_lease, cid}, state) do
    State.release_lease(cid, state)
  end

  def apply_effect({:resume_subagent, cid, tid}, state) do
    if State.draining?(state), do: state, else: Subagents.resume_waiting(cid, tid, state)
  end

  def apply_effect({:unwatch_subagent, child_sid, child_req_id}, state) do
    Subagents.unwatch(child_sid, child_req_id, state)
  end

  def apply_effect(:cleanup_code_subagents, state) do
    H.Session.CodeMode.LiveSubagents.schedule(state)
  end

  def apply_effect({:abort_subagent, child_sid, child_cid, reason}, state) do
    Subagents.abort_child(child_sid, child_cid, reason, state)
  end

  @spec cancel_wake_timer(pos_integer(), map()) :: map()
  def cancel_wake_timer(tid, state) do
    case Map.pop(state.wake_timers, tid) do
      {nil, _timers} ->
        state

      {timer_entry, timers} ->
        cancel_timer_entry(timer_entry)
        %{state | wake_timers: timers}
    end
  end

  @spec cancel_all_wake_timers(map()) :: map()
  def cancel_all_wake_timers(state) do
    Enum.each(state.wake_timers, fn {_tid, timer_entry} -> cancel_timer_entry(timer_entry) end)
    %{state | wake_timers: %{}}
  end

  @spec consume_wake_timer(pos_integer(), term(), map()) :: {:ok, map()} | {:stale, map()}
  def consume_wake_timer(tid, :untagged, state) do
    {:ok, cancel_wake_timer(tid, state)}
  end

  def consume_wake_timer(tid, token, state) do
    case Map.get(state.wake_timers, tid) do
      {_ref, ^token} ->
        {:ok, %{state | wake_timers: Map.delete(state.wake_timers, tid)}}

      _ ->
        {:stale, state}
    end
  end

  @spec valid_worker_message?(map(), pos_integer(), pos_integer(), pos_integer()) :: boolean()
  def valid_worker_message?(state, inc, tid, attempt_id) do
    inc == state.incarnation and
      match?(%{^attempt_id => %{task_id: ^tid}}, state.workers)
  end

  @spec valid_worker_stream_message?(
          map(),
          pos_integer(),
          pos_integer(),
          pos_integer(),
          pos_integer()
        ) :: boolean()
  def valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
    inc == state.incarnation and
      match?(%{^attempt_id => %{task_id: ^tid, conv_id: ^cid}}, state.workers)
  end

  defp cancel_timer_entry({ref, _token}) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer_entry(ref) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer_entry(_), do: :ok

  defp has_wait_task?(state, topic) do
    Enum.any?(state.tasks, fn {_id, task} ->
      task.status == "sleeping" and
        get_in(task.wake, ["reason"]) == "wait" and
        get_in(task.wake, ["topic"]) == topic
    end)
  end

  defp maybe_wake_if_wait_signal_ready("account_policy:openai_codex" = topic, state) do
    case state.provider_config[:codex_account_policy] do
      %{module: mod, sources: sources} when is_atom(mod) and is_list(sources) ->
        model = state.default_model || "openai_codex:gpt-6.2-sol"

        ordered =
          try do
            mod.order(model, sources)
          rescue
            _ -> []
          catch
            _, _ -> []
          end

        if is_list(ordered) and ordered != [] do
          send(self(), {:wait_signal, topic})
        end

      _ ->
        :ok
    end
  end

  defp maybe_wake_if_wait_signal_ready(_topic, _state), do: :ok
end
