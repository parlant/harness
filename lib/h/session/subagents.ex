defmodule H.Session.Subagents do
  @moduledoc """
  Coordinator-managed subagent delegation lifecycle for `H.Session.Server`.

  Persists idempotent child intent (`memos`) and `"waiting"` state before
  calling `H.Daemon`, dispatches child sessions and submissions outside storage
  commits, holds zero `Task.Supervisor` workers while parked, wakes on
  `{:submission_settled, outcome}`, and recovers idempotently across crashes
  and VM restarts.
  """

  alias H.Session.Subagents.{Dispatch, Settlement, Watches}

  @doc """
  Validates semantic arguments for a `"subagent"` tool call and dispatches or
  parks it according to `mode` (`"wait"`, `"start"`, `"await"`, `"steer"`, `"abort"`).
  """
  @spec spawn_or_dispatch(pos_integer(), map(), map(), map(), ([term()], map() -> map())) :: map()
  defdelegate spawn_or_dispatch(cid, tool_task, validated_args, state, apply_effects_fn),
    to: Dispatch

  @doc """
  Re-attaches and re-watches a parked `"waiting"` subagent tool task after
  coordinator crash or VM restart.
  """
  @spec resume_waiting(pos_integer(), pos_integer(), map()) :: map()
  defdelegate resume_waiting(cid, tool_task_id, state), to: Dispatch

  @doc """
  Stages settlement for a waiting `"subagent"` tool task when
  `{:submission_settled, outcome}` arrives.
  """
  @spec stage_settled(map(), map()) :: {:skip, map()} | {:batch, map(), map()}
  defdelegate stage_settled(outcome, state), to: Settlement

  @doc """
  Stages an error tool result when subagent dispatch, attach, or watch fails.
  """
  @spec stage_failed(pos_integer(), term(), map()) :: {:skip, map()} | {:batch, map(), map()}
  defdelegate stage_failed(tool_task_id, reason, state), to: Settlement

  @doc "Removes a task from submission watch tracking after settlement or abort."
  @spec remove_watch(map(), String.t(), String.t(), pos_integer()) :: map()
  defdelegate remove_watch(state, child_sid, child_req_id, task_id), to: Watches

  @doc "Unregisters submission and runtime topics when their last waiter leaves."
  @spec unwatch(String.t(), String.t(), map()) :: map()
  defdelegate unwatch(child_sid, child_req_id, state), to: Watches

  @doc "Accepts the child coordinator's runtime view for the exact watched submissions."
  @spec handle_submission_runtime(String.t(), map(), map()) :: map()
  defdelegate handle_submission_runtime(child_sid, runtime, state), to: Watches

  @doc """
  Propagates a parent conversation abort to an owned child session.
  """
  @spec abort_child(String.t(), pos_integer() | nil, String.t() | nil, map()) :: map()
  defdelegate abort_child(child_sid, child_cid, reason, state), to: Dispatch

  @doc """
  Builds `H.Daemon` options targeting the same isolated runtime/catalog/provider
  as the parent session.
  """
  @spec child_daemon_opts(map()) :: keyword()
  defdelegate child_daemon_opts(state), to: Dispatch
end
