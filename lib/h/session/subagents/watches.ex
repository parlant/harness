defmodule H.Session.Subagents.Watches do
  @moduledoc false

  alias H.Daemon
  alias H.Session.Server.{State, Stream}
  alias H.Session.Subagents.Dispatch

  @spec watch_and_track(String.t(), String.t(), pos_integer(), map()) :: map()
  def watch_and_track(child_sid, child_req_id, task_id, state) do
    child_opts = Dispatch.child_daemon_opts(state, state.tasks[task_id])
    topic = {:submission_runtime, child_sid}
    active? = state.pubsub && Process.whereis(state.pubsub)
    new_watch? = active? && topic not in Registry.keys(state.pubsub, self())
    if new_watch?, do: Registry.register(state.pubsub, topic, nil)

    child_opts = Keyword.put(child_opts, :submission_runtime_watcher, self())

    case Daemon.watch_submission(child_sid, child_req_id, self(), child_opts) do
      {:ok, {:pending, outcome}} ->
        key = {child_sid, child_req_id}

        watch = %{
          tasks: MapSet.new([task_id]),
          submission_id: to_string(outcome.submission_id),
          conversation_id: outcome.conversation_id,
          runtime: nil
        }

        watches =
          Map.update(state.subagent_watches, key, watch, fn existing ->
            %{existing | tasks: MapSet.put(existing.tasks, task_id)}
          end)

        state = %{state | subagent_watches: watches}
        Stream.broadcast_subagent_waits(state, state.tasks[task_id].checkpoint["conversation_id"])
        state

      {:ok, {:settled, outcome}} ->
        if new_watch?, do: Registry.unregister(state.pubsub, topic)
        send(self(), {:submission_settled, outcome})
        state

      {:error, reason} ->
        if new_watch?, do: Registry.unregister(state.pubsub, topic)
        send(self(), {:subagent_failed, task_id, reason})
        state
    end
  end

  @spec remove_watch(map(), String.t(), String.t(), pos_integer()) :: map()
  def remove_watch(state, child_sid, child_req_id, task_id) do
    key = {child_sid, child_req_id}

    case state.subagent_watches[key] do
      nil ->
        state

      watch ->
        tasks = MapSet.delete(watch.tasks, task_id)

        watches =
          if MapSet.size(tasks) == 0,
            do: Map.delete(state.subagent_watches, key),
            else: Map.put(state.subagent_watches, key, %{watch | tasks: tasks})

        %{state | subagent_watches: watches}
    end
  end

  @spec unwatch(String.t(), String.t(), map()) :: map()
  def unwatch(child_sid, child_req_id, state) do
    unless Map.has_key?(state.subagent_watches, {child_sid, child_req_id}) do
      Daemon.unwatch_submission(child_sid, child_req_id, Dispatch.child_daemon_opts(state))
    end

    unless Enum.any?(state.subagent_watches, fn {{sid, _}, _} -> sid == child_sid end) do
      if state.pubsub && Process.whereis(state.pubsub) do
        Registry.unregister(state.pubsub, {:submission_runtime, child_sid})
      end
    end

    state
  end

  @spec handle_submission_runtime(String.t(), map(), map()) :: map()
  def handle_submission_runtime(child_sid, runtime, state) do
    {watches, changed_cids} =
      Enum.map_reduce(state.subagent_watches, MapSet.new(), fn
        {{^child_sid, _} = key, watch}, cids ->
          child = Map.get(runtime, watch.submission_id)

          if child == watch.runtime do
            {{key, watch}, cids}
          else
            cids =
              Enum.reduce(watch.tasks, cids, fn tid, acc ->
                case state.tasks[tid] do
                  %{status: "waiting", checkpoint: %{"conversation_id" => cid}} ->
                    MapSet.put(acc, cid)

                  _ ->
                    acc
                end
              end)

            {{key, %{watch | runtime: child}}, cids}
          end

        entry, cids ->
          {entry, cids}
      end)

    if MapSet.size(changed_cids) == 0 do
      state
    else
      next = %{state | subagent_watches: Map.new(watches)}
      Enum.each(changed_cids, &Stream.broadcast_subagent_waits(next, &1))
      State.maybe_report_catalog_runtime(state, next)
      next
    end
  end
end
