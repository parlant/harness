defmodule H.Session.Server.Generation do
  @moduledoc """
  Generation and compaction worker spawning, auto-compaction promotion,
  provider retry/wait policy, and completion/cancellation/abort settlement for
  `H.Session.Server`.
  """

  alias H.Session.Server.Generation.{Budget, CompactionRun, Retry, Turn}
  alias H.Session.Server.StagedBatch

  @doc "Returns `true` if `topic` is a valid bounded wait-signal topic string."
  @spec valid_wait_topic?(term()) :: boolean()
  defdelegate valid_wait_topic?(topic), to: Retry

  @doc "Returns `true` when `task` permits automatic inference replay across restarts/retries."
  @spec replay_inference?(map()) :: boolean()
  defdelegate replay_inference?(task), to: Retry

  @doc "Computes exponential backoff delay (capped at 60s) for `attempt`."
  @spec retry_delay_ms(map(), pos_integer()) :: non_neg_integer()
  defdelegate retry_delay_ms(state, attempt), to: Retry

  @doc "Stages a sleeping task + `live` retry metadata before arming the backoff timer."
  @spec schedule_inference_retry(map(), map(), integer()) ::
          {[H.Storage.write()], map(), non_neg_integer(), map()}
  defdelegate schedule_inference_retry(params, state, now), to: Retry

  @doc "Stages a sleeping task + `live` wait metadata before watching topics and arming wake timers."
  @spec schedule_inference_wait(map(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()], map()}
  defdelegate schedule_inference_wait(params, state, now), to: Retry

  @doc "Wakes a sleeping generation or compaction task back to `pending` and schedules spawn."
  @spec stage_wake(pos_integer(), map()) :: {:skip, map()} | {:batch, StagedBatch.t(), map()}
  defdelegate stage_wake(tid, state), to: Retry

  @doc "Wakes all tasks parked on wait-signal `topic`."
  @spec stage_wait_signal(term(), map()) ::
          {:skip, map()}
          | {:immediate, nil, nil, [term()], map()}
          | {:batch, StagedBatch.t(), map()}
  defdelegate stage_wait_signal(topic, state), to: Retry

  @doc "Launches an assistant generation worker (or promotes to automatic compaction when over threshold)."
  @spec spawn_generation_worker(pos_integer(), pos_integer(), map()) :: map()
  defdelegate spawn_generation_worker(cid, gen_task_id, state), to: Turn

  @doc "Launches a summarization compaction worker after persisting running intent."
  @spec spawn_compaction_worker(pos_integer(), pos_integer(), map()) :: map()
  defdelegate spawn_compaction_worker(cid, comp_task_id, state), to: CompactionRun

  @doc "Stages completion, cancellation, or error settlement for a generation or compaction worker."
  @spec stage_done(
          pos_integer(),
          pos_integer(),
          {:generation_result, term()} | {:compaction_result, term()},
          map()
        ) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_done(tid, attempt_id, {:generation_result, gen_result}, state) do
    Turn.stage_done(tid, attempt_id, gen_result, state)
  end

  def stage_done(tid, attempt_id, {:compaction_result, comp_res}, state) do
    CompactionRun.stage_done(tid, attempt_id, comp_res, state)
  end

  @doc "Aborts a non-terminal generation run and any child tool calls."
  @spec abort_generation_run(map(), pos_integer(), String.t(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()]}
  defdelegate abort_generation_run(gen_task, cid, reason, state, now), to: Turn

  @doc "Aborts a non-terminal compaction run."
  @spec abort_compaction_run(map(), pos_integer(), String.t(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()]}
  defdelegate abort_compaction_run(comp_task, cid, reason, state, now), to: CompactionRun

  @doc "Appends an aborted assistant partial entry if any text, thinking, or tool calls were streamed."
  @spec maybe_append_aborted_partial(pos_integer(), map() | nil, map(), integer()) ::
          {[H.Storage.write()], map()}
  defdelegate maybe_append_aborted_partial(cid, live, state, now), to: Turn

  @doc "Formats a `\"compaction_failure\"` live document map."
  @spec compaction_failure(map() | nil, map(), String.t(), String.t()) :: map()
  defdelegate compaction_failure(live, task, code, message), to: CompactionRun

  @doc """
  Checks whether `gen_task` has reached or exceeded the conversation's configured
  `agent["budget"]` (`max_turns`, `max_cost_usd`, `max_elapsed_ms`).
  """
  @spec check_run_budget(map(), pos_integer(), map(), integer(), keyword()) ::
          :ok | {:exceeded, map()}
  def check_run_budget(gen_task, cid, state, now, opts \\ []) do
    Budget.check_run_budget(gen_task, cid, state, now, opts)
  end

  @doc false
  defdelegate run_generation_worker(spec), to: Turn

  @doc false
  defdelegate run_compaction_worker(spec), to: CompactionRun
end
