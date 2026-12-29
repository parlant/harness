defmodule H.Session.Server.Commands.Abort do
  @moduledoc false

  alias H.{Document, Storage, Submission, Task}
  alias H.Session.Server.Commands.Context

  alias H.Session.Server.{
    ConversationEvents,
    Generation,
    StagedBatch,
    State,
    Submissions,
    Tools
  }

  alias H.Session.UserShell

  @spec stage_abort(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_abort(
        %Context{
          from: from,
          command: command,
          cid: cid,
          request_id: req_id,
          fingerprint: fp,
          args: args,
          now: now
        } = ctx,
        state
      ) do
    reason = Map.get(args, :reason) || "aborted"
    task_id = Map.get(args, :task_id)

    if is_integer(task_id) and command == "abort" do
      stage_task_abort(ctx, task_id, reason, state)
    else
      {:ok, sub_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      {all_abort_writes, ev, all_kill_effects, _aborted?, state} =
        abort_conversation_tasks(cid, reason, state, now)

      sub =
        Submission.new(%{
          id: sub_id,
          request_id: req_id,
          fingerprint: fp,
          kind: command,
          status: "done",
          conversation_id: cid,
          reason: reason,
          created_at: now
        })

      writes =
        [{:check, {:unique_request_id, req_id, fp}}, {:put_submission, sub}] ++ all_abort_writes

      staged = %StagedBatch{
        raw_item: Context.raw_item(ctx),
        writes: writes,
        conv_events: %{cid => ev},
        submissions: [sub],
        effects: all_kill_effects,
        reply_from: from,
        receipt: Submission.to_receipt(sub, state.seq)
      }

      {:batch, staged, state}
    end
  end

  @spec stage_workspace_wait(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_workspace_wait(
        %Context{
          from: from,
          cid: cid,
          request_id: req_id,
          fingerprint: fp,
          args: args,
          now: now
        } = ctx,
        state
      ) do
    wait = get_in(state.docs, [cid, "live", "workspace_wait"])

    if not is_nil(wait) and wait["task_id"] == to_string(args.task_id) and
         (args.action == "cancel" or wait["lease_id"] == args.lease_id) do
      case args.action do
        "cancel" ->
          cancel_ctx = %{
            ctx
            | command: "workspace_wait",
              args: Map.put(args, :reason, "wait_cancelled")
          }

          stage_abort(cancel_ctx, state)

        "stop_holder" ->
          {:ok, id, store} = Storage.mint_id(state.store)
          state = %{state | store: store}

          sub =
            Submission.new(%{
              id: id,
              request_id: req_id,
              fingerprint: fp,
              kind: "workspace_wait",
              status: "done",
              conversation_id: cid,
              created_at: now
            })

          staged = %StagedBatch{
            raw_item: Context.raw_item(ctx),
            writes: [{:check, {:unique_request_id, req_id, fp}}, {:put_submission, sub}],
            submissions: [sub],
            effects: [{:stop_workspace_holder, cid, args.task_id, args.lease_id}],
            reply_from: from,
            receipt: Submission.to_receipt(sub, state.seq)
          }

          {:batch, staged, state}
      end
    else
      {:immediate, from, {:error, {:conflict, "stale_workspace_wait"}}, [], state}
    end
  end

  @spec stage_abort_all(term(), String.t() | nil, map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_abort_all(from, reason, state) do
    now = System.system_time(:millisecond)
    reason = if is_binary(reason) and reason != "", do: reason, else: "stopped"

    cids = state.conversations |> Map.keys() |> Enum.sort()

    {writes, conv_events, effects, aborted_count, state} =
      Enum.reduce(cids, {[], %{}, [], 0, state}, fn cid,
                                                    {acc_w, acc_ev, acc_eff, acc_cnt, acc_st} ->
        {w, ev, eff, aborted?, next_st} = abort_conversation_tasks(cid, reason, acc_st, now)

        if aborted? do
          {acc_w ++ w, Map.put(acc_ev, cid, ev), acc_eff ++ eff, acc_cnt + 1, next_st}
        else
          {acc_w, acc_ev, acc_eff, acc_cnt, next_st}
        end
      end)

    if writes == [] do
      {:immediate, from, {:ok, %{aborted_conversations: 0, seq: state.seq}}, [], state}
    else
      staged = %StagedBatch{
        raw_item: {:abort_all, from, reason},
        writes: writes,
        conv_events: conv_events,
        effects: effects,
        reply_from: from,
        receipt: %{aborted_conversations: aborted_count}
      }

      {:batch, staged, state}
    end
  end

  @spec stage_stop_workspace_holder(term(), {String.t(), pos_integer()}, term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_stop_workspace_holder(cwd, {sid, cid} = holder, lease_id, state) do
    if sid == state.session_id and state.held_leases[cid] == cwd and
         H.WorkspaceLease.safe_current?(state.workspace_lease, cwd, holder, lease_id) do
      {writes, ev, effects, _aborted?, state} =
        abort_conversation_tasks(
          cid,
          "workspace_handoff",
          state,
          System.system_time(:millisecond)
        )

      staged = %StagedBatch{
        raw_item: {:stop_workspace_holder, cwd, holder, lease_id},
        writes: writes,
        conv_events: %{cid => ev},
        effects: effects
      }

      {:batch, staged, state}
    else
      {:skip, state}
    end
  end

  @spec abort_conversation_tasks(pos_integer(), String.t(), map(), integer()) ::
          {[H.Storage.write()], ConversationEvents.t(), [term()], boolean(), map()}
  def abort_conversation_tasks(cid, reason, state, now) do
    active_for = fn kind ->
      state.tasks
      |> Map.values()
      |> Enum.filter(fn t ->
        t.kind == kind and t.owner == {:conversation, cid} and t.status != "terminal"
      end)
    end

    active_gens = active_for.("generation")
    active_shells = active_for.("user_shell")
    active_compactions = active_for.("compaction")

    if active_gens == [] and active_shells == [] and active_compactions == [] do
      {[], %ConversationEvents{}, [], false, state}
    else
      {abort_writes, state, kill_effects} =
        collect_task_aborts(active_gens, state, fn gen_task, acc_s ->
          Generation.abort_generation_run(gen_task, cid, reason, acc_s, now)
        end)

      {shell_writes, state, shell_kills} =
        collect_task_aborts(active_shells, state, fn shell_task, acc_s ->
          UserShell.stage_abort(shell_task, cid, reason, acc_s, now)
        end)

      {comp_writes, state, comp_kills} =
        collect_task_aborts(active_compactions, state, fn comp_task, acc_s ->
          Generation.abort_compaction_run(comp_task, cid, reason, acc_s, now)
        end)

      all_abort_writes = abort_writes ++ shell_writes ++ comp_writes
      all_kill_effects = kill_effects ++ shell_kills ++ comp_kills
      next_live = Map.delete(state.docs[cid]["live"], "workspace_wait")
      state = State.put_doc(state, cid, "live", next_live)

      all_abort_writes =
        all_abort_writes ++
          [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

      appended =
        Enum.flat_map(all_abort_writes, fn
          {:append_entry, e} -> [e]
          _ -> []
        end)

      ev = %ConversationEvents{
        entries: appended,
        doc_ops: %{"live" => [["replace", next_live]]}
      }

      {all_abort_writes, ev, all_kill_effects, true, state}
    end
  end

  @spec task_belongs_to_conv?(map(), pos_integer(), map()) :: boolean()
  def task_belongs_to_conv?(task, cid, state) do
    case task.checkpoint["conversation_id"] do
      ^cid ->
        true

      nil ->
        case task.owner do
          {:conversation, ^cid} ->
            true

          {:task, parent_id} ->
            get_in(state.tasks, [parent_id, Access.key(:owner)]) == {:conversation, cid}

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp stage_task_abort(
         %Context{
           from: from,
           cid: cid,
           request_id: req_id,
           fingerprint: fp,
           now: now
         } = ctx,
         task_id,
         reason,
         state
       ) do
    case Map.get(state.tasks, task_id) do
      nil ->
        {:immediate, from, {:error, :not_found}, [], state}

      task ->
        if task_belongs_to_conv?(task, cid, state) do
          if task.status == "terminal" do
            {:immediate, from, {:error, {:conflict, "task_not_active"}}, [], state}
          else
            {:ok, sub_id, store} = Storage.mint_id(state.store)
            state = %{state | store: store}

            {abort_writes, ev, kill_effects, state} =
              case task.kind do
                "tool_call" ->
                  Tools.stage_abort_single_tool(task, cid, reason, state, now)

                "generation" ->
                  {w, st, eff} = Generation.abort_generation_run(task, cid, reason, state, now)

                  {w, st, eff} =
                    case Submissions.promote_queued_compaction(cid, st, now) do
                      {:ok, promotion_writes, _live, promotion_effects, st} ->
                        {w ++ promotion_writes, st, eff ++ promotion_effects}

                      {:error, promotion_writes, st} ->
                        {w ++ promotion_writes, st, eff}

                      :none ->
                        {w, st, eff}
                    end

                  {w, build_conv_event(w, st.docs[cid]["live"]), eff, st}

                "compaction" ->
                  {w, st, eff} = Generation.abort_compaction_run(task, cid, reason, state, now)
                  {w, build_conv_event(w, st.docs[cid]["live"]), eff, st}

                "user_shell" ->
                  {w, st, eff} = UserShell.stage_abort(task, cid, reason, state, now)

                  {w, st, eff} =
                    case Submissions.promote_queued_compaction(cid, st, now) do
                      {:ok, promotion_writes, _live, promotion_effects, st} ->
                        {w ++ promotion_writes, st, eff ++ promotion_effects}

                      {:error, promotion_writes, st} ->
                        {w ++ promotion_writes, st, eff}

                      :none ->
                        {w, st, eff}
                    end

                  {w, build_conv_event(w, st.docs[cid]["live"]), eff, st}

                _ ->
                  aborted = Task.abort(task, reason, now)
                  st = State.put_task(state, aborted)
                  {[{:put_task, aborted}], %ConversationEvents{}, [], st}
              end

            sub =
              Submission.new(%{
                id: sub_id,
                request_id: req_id,
                fingerprint: fp,
                kind: "abort",
                status: "done",
                conversation_id: cid,
                reason: reason,
                created_at: now
              })

            writes =
              [{:check, {:unique_request_id, req_id, fp}}, {:put_submission, sub}] ++
                abort_writes

            staged = %StagedBatch{
              raw_item: Context.raw_item(ctx),
              writes: writes,
              conv_events: %{cid => ev},
              submissions: [sub],
              effects: kill_effects,
              reply_from: from,
              receipt: Submission.to_receipt(sub, state.seq)
            }

            {:batch, staged, state}
          end
        else
          {:immediate, from, {:error, :not_found}, [], state}
        end
    end
  end

  defp collect_task_aborts(tasks, state, fun) do
    {writes_rev, next_state, effects_rev} =
      Enum.reduce(tasks, {[], state, []}, fn task, {acc_w, acc_s, acc_eff} ->
        {w, st, eff} = fun.(task, acc_s)
        {Enum.reverse(w, acc_w), st, Enum.reverse(eff, acc_eff)}
      end)

    {Enum.reverse(writes_rev), next_state, Enum.reverse(effects_rev)}
  end

  defp build_conv_event(writes, live) do
    appended =
      Enum.flat_map(writes, fn
        {:append_entry, e} -> [e]
        _ -> []
      end)

    %ConversationEvents{entries: appended, doc_ops: %{"live" => [["replace", live]]}}
  end
end
