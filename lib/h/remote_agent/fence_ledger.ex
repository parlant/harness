defmodule H.RemoteAgent.FenceLedger do
  @moduledoc false

  def validate_lease_ms(nil), do: {:ok, nil}
  def validate_lease_ms(ms) when is_integer(ms) and ms > 0, do: {:ok, ms}
  def validate_lease_ms(_), do: {:error, :invalid_lease_ms}

  def allocate_and_validate_fence(opts, state) do
    raw_session = Keyword.get(opts, :session_id)
    raw_inc = Keyword.get(opts, :incarnation)
    raw_task = Keyword.get(opts, :task_id)
    raw_attempt = Keyword.get(opts, :attempt_id)

    mode = if is_nil(raw_attempt), do: :auto, else: :explicit
    seq = state.next_auto_seq
    session_id = raw_session || "anon"
    incarnation = raw_inc || 0
    task_id = raw_task || 0
    attempt_id = if mode == :auto, do: "auto-#{seq}", else: raw_attempt
    fence = {session_id, incarnation, task_id, attempt_id}

    cond do
      Map.has_key?(state.active_ops, fence) ->
        {:error, :stale_fence}

      mode == :explicit and MapSet.member?(state.seen_fences, fence) ->
        {:error, :stale_fence}

      is_integer(incarnation) and
          incarnation < Map.get(state.session_incarnations, session_id, incarnation) ->
        {:error, :stale_fence}

      mode == :explicit and is_integer(attempt_id) and
          attempt_id <= Map.get(state.task_attempts, {session_id, incarnation, task_id}, -1) ->
        {:error, :stale_fence}

      true ->
        {seen_fences, task_attempts} =
          maybe_prune_prior_incarnations(state, session_id, incarnation)

        session_incarnations =
          if not is_nil(raw_session) and is_integer(incarnation) do
            Map.update(state.session_incarnations, session_id, incarnation, &max(&1, incarnation))
          else
            state.session_incarnations
          end

        {seen_fences, task_attempts} =
          record_attempt_fence({seen_fences, task_attempts}, fence, mode)

        next_state = %{
          state
          | seen_fences: seen_fences,
            session_incarnations: session_incarnations,
            task_attempts: task_attempts,
            next_auto_seq: if(mode == :auto, do: seq + 1, else: seq)
        }

        {:ok, fence, next_state}
    end
  end

  defp maybe_prune_prior_incarnations(state, session_id, incarnation)
       when is_integer(incarnation) do
    case Map.get(state.session_incarnations, session_id) do
      prev_inc when is_integer(prev_inc) and incarnation > prev_inc ->
        pruned_seen =
          state.seen_fences
          |> Enum.reject(fn
            {^session_id, inc, _tid, _aid} when is_integer(inc) and inc < incarnation -> true
            _ -> false
          end)
          |> MapSet.new()

        pruned_attempts =
          Map.reject(state.task_attempts, fn
            {{^session_id, inc, _tid}, _aid} when is_integer(inc) and inc < incarnation -> true
            _ -> false
          end)

        {pruned_seen, pruned_attempts}

      _ ->
        {state.seen_fences, state.task_attempts}
    end
  end

  defp maybe_prune_prior_incarnations(state, _session_id, _incarnation),
    do: {state.seen_fences, state.task_attempts}

  defp record_attempt_fence({seen_fences, task_attempts}, _fence, :auto) do
    {seen_fences, task_attempts}
  end

  defp record_attempt_fence(
         {seen_fences, task_attempts},
         {session_id, incarnation, task_id, attempt_id},
         :explicit
       )
       when is_integer(incarnation) and is_integer(attempt_id) do
    updated_attempts =
      Map.update(
        task_attempts,
        {session_id, incarnation, task_id},
        attempt_id,
        &max(&1, attempt_id)
      )

    {seen_fences, updated_attempts}
  end

  defp record_attempt_fence({seen_fences, task_attempts}, fence, :explicit) do
    {MapSet.put(seen_fences, fence), task_attempts}
  end
end
