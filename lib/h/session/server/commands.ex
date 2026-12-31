defmodule H.Session.Server.Commands do
  @moduledoc """
  Command envelope deduplication and staging (`submit`, `fork`, `fork_and_submit`,
  `configure`, `abort`, `approve_tool`, `workspace_wait`, `withdraw`, `rename`,
  `compact`, and `user_shell` delegation) for `H.Session.Server`.
  """

  alias H.Session.Server.Commands.{Abort, Approval, Branch, Compact, Context, Submit, Workspace}
  alias H.Session.Server.{StagedBatch, State, Submissions}
  alias H.Session.UserShell
  alias H.Submission

  @doc "Deduplicates a command envelope by `request_id` + fingerprint and stages its state transition."
  @spec stage(term(), map(), map(), [StagedBatch.t()]) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage(from, cmd, state, staged_rev) do
    req_id = cmd.request_id
    cid = cmd.conversation_id
    command = cmd.command
    args = cmd.args
    fingerprint = Submission.fingerprint(command, cid, args)

    case Submissions.lookup(state, req_id) do
      {:ok, existing, next_state} ->
        if existing.fingerprint == fingerprint do
          {:immediate, from, {:ok, Submission.to_receipt(existing, next_state.seq)}, [],
           next_state}
        else
          {:immediate, from,
           {:error, {:conflict, "request_id already used with different payload"}}, [],
           next_state}
        end

      {:not_found, next_state} ->
        if Map.has_key?(next_state.conversations, cid) do
          ctx = %Context{
            from: from,
            command: command,
            cid: cid,
            request_id: req_id,
            fingerprint: fingerprint,
            args: args,
            now: System.system_time(:millisecond)
          }

          dispatch(ctx, next_state, staged_rev)
        else
          {:immediate, from, {:error, :not_found}, [], next_state}
        end
    end
  end

  @doc "Aborts all active tasks across all conversations in the session."
  @spec stage_abort_all(term(), String.t() | nil, map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  defdelegate stage_abort_all(from, reason, state), to: Abort

  @doc "Seeds a list of entries into `cid` with fresh session-local entry IDs and remapped compaction boundaries."
  @spec stage_seed_entries(term(), pos_integer(), [map()], map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  defdelegate stage_seed_entries(from, cid, raw_entries, state), to: Branch

  @doc "Stages cancellation of the current workspace lease holder when fenced by `lease_id`."
  @spec stage_stop_workspace_holder(term(), {String.t(), pos_integer()}, term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  defdelegate stage_stop_workspace_holder(cwd, holder, lease_id, state), to: Abort

  @doc "Stages `user_shell` completion and drains any queued inbox or compaction work."
  @spec stage_user_shell_done(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  defdelegate stage_user_shell_done(tid, attempt_id, result, state), to: Submit

  @doc "Stages `user_shell` crash settlement and drains any queued inbox or compaction work."
  @spec stage_user_shell_crashed(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  defdelegate stage_user_shell_crashed(tid, attempt_id, reason, state), to: Submit

  # Command dispatch

  defp dispatch(%Context{command: "submit"} = ctx, state, _staged_rev) do
    Submit.stage_submit(ctx, state)
  end

  defp dispatch(%Context{command: "fork"} = ctx, state, _staged_rev) do
    Branch.stage_fork(ctx, :fork_only, state)
  end

  defp dispatch(%Context{command: "fork_and_submit", from: from} = ctx, state, _staged_rev) do
    if State.cwd_available?(state) do
      Branch.stage_fork(ctx, :fork_and_submit, state)
    else
      {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
    end
  end

  defp dispatch(%Context{command: "configure"} = ctx, state, _staged_rev) do
    Branch.stage_configure(ctx, state)
  end

  defp dispatch(%Context{command: "abort"} = ctx, state, _staged_rev) do
    Abort.stage_abort(ctx, state)
  end

  defp dispatch(%Context{command: "approve_tool"} = ctx, state, _staged_rev) do
    Approval.stage_approve_tool(ctx, state)
  end

  defp dispatch(%Context{command: "workspace_wait"} = ctx, state, _staged_rev) do
    Abort.stage_workspace_wait(ctx, state)
  end

  defp dispatch(%Context{command: "withdraw"} = ctx, state, staged_rev) do
    Submit.stage_withdraw(ctx, state, staged_rev)
  end

  defp dispatch(%Context{command: "rename"} = ctx, state, _staged_rev) do
    Branch.stage_rename(ctx, state)
  end

  defp dispatch(%Context{command: "user_shell", from: from} = ctx, state, _staged_rev) do
    if State.cwd_available?(state) do
      UserShell.stage(ctx, state)
    else
      {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
    end
  end

  defp dispatch(%Context{command: "compact", from: from} = ctx, state, _staged_rev) do
    if State.cwd_available?(state) do
      Compact.stage_compact(ctx, state)
    else
      {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
    end
  end

  defp dispatch(%Context{command: "workspace"} = ctx, state, _staged_rev) do
    Workspace.stage_workspace(ctx, state)
  end
end
