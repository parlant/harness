defmodule H.Session.Server.Commands.Submit do
  @moduledoc false

  alias H.{Document, Storage, Submission}
  alias H.Session.Server.Commands.Context
  alias H.Session.Server.{ConversationEvents, StagedBatch, State, Submissions}
  alias H.Session.UserShell

  @spec stage_submit(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_submit(%Context{from: from, args: args} = ctx, state) do
    case args.type do
      "write" ->
        stage_write(ctx, state)

      "continue" ->
        if State.cwd_available?(state) do
          stage_continue(ctx, state)
        else
          {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
        end

      "input" ->
        if State.cwd_available?(state) do
          stage_input(ctx, state)
        else
          {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
        end
    end
  end

  @spec stage_write(Context.t(), map()) :: {:batch, StagedBatch.t(), map()}
  def stage_write(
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
    {:ok, entry_id, store} = Storage.mint_id(state.store)
    {:ok, sub_id, store} = Storage.mint_id(store)
    state = %{state | store: store}

    entry_kind = Map.get(args, :kind) || "user"

    entry_data =
      Map.get(args, :data) || %{"content" => State.normalize_content(Map.get(args, :content, ""))}

    entry = State.build_entry(entry_id, cid, entry_kind, entry_data, now)
    state = State.record_entry(state, cid, entry_id)

    sub =
      Submission.new(%{
        id: sub_id,
        request_id: req_id,
        fingerprint: fp,
        kind: "write",
        status: "done",
        conversation_id: cid,
        entry_id: entry_id,
        created_at: now
      })

    writes = [
      {:check, {:unique_request_id, req_id, fp}},
      {:append_entry, entry},
      {:put_submission, sub}
    ]

    staged = %StagedBatch{
      raw_item: Context.raw_item(ctx),
      writes: writes,
      conv_events: %{cid => %ConversationEvents{entries: [entry]}},
      submissions: [sub],
      reply_from: from,
      receipt: Submission.to_receipt(sub, state.seq)
    }

    {:batch, staged, state}
  end

  @spec stage_input(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_input(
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
    when_busy = Map.get(args, :when_busy, "follow_up")
    when_idle = Map.get(args, :when_idle, "start")
    content = State.normalize_content(args.content)

    if conversation_busy_or_queued_compaction?(state, cid) or
         Enum.any?(state.docs[cid]["inbox"], &(&1["when_busy"] == "isolated")) do
      if when_busy == "reject" do
        {:immediate, from, {:error, {:conflict, "conversation_busy"}}, [], state}
      else
        {:ok, sub_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store}

        sub =
          Submission.new(%{
            id: sub_id,
            request_id: req_id,
            fingerprint: fp,
            kind: "input",
            status: "queued",
            conversation_id: cid,
            when_busy: when_busy,
            when_idle: when_idle,
            created_at: now
          })

        inbox_item = %{
          "submission_id" => to_string(sub_id),
          "request_id" => req_id,
          "when_busy" => when_busy,
          "content" => content
        }

        prev_inbox = state.docs[cid]["inbox"]
        next_inbox = prev_inbox ++ [inbox_item]
        doc_op = ["set", [length(prev_inbox)], inbox_item]
        state = State.put_doc(state, cid, "inbox", next_inbox)

        writes = [
          {:check, {:unique_request_id, req_id, fp}},
          {:put_submission, sub},
          {:put_doc, {:conversation, cid, "inbox"}, Document.wrap("inbox", next_inbox)}
        ]

        staged = %StagedBatch{
          raw_item: Context.raw_item(ctx),
          writes: writes,
          conv_events: %{cid => %ConversationEvents{doc_ops: %{"inbox" => [doc_op]}}},
          submissions: [sub],
          reply_from: from,
          receipt: Submission.to_receipt(sub, state.seq)
        }

        {:batch, staged, state}
      end
    else
      if when_idle == "reject" do
        {:immediate, from, {:error, {:conflict, "conversation_idle"}}, [], state}
      else
        {:ok, entry_id, store} = Storage.mint_id(state.store)
        {:ok, sub_id, store} = Storage.mint_id(store)
        state = %{state | store: store}

        entry = State.build_entry(entry_id, cid, "user", %{"content" => content}, now)
        state = State.record_entry(state, cid, entry_id)

        sub =
          Submission.new(%{
            id: sub_id,
            request_id: req_id,
            fingerprint: fp,
            kind: "input",
            status: "placed",
            conversation_id: cid,
            entry_id: entry_id,
            when_busy: when_busy,
            when_idle: when_idle,
            created_at: now
          })

        {drained_entries, drained_sub_writes, drained_sub_ids, inbox_ops, state} =
          Submissions.drain_inbox(cid, state, now, nil)

        {gen_task, next_live, state} =
          Submissions.start_pending_generation(cid, drained_sub_ids ++ [sub_id], state, now)

        all_entries = drained_entries ++ [entry]
        {title_writes, state} = Submissions.maybe_derive_initial_title(content, state)

        writes =
          [{:check, {:unique_request_id, req_id, fp}}] ++
            title_writes ++
            Enum.map(all_entries, &{:append_entry, &1}) ++
            drained_sub_writes ++
            [
              {:put_submission, sub},
              {:put_task, gen_task},
              {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
            ] ++
            if(inbox_ops == [],
              do: [],
              else: [{:put_doc, {:conversation, cid, "inbox"}, Document.wrap("inbox", [])}]
            )

        doc_ops =
          %{"live" => [["replace", next_live]]}
          |> maybe_put_non_empty_ops("inbox", inbox_ops)

        staged = %StagedBatch{
          raw_item: Context.raw_item(ctx),
          writes: writes,
          conv_events: %{cid => %ConversationEvents{entries: all_entries, doc_ops: doc_ops}},
          submissions: [sub],
          effects: [{:spawn_generation, cid, gen_task.id}],
          reply_from: from,
          receipt: Submission.to_receipt(sub, state.seq)
        }

        {:batch, staged, state}
      end
    end
  end

  @spec stage_continue(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_continue(
        %Context{from: from, cid: cid, request_id: req_id, fingerprint: fp, now: now},
        state
      ) do
    cond do
      conversation_busy_or_queued_compaction?(state, cid) ->
        {:immediate, from, {:error, {:conflict, "conversation_busy"}}, [], state}

      Enum.any?(state.docs[cid]["inbox"], &(&1["when_busy"] == "isolated")) ->
        continue_isolated_inbox(
          %{from: from, cid: cid, request_id: req_id, fingerprint: fp, now: now},
          state
        )

      true ->
        {:ok, sub_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store}

        {drained_entries, drained_sub_writes, drained_sub_ids, inbox_ops, state} =
          Submissions.drain_inbox(cid, state, now, nil)

        {:ok, has_target, state} =
          Submissions.has_answerable_context?(cid, drained_entries, state)

        raw_item =
          {:command, from,
           %{
             command: "submit",
             conversation_id: cid,
             request_id: req_id,
             args: %{type: "continue"}
           }}

        if has_target do
          sub =
            Submission.new(%{
              id: sub_id,
              request_id: req_id,
              fingerprint: fp,
              kind: "continue",
              status: "placed",
              conversation_id: cid,
              created_at: now
            })

          {gen_task, next_live, state} =
            Submissions.start_pending_generation(cid, drained_sub_ids ++ [sub_id], state, now)

          writes =
            [{:check, {:unique_request_id, req_id, fp}}] ++
              Enum.map(drained_entries, &{:append_entry, &1}) ++
              drained_sub_writes ++
              [
                {:put_submission, sub},
                {:put_task, gen_task},
                {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
              ] ++
              if(inbox_ops == [],
                do: [],
                else: [{:put_doc, {:conversation, cid, "inbox"}, Document.wrap("inbox", [])}]
              )

          doc_ops =
            %{"live" => [["replace", next_live]]}
            |> maybe_put_non_empty_ops("inbox", inbox_ops)

          staged = %StagedBatch{
            raw_item: raw_item,
            writes: writes,
            conv_events: %{cid => %ConversationEvents{entries: drained_entries, doc_ops: doc_ops}},
            submissions: [sub],
            effects: [{:spawn_generation, cid, gen_task.id}],
            reply_from: from,
            receipt: Submission.to_receipt(sub, state.seq)
          }

          {:batch, staged, state}
        else
          sub =
            Submission.new(%{
              id: sub_id,
              request_id: req_id,
              fingerprint: fp,
              kind: "continue",
              status: "unanswered",
              conversation_id: cid,
              reason: "nothing_to_answer",
              created_at: now
            })

          next_live = %{"run_failure" => %{"reason" => "nothing_to_answer"}}
          state = State.put_doc(state, cid, "live", next_live)

          writes = [
            {:check, {:unique_request_id, req_id, fp}},
            {:put_submission, sub},
            {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
          ]

          staged = %StagedBatch{
            raw_item: raw_item,
            writes: writes,
            conv_events: %{
              cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
            },
            submissions: [sub],
            reply_from: from,
            receipt: Submission.to_receipt(sub, state.seq)
          }

          {:batch, staged, state}
        end
    end
  end

  @spec stage_withdraw(Context.t(), map(), [StagedBatch.t()]) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_withdraw(
        %Context{
          from: from,
          cid: cid,
          request_id: req_id,
          fingerprint: fp,
          args: args,
          now: now
        } = ctx,
        state,
        staged_rev
      ) do
    inbox = state.docs[cid]["inbox"] || []
    requested_ids = MapSet.new(args.submission_ids, &to_string/1)

    {withdrawn_items, remaining_inbox} =
      Enum.split_with(inbox, fn item ->
        MapSet.member?(requested_ids, Map.get(item, "submission_id"))
      end)

    found_ids = MapSet.new(withdrawn_items, &Map.get(&1, "submission_id"))

    if MapSet.size(found_ids) != MapSet.size(requested_ids) do
      {:immediate, from, {:error, {:conflict, "submission_not_queued"}}, [], state}
    else
      {:ok, sub_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      pending_subs =
        staged_rev
        |> Enum.flat_map(& &1.submissions)
        |> Map.new(&{&1.request_id, &1})

      {orig_sub_writes_rev, state} =
        Enum.reduce(withdrawn_items, {[], state}, fn item, {acc_w, acc_st} ->
          orig_req_id = Map.get(item, "request_id")

          case Submissions.lookup_with_pending(acc_st, orig_req_id, pending_subs) do
            {:ok, orig_sub, next_st} ->
              withdrawn_orig = Submission.mark_withdrawn(orig_sub, now)
              next_st = Submissions.cache(next_st, [withdrawn_orig], withdrawn_orig.seq)
              {[{:put_submission, withdrawn_orig} | acc_w], next_st}

            {:not_found, next_st} ->
              {acc_w, next_st}
          end
        end)

      orig_sub_writes = Enum.reverse(orig_sub_writes_rev)

      sub =
        Submission.new(%{
          id: sub_id,
          request_id: req_id,
          fingerprint: fp,
          kind: "withdraw",
          status: "done",
          conversation_id: cid,
          withdrawn: withdrawn_items,
          created_at: now
        })

      state = State.put_doc(state, cid, "inbox", remaining_inbox)

      writes =
        [{:check, {:unique_request_id, req_id, fp}}] ++
          orig_sub_writes ++
          [
            {:put_submission, sub},
            {:put_doc, {:conversation, cid, "inbox"}, Document.wrap("inbox", remaining_inbox)}
          ]

      staged = %StagedBatch{
        raw_item: Context.raw_item(ctx),
        writes: writes,
        conv_events: %{
          cid => %ConversationEvents{doc_ops: %{"inbox" => [["replace", remaining_inbox]]}}
        },
        submissions: [sub],
        reply_from: from,
        receipt: Submission.to_receipt(sub, state.seq)
      }

      {:batch, staged, state}
    end
  end

  @spec stage_user_shell_done(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_user_shell_done(tid, attempt_id, result, state) do
    case UserShell.stage_done(tid, attempt_id, result, state) do
      {:skip, next_state} ->
        {:skip, next_state}

      {:batch, staged, next_state} ->
        maybe_drain_inbox_after_user_shell(tid, staged, next_state)
    end
  end

  @spec stage_user_shell_crashed(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_user_shell_crashed(tid, attempt_id, reason, state) do
    case UserShell.stage_crashed(tid, attempt_id, reason, state) do
      {:skip, next_state} -> {:skip, next_state}
      {:batch, staged, next_state} -> maybe_drain_inbox_after_user_shell(tid, staged, next_state)
    end
  end

  # Continue is an explicit progress command, not another input to the owned
  # request. Promote only the oldest segment selected by the normal inbox rule.
  defp continue_isolated_inbox(ctx, state) do
    %{from: from, cid: cid, request_id: rid, fingerprint: fp, now: now} = ctx
    {:ok, id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}
    {entries, sub_writes, ids, inbox_ops, state} = Submissions.drain_inbox(cid, state, now, nil)
    {task, live, state} = Submissions.start_pending_generation(cid, ids, state, now)

    sub =
      Submission.new(%{
        id: id,
        request_id: rid,
        fingerprint: fp,
        kind: "continue",
        status: "done",
        conversation_id: cid,
        created_at: now
      })

    staged = %StagedBatch{
      raw_item:
        {:command, from,
         %{command: "submit", conversation_id: cid, request_id: rid, args: %{type: "continue"}}},
      writes:
        [
          {:check, {:unique_request_id, rid, fp}},
          {:put_submission, sub},
          {:put_task, task},
          {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)},
          {:put_doc, {:conversation, cid, "inbox"},
           Document.wrap("inbox", state.docs[cid]["inbox"])}
        ] ++
          Enum.map(entries, &{:append_entry, &1}) ++ sub_writes,
      conv_events: %{
        cid => %ConversationEvents{
          entries: entries,
          doc_ops: %{"live" => [["replace", live]], "inbox" => inbox_ops}
        }
      },
      submissions: [sub],
      effects: [{:spawn_generation, cid, task.id}],
      reply_from: from,
      receipt: Submission.to_receipt(sub, state.seq)
    }

    {:batch, staged, state}
  end

  defp conversation_busy_or_queued_compaction?(state, cid) do
    State.conversation_busy?(state, cid) or
      Enum.any?(state.tasks, fn {_id, t} ->
        t.kind == "compaction" and t.status == "waiting" and
          t.owner == {:conversation, cid} and t.checkpoint["phase"] == "queued"
      end)
  end

  defp maybe_drain_inbox_after_user_shell(tid, staged, state) do
    task = Map.get(state.tasks, tid)
    cid = task && task.checkpoint["conversation_id"]
    inbox = (cid && get_in(state.docs, [cid, "inbox"])) || []

    if is_nil(task) or
         (inbox == [] and
            not Enum.any?(state.tasks, fn {_id, t} ->
              t.kind == "compaction" and t.status == "waiting" and
                t.owner == {:conversation, cid} and t.checkpoint["phase"] == "queued"
            end)) do
      {:batch, staged, state}
    else
      now = System.system_time(:millisecond)
      promotion = Submissions.promote_queued_compaction(cid, state, now)

      state =
        case promotion do
          {:ok, _, _, _, next_state} -> next_state
          {:error, _, next_state} -> next_state
          :none -> state
        end

      {drained_entries, drained_sub_writes, next_sub_ids, inbox_ops, state} =
        Submissions.drain_inbox(
          cid,
          state,
          now,
          if(match?({:ok, _, _, _, _}, promotion), do: "steer", else: :all)
        )

      {next_writes, next_live, effects, state} =
        case promotion do
          {:ok, writes, live, effects, state} ->
            {writes, live, effects, state}

          _ ->
            if drained_entries == [] do
              live = state.docs[cid]["live"] || %{}
              {[], live, [], state}
            else
              {gen, live, state} =
                Submissions.start_pending_generation(cid, next_sub_ids, state, now)

              {[{:put_task, gen}], live, [{:spawn_generation, cid, gen.id}], state}
            end
        end

      base_writes =
        Enum.reject(staged.writes, fn
          {:put_doc, {:conversation, ^cid, "live"}, _} -> true
          _ -> false
        end)

      next_writes =
        base_writes ++
          Enum.map(drained_entries, &{:append_entry, &1}) ++
          drained_sub_writes ++
          case promotion do
            {:error, writes, _} -> writes
            _ -> []
          end ++
          next_writes ++
          [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}] ++
          if(inbox_ops == [],
            do: [],
            else: [
              {:put_doc, {:conversation, cid, "inbox"},
               Document.wrap("inbox", state.docs[cid]["inbox"])}
            ]
          )

      prev_ev = Map.get(staged.conv_events, cid, %ConversationEvents{})

      next_doc_ops =
        prev_ev.doc_ops
        |> Map.put("live", [["replace", next_live]])
        |> maybe_put_non_empty_ops("inbox", inbox_ops)

      next_staged = %{
        staged
        | writes: next_writes,
          conv_events:
            Map.put(staged.conv_events, cid, %ConversationEvents{
              entries: prev_ev.entries ++ drained_entries,
              doc_ops: next_doc_ops
            }),
          effects: staged.effects ++ effects
      }

      {:batch, next_staged, state}
    end
  end

  defp maybe_put_non_empty_ops(map, _key, []), do: map
  defp maybe_put_non_empty_ops(map, key, ops), do: Map.put(map, key, ops)
end
