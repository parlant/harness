defmodule H.Session.Server.DrainBatch do
  @moduledoc false

  require Logger

  alias H.{Document, Storage}
  alias H.Session.{ContextSummary, Signals, Subagents}

  alias H.Session.Server.{
    Commands,
    Effects,
    Generation,
    Idle,
    Recovery,
    State,
    Stream,
    Submissions,
    Tools
  }

  @max_drain 31

  @spec process_with_drain(term(), map()) ::
          {:noreply, map()} | {:stop, term(), map()}
  def process_with_drain(first_item, state) do
    items = [first_item | drain_mailbox(@max_drain, [])]

    case run_items(items, state) do
      {:noreply, next_state} -> {:noreply, Idle.update_idle_timer(next_state)}
      result -> result
    end
  end

  defp drain_mailbox(0, acc), do: Enum.reverse(acc)

  defp drain_mailbox(remaining, acc) do
    receive do
      {:"$gen_call", from, {:command, cmd}} ->
        drain_mailbox(remaining - 1, [{:command, from, cmd} | acc])

      {:"$gen_call", from, {:deliver_signal, params}} ->
        drain_mailbox(remaining - 1, [{:deliver_signal, from, params} | acc])

      {:worker_done, inc, tid, attempt_id, result} ->
        drain_mailbox(remaining - 1, [{:worker_done_fenced, inc, tid, attempt_id, result} | acc])

      {:flush_live, cid, token} ->
        drain_mailbox(remaining - 1, [{:flush_live, cid, token} | acc])

      {:flush_live, cid} ->
        drain_mailbox(remaining - 1, [{:flush_live, cid, :untagged} | acc])

      {:wake_task, tid, token} ->
        drain_mailbox(remaining - 1, [{:wake_task, tid, token} | acc])

      {:wake_task, tid} ->
        drain_mailbox(remaining - 1, [{:wake_task, tid, :untagged} | acc])

      {:wait_signal, topic} when is_binary(topic) ->
        drain_mailbox(remaining - 1, [{:wait_signal, topic} | acc])

      {:submission_settled, outcome} ->
        drain_mailbox(remaining - 1, [{:submission_settled, outcome} | acc])

      {:subagent_failed, tid, reason} ->
        drain_mailbox(remaining - 1, [{:subagent_failed, tid, reason} | acc])
    after
      0 ->
        Enum.reverse(acc)
    end
  end

  defp run_items([], state), do: {:noreply, state}

  defp run_items(items, state) do
    init_acc = %{batch_idx: 0, staged_rev: [], immediates_rev: []}

    {staged_items, immediates, working_state, deferred_items} =
      stage_items(items, state, init_acc)

    {staged_items, working_state} = attach_context_summaries(staged_items, working_state)
    batches = Enum.map(staged_items, & &1.writes)

    if batches == [] do
      reply_immediates(immediates)
      post_effects = Enum.flat_map(immediates, & &1.effects)
      final_state = Effects.apply_effects_list(post_effects, working_state)
      State.maybe_report_catalog_runtime(state, final_state)
      {:noreply, final_state}
    else
      case Storage.commit(working_state.store, batches) do
        {:error, io_err} ->
          Logger.error("Session #{state.session_id} storage commit failed: #{inspect(io_err)}")
          {:stop, {:shutdown, {:storage_failed, io_err}}, %{state | storage_failed: true}}

        {:ok, %{stored: stored, seqs: seqs, refused: refused}, committed_store} ->
          {accepted_staged, rest_staged} = Enum.split(staged_items, stored)

          {accepted_immediates, deferred_immediates} =
            Enum.split_with(immediates, &(&1.batch_idx <= stored))

          base_state =
            case {refused, rest_staged} do
              {nil, _} ->
                working_state

              {_, [refused_item | _]} when is_map(refused_item.state_before) ->
                refused_item.state_before

              _ ->
                working_state
            end

          state_after_accepted =
            Stream.apply_committed_batches(accepted_staged, seqs, %{
              base_state
              | store: committed_store,
                idle_resume_seq: if(stored > 0, do: nil, else: base_state.idle_resume_seq)
            })

          if accepted_staged != [] and is_nil(refused) do
            State.maybe_report_catalog_runtime(state, state_after_accepted)
          end

          Stream.reply_committed_batches(accepted_staged, seqs)
          reply_immediates(accepted_immediates)

          accepted_effects = interleave_effects(accepted_staged, accepted_immediates)
          state_after_effects = Effects.apply_effects_list(accepted_effects, state_after_accepted)

          if accepted_staged == [] or not is_nil(refused) do
            State.maybe_report_catalog_runtime(state, state_after_effects)
          else
            State.maybe_report_catalog_runtime(state_after_accepted, state_after_effects)
          end

          case refused do
            nil ->
              run_items(deferred_items, state_after_effects)

            {_idx, reason} ->
              [refused_item | remaining_staged] = rest_staged

              if refused_item.reply_from do
                GenServer.reply(
                  refused_item.reply_from,
                  {:error, Submissions.map_storage_refusal(reason)}
                )
              end

              remaining_items =
                interleave_remaining_items(remaining_staged, deferred_immediates, stored + 1) ++
                  deferred_items

              run_items(remaining_items, state_after_effects)
          end
      end
    end
  end

  defp attach_context_summaries(staged_items, state) do
    {updated_items, summary_patches} =
      Enum.map_reduce(staged_items, %{}, fn staged, patches ->
        staged =
          if is_map(staged.state_before) do
            %{staged | state_before: apply_summary_patches(staged.state_before, patches)}
          else
            staged
          end

        Enum.reduce(staged.conv_events, {staged, patches}, fn {cid, ev},
                                                              {cur_staged, cur_patches} ->
          case ev.entries do
            [] ->
              {cur_staged, cur_patches}

            appended ->
              prev_summary =
                Map.get_lazy(cur_patches, cid, fn ->
                  get_in(state.docs, [cid, "summary"]) || %{}
                end)

              next_summary = ContextSummary.build(appended, prev_summary)

              if next_summary == prev_summary do
                {cur_staged, cur_patches}
              else
                doc_write =
                  {:put_doc, {:conversation, cid, "summary"},
                   Document.wrap("summary", next_summary)}

                next_ev = %{
                  ev
                  | doc_ops: Map.put(ev.doc_ops, "summary", [["replace", next_summary]])
                }

                next_staged = %{
                  cur_staged
                  | writes: cur_staged.writes ++ [doc_write],
                    conv_events: Map.put(cur_staged.conv_events, cid, next_ev)
                }

                {next_staged, Map.put(cur_patches, cid, next_summary)}
              end
          end
        end)
      end)

    {updated_items, apply_summary_patches(state, summary_patches)}
  end

  defp apply_summary_patches(state, patches) when map_size(patches) == 0, do: state

  defp apply_summary_patches(state, patches) do
    Enum.reduce(patches, state, fn {cid, summary}, acc ->
      State.put_doc(acc, cid, "summary", summary)
    end)
  end

  defp reply_immediates(immediates) do
    Enum.each(immediates, fn
      %{reply_from: from, reply_val: val} when not is_nil(from) -> GenServer.reply(from, val)
      _ -> :ok
    end)
  end

  defp interleave_effects(accepted_staged, accepted_immediates) do
    immediates_by_idx = Enum.group_by(accepted_immediates, & &1.batch_idx)
    stored = length(accepted_staged)

    batch_and_prior =
      accepted_staged
      |> Enum.with_index()
      |> Enum.flat_map(fn {staged, idx} ->
        prior_imm =
          immediates_by_idx
          |> Map.get(idx, [])
          |> Enum.flat_map(& &1.effects)

        prior_imm ++ staged.effects
      end)

    trailing_imm =
      immediates_by_idx
      |> Map.get(stored, [])
      |> Enum.flat_map(& &1.effects)

    batch_and_prior ++ trailing_imm
  end

  defp interleave_remaining_items(remaining_staged, deferred_immediates, start_idx) do
    immediates_by_idx = Enum.group_by(deferred_immediates, & &1.batch_idx)
    end_idx = start_idx + length(remaining_staged)

    staged_and_prior =
      remaining_staged
      |> Enum.with_index(start_idx)
      |> Enum.flat_map(fn {staged, idx} ->
        prior_imm =
          immediates_by_idx
          |> Map.get(idx, [])
          |> Enum.map(& &1.raw_item)

        prior_imm ++ [staged.raw_item]
      end)

    trailing_imm =
      immediates_by_idx
      |> Map.get(end_idx, [])
      |> Enum.map(& &1.raw_item)

    staged_and_prior ++ trailing_imm
  end

  defp stage_items([], state, %{staged_rev: staged_rev, immediates_rev: immediates_rev}) do
    {Enum.reverse(staged_rev), Enum.reverse(immediates_rev), state, []}
  end

  defp stage_items(
         [{:command, _from, %{request_id: req_id, args: args}} = item | rest] = all,
         state,
         %{staged_rev: staged_rev, immediates_rev: immediates_rev} = acc
       ) do
    if staged_request_id?(staged_rev, req_id) or
         (staged_rev != [] and Map.get(args, :expected_seq) != nil) do
      {Enum.reverse(staged_rev), Enum.reverse(immediates_rev), state, all}
    else
      stage_next_item(item, rest, state, acc)
    end
  end

  defp stage_items([item | rest], state, acc) do
    stage_next_item(item, rest, state, acc)
  end

  defp stage_next_item(
         item,
         rest,
         state,
         %{batch_idx: batch_idx, staged_rev: staged_rev, immediates_rev: immediates_rev} = acc
       ) do
    case stage_single_item(item, state, staged_rev) do
      {:skip, next_state} ->
        stage_items(rest, next_state, acc)

      {:immediate, reply_from, reply_val, effects, next_state} ->
        imm = %{
          batch_idx: batch_idx,
          raw_item: item,
          reply_from: reply_from,
          reply_val: reply_val,
          effects: effects
        }

        stage_items(rest, next_state, %{acc | immediates_rev: [imm | immediates_rev]})

      {:batch, staged, next_state} ->
        staged = %{staged | raw_item: item, state_before: state}

        stage_items(rest, next_state, %{
          acc
          | batch_idx: batch_idx + 1,
            staged_rev: [staged | staged_rev]
        })
    end
  end

  defp staged_request_id?(staged_rev, req_id) do
    Enum.any?(staged_rev, fn staged ->
      Enum.any?(staged.submissions, &(&1.request_id == req_id))
    end)
  end

  defp stage_single_item({:worker_done_fenced, inc, tid, attempt_id, result}, state, staged_rev) do
    if Effects.valid_worker_message?(state, inc, tid, attempt_id) do
      stage_single_item({:worker_done, tid, attempt_id, result}, state, staged_rev)
    else
      {:skip, state}
    end
  end

  defp stage_single_item({:command, from, cmd}, state, staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Commands.stage(from, cmd, state, staged_rev)
    end
  end

  defp stage_single_item({:deliver_signal, from, params}, state, _staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Signals.stage_deliver(from, params, state)
    end
  end

  defp stage_single_item(
         {:stop_workspace_holder, cwd, {_, _, {:code_mode, _}} = holder, lease_id},
         state,
         _staged_rev
       ) do
    H.Session.Server.WorkspaceWait.stage_code_stop(cwd, holder, lease_id, state)
  end

  defp stage_single_item({:stop_workspace_holder, cwd, holder, lease_id}, state, _staged_rev) do
    Commands.stage_stop_workspace_holder(cwd, holder, lease_id, state)
  end

  defp stage_single_item({:abort_all, from, reason}, state, _staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Commands.stage_abort_all(from, reason, state)
    end
  end

  defp stage_single_item({:seed_entries, from, cid, entries}, state, _staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Commands.stage_seed_entries(from, cid, entries, state)
    end
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:generation_result, _} = result},
         state,
         _staged_rev
       ) do
    Generation.stage_done(tid, attempt_id, result, state)
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:compaction_result, _} = result},
         state,
         _staged_rev
       ) do
    Generation.stage_done(tid, attempt_id, result, state)
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:tool_result, _, _} = result},
         state,
         _staged_rev
       ) do
    Tools.stage_done(tid, attempt_id, result, state)
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:user_shell_result, _, _} = result},
         state,
         _staged_rev
       ) do
    Commands.stage_user_shell_done(tid, attempt_id, result, state)
  end

  defp stage_single_item({:worker_crashed, tid, attempt_id, reason}, state, _staged_rev) do
    Recovery.stage_worker_crashed(tid, attempt_id, reason, state)
  end

  defp stage_single_item({:flush_live, cid, token}, state, _staged_rev) do
    Stream.stage_flush_live(cid, state, token)
  end

  defp stage_single_item({:wake_task, tid, token}, state, _staged_rev) do
    case Effects.consume_wake_timer(tid, token, state) do
      {:stale, state} ->
        {:skip, state}

      {:ok, state} ->
        if State.draining?(state) do
          {:skip, state}
        else
          case Map.get(state.tasks, tid) do
            %{kind: "tool_call", status: "waiting", wake: %{"on" => "signal"}} = task ->
              Signals.stage_timeout(task, state)

            _ ->
              Generation.stage_wake(tid, state)
          end
        end
    end
  end

  defp stage_single_item({:wait_signal, topic}, state, _staged_rev) do
    if State.draining?(state) do
      {:skip, state}
    else
      Generation.stage_wait_signal(topic, state)
    end
  end

  defp stage_single_item({:submission_settled, outcome}, state, _staged_rev) do
    Subagents.stage_settled(outcome, state)
  end

  defp stage_single_item({:subagent_failed, tid, reason}, state, _staged_rev) do
    Subagents.stage_failed(tid, reason, state)
  end

  defp daemon_closed?(%{maintenance_table: nil}), do: false

  defp daemon_closed?(%{maintenance_table: table}) do
    :ets.lookup_element(table, :open, 2, false) != true
  rescue
    ArgumentError -> true
  end
end
