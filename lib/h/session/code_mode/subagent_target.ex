defmodule H.Session.CodeMode.SubagentTarget do
  @moduledoc false

  alias H.{Document, Storage, Submission}

  alias H.Session.Server.{
    Commands,
    ConversationEvents,
    Effects,
    Generation,
    StagedBatch,
    State,
    Stream,
    Submissions
  }

  # These operations run in the target single writer. A missing request becomes
  # a normal terminal submission tombstone: a delayed submit cannot pass dedup.
  def handle({:submit, identity, prompt, owned?}, state) do
    args = %{
      type: "input",
      content: prompt,
      when_busy: if(owned?, do: "isolated", else: "follow_up"),
      when_idle: "start"
    }

    cmd = %{
      command: "submit",
      conversation_id: identity["conversation_id"],
      request_id: identity["request_id"],
      args: args
    }

    cond do
      State.draining?(state) ->
        {{:error, :daemon_draining}, state}

      owned? and not State.conversation_busy?(state, identity["conversation_id"]) and
          state.docs[identity["conversation_id"]]["inbox"] != [] ->
        {{:error, :conversation_busy}, state}

      true ->
        stage_submit(cmd, owned?, state)
    end
  end

  def handle({:cancel, identity}, state) do
    cid = identity["conversation_id"]
    rid = identity["request_id"]
    now = System.system_time(:millisecond)

    case Submissions.lookup(state, rid) do
      {:not_found, state} ->
        {:ok, id, store} = Storage.mint_id(state.store)

        sub =
          Submission.new(%{
            id: id,
            request_id: rid,
            fingerprint: "cancelled-before-admission",
            kind: "input",
            status: "withdrawn",
            conversation_id: cid,
            reason: "code_scope_closed",
            created_at: now
          })

        commit(
          %StagedBatch{
            raw_item: nil,
            writes: [{:put_submission, sub}],
            receipt: %{status: "cancelled"}
          },
          %{state | store: store}
        )

      {:ok, %{conversation_id: ^cid, status: status}, state}
      when status in ["done", "withdrawn", "unanswered"] ->
        {{:ok, %{status: "settled"}}, state}

      {:ok, %{conversation_id: ^cid, status: "queued"} = sub, state} ->
        inbox = Enum.reject(state.docs[cid]["inbox"], &(&1["request_id"] == rid))
        sub = Submission.mark_withdrawn(sub, now)
        state = State.put_doc(state, cid, "inbox", inbox)

        commit(
          %StagedBatch{
            raw_item: nil,
            writes: [
              {:put_submission, sub},
              {:put_doc, {:conversation, cid, "inbox"}, Document.wrap("inbox", inbox)}
            ],
            conv_events: %{
              cid => %ConversationEvents{doc_ops: %{"inbox" => [["replace", inbox]]}}
            },
            receipt: %{status: "cancelled"}
          },
          state
        )

      {:ok, %{conversation_id: ^cid} = sub, state} ->
        cancel_active(sub, state, now)

      {:ok, _, state} ->
        {{:error, :target_mismatch}, state}
    end
  end

  defp stage_submit(cmd, owned?, state) do
    case Commands.stage(nil, cmd, state, []) do
      {:batch, staged, next} ->
        {staged, next} = if owned?, do: isolate(staged, next), else: {staged, next}
        commit(staged, next)

      {:immediate, _, reply, _, next} ->
        {reply, next}
    end
  end

  defp cancel_active(sub, state, now) do
    task =
      Enum.find_value(state.tasks, fn {_id, task} ->
        if task.kind in ["generation", "compaction"] and task.status != "terminal" and
             task.owner == {:conversation, sub.conversation_id} and
             task.checkpoint["submission_ids"] == [sub.id],
           do: task
      end)

    if task do
      cid = sub.conversation_id

      {writes, state, effects} =
        if task.kind == "compaction" do
          Generation.abort_compaction_run(task, cid, "code_scope_closed", state, now)
        else
          Generation.abort_generation_run(task, cid, "code_scope_closed", state, now)
        end

      {writes, state, effects} =
        case Submissions.promote_queued_compaction(cid, state, now) do
          {:ok, promotion_writes, _live, promotion_effects, next} ->
            {writes ++ promotion_writes, next, effects ++ promotion_effects}

          {:error, promotion_writes, next} ->
            {writes ++ promotion_writes, next, effects}

          :none ->
            {writes, state, effects}
        end

      entries = for {:append_entry, entry} <- writes, do: entry

      events = %ConversationEvents{
        entries: entries,
        doc_ops: %{"live" => [["replace", state.docs[cid]["live"]]]}
      }

      commit(
        %StagedBatch{
          raw_item: nil,
          writes: writes,
          effects: effects,
          conv_events: %{cid => events},
          receipt: %{status: "cancelled"}
        },
        state
      )
    else
      # Never substitute a conversation-wide abort if ownership is ambiguous.
      {{:error, :request_not_isolated}, state}
    end
  end

  defp isolate(staged, state) do
    {writes, state} =
      Enum.map_reduce(staged.writes, state, fn
        {:put_task, %{kind: "generation"} = task}, state ->
          task = %{task | checkpoint: Map.put(task.checkpoint, "isolated_submission", true)}
          {{:put_task, task}, State.put_task(state, task)}

        write, state ->
          {write, state}
      end)

    {%{staged | writes: writes}, state}
  end

  defp commit(staged, state) do
    case Storage.commit(state.store, [staged.writes]) do
      {:ok, %{seqs: [seq]}, store} ->
        next = Stream.apply_committed_batches([staged], [seq], %{state | store: store})
        next = Effects.apply_effects_list(staged.effects, next)
        State.report_catalog_active(next)
        {{:ok, staged.receipt || %{status: "cancelled"}}, next}

      {:error, reason} ->
        send(self(), {:stop_storage_failed, reason})
        {{:error, :storage_failed}, %{state | storage_failed: true}}
    end
  end
end
