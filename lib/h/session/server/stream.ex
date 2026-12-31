defmodule H.Session.Server.Stream do
  @moduledoc """
  Ephemeral streaming output buffers, periodic live document flushing,
  `ProcBin` SSE commit/ephemeral frame broadcasting, 64-entry replay ring,
  and initial conversation snapshot encoding.
  """

  alias H.{Document, Storage}
  alias H.Session.ContextSummary

  alias H.Session.Server.{
    ConversationEvents,
    Ephemeral,
    StagedBatch,
    State,
    Submissions
  }

  @max_replay_ring 64

  def handle_gen_chunk(state, cid, _tid, event) do
    eph = get_or_init_ephemeral(state, cid)

    {next_eph, new_ops} =
      case event do
        %{type: :thinking_delta, text: delta} when is_binary(delta) and delta != "" ->
          {
            %{eph | thinking: eph.thinking <> delta, dirty: true},
            [["append_text", ["generation", "message", "thinking"], delta]]
          }

        %{type: :text_delta, text: delta} when is_binary(delta) and delta != "" ->
          {
            %{eph | text: eph.text <> delta, dirty: true},
            [["append_text", ["generation", "message", "text"], delta]]
          }

        %{type: :tool_call_delta, id: id, name: name, args_delta: args_delta} ->
          prev_tc =
            Map.get(eph.tool_calls, id, %{"id" => id, "name" => name || "", "arguments" => ""})

          updated_tc = %{
            prev_tc
            | "name" => name || prev_tc["name"],
              "arguments" => (prev_tc["arguments"] || "") <> (args_delta || "")
          }

          tool_order = if id in eph.tool_order, do: eph.tool_order, else: eph.tool_order ++ [id]
          tool_calls_map = Map.put(eph.tool_calls, id, updated_tc)
          tc_list = Enum.map(tool_order, &Map.fetch!(tool_calls_map, &1))

          {
            %{eph | tool_calls: tool_calls_map, tool_order: tool_order, dirty: true},
            [["set", ["generation", "message", "tool_calls"], tc_list]]
          }

        _ ->
          {eph, []}
      end

    if new_ops == [] do
      state
    else
      next_eph =
        %{next_eph | pending_ops: Enum.reverse(new_ops, next_eph.pending_ops)}
        |> arm_ephemeral_timers(cid, state.ephemeral_interval_ms, state.persist_within_ms)

      %{state | ephemeral: Map.put(state.ephemeral, cid, next_eph)}
    end
  end

  def handle_tool_output(state, cid, _tid, call_id, chunk)
      when is_binary(chunk) and chunk != "" do
    eph = get_or_init_ephemeral(state, cid)

    prev_out =
      Map.get(eph.tool_outputs, call_id) ||
        get_in(state.docs[cid]["live"], ["tools", call_id, "output"]) || ""

    next_out = prev_out <> chunk

    next_eph =
      %{
        eph
        | tool_outputs: Map.put(eph.tool_outputs, call_id, next_out),
          dirty: true,
          pending_ops: [["append_text", ["tools", call_id, "output"], chunk] | eph.pending_ops]
      }
      |> arm_ephemeral_timers(cid, state.ephemeral_interval_ms, state.persist_within_ms)

    %{state | ephemeral: Map.put(state.ephemeral, cid, next_eph)}
  end

  def handle_tool_output(state, _cid, _tid, _call_id, _chunk), do: state

  def handle_user_shell_output(state, cid, _tid, chunk) when is_binary(chunk) and chunk != "" do
    eph = get_or_init_ephemeral(state, cid)

    prev_out =
      Map.get(eph, :user_shell_output) ||
        get_in(state.docs, [cid, "live", "user_shell", "output"]) || ""

    next_out = prev_out <> chunk

    next_eph =
      %{
        eph
        | user_shell_output: next_out,
          dirty: true,
          pending_ops: [["append_text", ["user_shell", "output"], chunk] | eph.pending_ops]
      }
      |> arm_ephemeral_timers(cid, state.ephemeral_interval_ms, state.persist_within_ms)

    %{state | ephemeral: Map.put(state.ephemeral, cid, next_eph)}
  end

  def handle_user_shell_output(state, _cid, _tid, _chunk), do: state

  def get_or_init_ephemeral(state, cid) do
    case Map.get(state.ephemeral, cid) do
      nil ->
        live_msg = get_in(state.docs[cid]["live"], ["generation", "message"]) || %{}

        %Ephemeral{
          thinking: Map.get(live_msg, "thinking", ""),
          text: Map.get(live_msg, "text", "")
        }

      %Ephemeral{} = eph ->
        eph
    end
  end

  def arm_ephemeral_timers(eph, cid, emit_ms, flush_ms) do
    eph =
      if is_nil(eph.emit_timer) do
        token = make_ref()
        ref = Process.send_after(self(), {:emit_ephemeral, cid, token}, emit_ms)
        %{eph | emit_timer: {ref, token}}
      else
        eph
      end

    if is_nil(eph.flush_timer) do
      token = make_ref()
      ref = Process.send_after(self(), {:flush_live, cid, token}, flush_ms)
      %{eph | flush_timer: {ref, token}}
    else
      eph
    end
  end

  def flush_ephemeral_broadcast(state, cid, token \\ :untagged) do
    case Map.get(state.ephemeral, cid) do
      %Ephemeral{} = eph ->
        if ephemeral_timer_matches?(eph.emit_timer, token) do
          cancel_ephemeral_timer_if_untagged(eph.emit_timer, token)
          do_flush_ephemeral_broadcast(state, cid, eph)
        else
          state
        end

      nil ->
        state
    end
  end

  # Runtime-only view. Updates do not commit or advance the conversation cursor.
  def broadcast_subagent_waits(state, cid, subscriber \\ nil) do
    waits = subagent_waits(state, cid)

    if map_size(waits) > 0 do
      bin =
        JSON.encode!(%{
          "version" => 1,
          "session_id" => state.session_id,
          "conversation_id" => to_string(cid),
          "base_seq" => Map.get(state.conv_last_seq, cid, 0),
          "doc_ops" => %{"live" => [["set", ["subagent_waits"], waits]]}
        })

      message = {:ephemeral_frame, bin}

      if subscriber,
        do: send(subscriber, message),
        else: dispatch_pubsub(state.pubsub, state.session_id, cid, message)
    end
  end

  def clear_ephemeral_for_conv(state, cid) do
    case Map.pop(state.ephemeral, cid) do
      {nil, _} ->
        state

      {eph, rest} ->
        cancel_ephemeral_timer(eph.emit_timer)
        cancel_ephemeral_timer(eph.flush_timer)
        %{state | ephemeral: rest}
    end
  end

  def merge_user_shell_ephemeral(live, nil), do: live

  def merge_user_shell_ephemeral(
        %{"user_shell" => shell_live} = live,
        %Ephemeral{user_shell_output: output}
      )
      when is_map(shell_live) and is_binary(output) do
    put_in(live, ["user_shell", "output"], output)
  end

  def merge_user_shell_ephemeral(live, _eph), do: live

  def merge_ephemeral_into_live(live, nil), do: live

  def merge_ephemeral_into_live(live, eph) do
    live =
      if Map.has_key?(live, "generation") do
        tc_list = Enum.map(eph.tool_order, &Map.fetch!(eph.tool_calls, &1))

        gen_msg = %{
          "thinking" => eph.thinking,
          "text" => eph.text,
          "tool_calls" => tc_list
        }

        put_in(live, ["generation", "message"], gen_msg)
      else
        live
      end

    live
    |> merge_tool_outputs(eph.tool_outputs)
    |> merge_user_shell_ephemeral(eph)
  end

  def stage_flush_live(cid, state, token \\ :untagged) do
    case Map.get(state.ephemeral, cid) do
      %Ephemeral{} = eph ->
        if ephemeral_timer_matches?(eph.flush_timer, token) do
          cancel_ephemeral_timer_if_untagged(eph.flush_timer, token)

          if eph.dirty do
            next_live = merge_ephemeral_into_live(state.docs[cid]["live"], eph)
            state = State.put_doc(state, cid, "live", next_live)

            next_eph = %{eph | dirty: false, flush_timer: nil}
            state = %{state | ephemeral: Map.put(state.ephemeral, cid, next_eph)}

            staged = %StagedBatch{
              raw_item: {:flush_live, cid, token},
              writes: [
                {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
              ],
              conv_events: %{
                cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
              }
            }

            {:batch, staged, state}
          else
            next_eph = %{eph | flush_timer: nil}
            {:skip, %{state | ephemeral: Map.put(state.ephemeral, cid, next_eph)}}
          end
        else
          {:skip, state}
        end

      _ ->
        {:skip, state}
    end
  end

  # Commit broadcasting & replay ring

  def apply_committed_batches([], [], state), do: state

  def apply_committed_batches([staged | rest_s], [batch_seq | rest_q], state) do
    state = %{state | seq: batch_seq}

    committed_subs =
      extract_written_submissions(staged.writes, staged.submissions)

    state = Submissions.cache(state, committed_subs, batch_seq)

    state =
      Enum.reduce(staged.conv_events, state, fn {cid, ev}, acc_state ->
        wire_entries = Enum.map(ev.entries, &State.wire_entry(&1, batch_seq))
        broadcast_commit_frame(acc_state, cid, batch_seq, wire_entries, ev.doc_ops)
      end)

    state = broadcast_settled_submissions(state, staged.writes, batch_seq)
    notify_observers(state, staged, batch_seq)

    apply_committed_batches(rest_s, rest_q, state)
  end

  def broadcast_settled_submissions(state, writes, batch_seq) when is_list(writes) do
    settled_subs =
      Enum.flat_map(writes, fn
        {:put_submission, %{status: status} = sub}
        when status in ["done", "unanswered", "withdrawn"] ->
          [sub]

        _ ->
          []
      end)

    if settled_subs == [] do
      state
    else
      appended_by_id =
        Enum.reduce(writes, %{}, fn
          {:append_entry, entry}, acc -> Map.put(acc, entry.id, entry)
          _, acc -> acc
        end)

      Enum.reduce(settled_subs, state, fn sub, acc_state ->
        {outcome, next_state} =
          build_submission_outcome(acc_state, sub, batch_seq, appended_by_id)

        dispatch_submission_settled(Map.get(next_state, :pubsub), outcome)
        next_state
      end)
    end
  end

  def build_submission_outcome(state, sub, fallback_seq \\ nil, entry_cache \\ %{}) do
    {answer_text, next_state} =
      if sub.status == "done" and is_integer(sub.answer_entry_id) do
        load_assistant_answer_text(state, sub.answer_entry_id, entry_cache)
      else
        {nil, state}
      end

    outcome = %{
      session_id: next_state.session_id,
      conversation_id: sub.conversation_id,
      submission_id: sub.id,
      request_id: sub.request_id,
      kind: sub.kind,
      status: sub.status,
      entry_id: sub.entry_id,
      answer_entry_id: sub.answer_entry_id,
      answer_text: answer_text,
      reason: sub.reason,
      seq: fallback_seq || sub.seq || next_state.seq
    }

    {outcome, next_state}
  end

  def reply_committed_batches([], []), do: :ok

  def reply_committed_batches([staged | rest_s], [batch_seq | rest_q]) do
    if staged.reply_from do
      GenServer.reply(staged.reply_from, {:ok, Map.put(staged.receipt, :seq, batch_seq)})
    end

    reply_committed_batches(rest_s, rest_q)
  end

  def broadcast_commit_frame(state, cid, batch_seq, wire_entries, doc_ops) do
    prev_conv_seq = Map.get(state.conv_last_seq, cid, 0)

    # Refresh the overlay with every commit while a wait is active, including
    # commits that only touch the inbox. No derived child state enters storage.
    waits = subagent_waits(state, cid)

    doc_ops =
      if map_size(waits) > 0 do
        op = ["set", ["subagent_waits"], waits]
        Map.update(doc_ops, "live", [op], &(&1 ++ [op]))
      else
        doc_ops
      end

    frame = %{
      "version" => 1,
      "session_id" => state.session_id,
      "conversation_id" => to_string(cid),
      "prev_seq" => prev_conv_seq,
      "seq" => batch_seq,
      "appended_entries" => wire_entries,
      "doc_ops" => doc_ops
    }

    commit_bin = IO.iodata_to_binary(JSON.encode_to_iodata!(frame))

    dispatch_pubsub(
      Map.get(state, :pubsub),
      state.session_id,
      cid,
      {:commit_frame, batch_seq, commit_bin}
    )

    ring = Map.get(state.replay_rings, cid, []) ++ [{batch_seq, commit_bin}]

    {ring, ring_base_seq} =
      if length(ring) > @max_replay_ring do
        [{evicted_seq, _} | trimmed] = ring
        {trimmed, Map.put(state.ring_base_seq, cid, evicted_seq)}
      else
        {ring, Map.put_new(state.ring_base_seq, cid, prev_conv_seq)}
      end

    %{
      state
      | replay_rings: Map.put(state.replay_rings, cid, ring),
        ring_base_seq: ring_base_seq,
        conv_last_seq: Map.put(state.conv_last_seq, cid, batch_seq)
    }
  end

  def snapshot_or_replay(state, cid, last_event_id) do
    conv_seq = Map.get(state.conv_last_seq, cid, 0)
    ring = Map.get(state.replay_rings, cid, [])
    ring_base = Map.get(state.ring_base_seq, cid, conv_seq)

    cond do
      not is_nil(last_event_id) and last_event_id == conv_seq ->
        {:ok, {:replay, []}, state}

      not is_nil(last_event_id) and ring != [] and last_event_id >= ring_base and
          last_event_id < conv_seq ->
        frames = Enum.filter(ring, fn {seq, _bin} -> seq > last_event_id end)
        {:ok, {:replay, frames}, state}

      true ->
        case build_snapshot_payload(state, cid, conv_seq) do
          {:ok, json_bin, next_state} ->
            {:ok, {:snapshot, conv_seq, json_bin}, next_state}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def build_snapshot_payload(state, cid, conv_seq) do
    case Storage.scan_entries(state.store, %{conversation_id: cid, order: :desc, limit: 50}) do
      {:ok, %{items: newest_first, next_cursor: next_cursor}, next_store} ->
        entries_oldest_first =
          newest_first
          |> Enum.reverse()
          |> Enum.map(&State.wire_entry(&1, &1.seq))

        conv_docs = state.docs[cid]

        {summary, next_store} =
          resolve_summary_doc(
            conv_docs["summary"],
            next_store,
            cid,
            newest_first,
            next_cursor
          )

        waits = subagent_waits(state, cid)

        live =
          if map_size(waits) == 0,
            do: conv_docs["live"],
            else: Map.put(conv_docs["live"], "subagent_waits", waits)

        payload = %{
          "version" => 1,
          "session_id" => state.session_id,
          "conversation_id" => to_string(cid),
          "seq" => conv_seq,
          "before_entry_id" => if(next_cursor, do: to_string(next_cursor), else: nil),
          "entries" => entries_oldest_first,
          "docs" => %{
            "live" => live,
            "inbox" => conv_docs["inbox"],
            "agent" => conv_docs["agent"],
            "usage" => conv_docs["usage"],
            "summary" => summary,
            "workspace" => state.workspace
          }
        }

        {:ok, IO.iodata_to_binary(JSON.encode_to_iodata!(payload)), %{state | store: next_store}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Private helpers

  defp do_flush_ephemeral_broadcast(state, cid, %{pending_ops: []} = eph) do
    %{state | ephemeral: Map.put(state.ephemeral, cid, %{eph | emit_timer: nil})}
  end

  defp do_flush_ephemeral_broadcast(state, cid, %{pending_ops: ops_rev} = eph) do
    base_seq = Map.get(state.conv_last_seq, cid, state.seq)

    frame = %{
      "version" => 1,
      "session_id" => state.session_id,
      "conversation_id" => to_string(cid),
      "base_seq" => base_seq,
      "doc_ops" => %{"live" => Enum.reverse(ops_rev)}
    }

    bin = IO.iodata_to_binary(JSON.encode_to_iodata!(frame))
    dispatch_pubsub(Map.get(state, :pubsub), state.session_id, cid, {:ephemeral_frame, bin})

    %{
      state
      | ephemeral: Map.put(state.ephemeral, cid, %{eph | pending_ops: [], emit_timer: nil})
    }
  end

  defp subagent_waits(state, cid) do
    for {{sid, _}, watch} <- Map.get(state, :subagent_watches, %{}),
        tid <- watch.tasks,
        %{status: "waiting", checkpoint: %{"conversation_id" => ^cid, "call_id" => call_id}} <-
          [state.tasks[tid]],
        into: %{} do
      child = watch.runtime

      {call_id,
       %{
         "session_id" => sid,
         "conversation_id" => to_string(watch.conversation_id),
         "attention" => child && child.attention,
         "detail" => child && child.blocker,
         "next_wake_at" => child && child.next_wake_at
       }}
    end
  end

  defp ephemeral_timer_matches?(_timer, :untagged), do: true
  defp ephemeral_timer_matches?({_ref, token}, token), do: true
  defp ephemeral_timer_matches?(_timer, _token), do: false

  defp cancel_ephemeral_timer_if_untagged(timer, :untagged), do: cancel_ephemeral_timer(timer)
  defp cancel_ephemeral_timer_if_untagged(_timer, _token), do: :ok

  defp cancel_ephemeral_timer({ref, _token}) when is_reference(ref),
    do: Process.cancel_timer(ref)

  defp cancel_ephemeral_timer(ref) when is_reference(ref),
    do: Process.cancel_timer(ref)

  defp cancel_ephemeral_timer(_), do: :ok

  defp merge_tool_outputs(live, tool_outputs) do
    Enum.reduce(tool_outputs, live, fn {call_id, output}, acc ->
      if get_in(acc, ["tools", call_id]) do
        put_in(acc, ["tools", call_id, "output"], output)
      else
        acc
      end
    end)
  end

  defp resolve_summary_doc(stored, store, _cid, _newest_first, _next_cursor)
       when is_map(stored) and map_size(stored) > 0 do
    {stored, store}
  end

  defp resolve_summary_doc(_stored, store, cid, newest_first, next_cursor) do
    {scanned_newest_first, next_store} =
      scan_for_summary_fallback(store, cid, newest_first, next_cursor, 4)

    {ContextSummary.from_entries(Enum.reverse(scanned_newest_first)), next_store}
  end

  defp scan_for_summary_fallback(store, _cid, newest_first, nil, _remaining),
    do: {newest_first, store}

  defp scan_for_summary_fallback(store, _cid, newest_first, _cursor, 0),
    do: {newest_first, store}

  defp scan_for_summary_fallback(store, cid, newest_first, cursor, remaining) do
    if Enum.any?(newest_first, &ContextSummary.visible_message?/1) do
      {newest_first, store}
    else
      case Storage.scan_entries(store, %{
             conversation_id: cid,
             order: :desc,
             cursor: cursor,
             limit: 50
           }) do
        {:ok, %{items: [], next_cursor: _}, next_store} ->
          {newest_first, next_store}

        {:ok, %{items: more, next_cursor: next_cursor}, next_store} ->
          scan_for_summary_fallback(
            next_store,
            cid,
            newest_first ++ more,
            next_cursor,
            remaining - 1
          )

        _ ->
          {newest_first, store}
      end
    end
  end

  defp extract_written_submissions(writes, fallback_subs) do
    written =
      Enum.flat_map(writes, fn
        {:put_submission, sub} -> [sub]
        _ -> []
      end)

    if written == [], do: fallback_subs, else: written
  end

  defp load_assistant_answer_text(state, entry_id, entry_cache) do
    case Map.fetch(entry_cache, entry_id) do
      {:ok, entry} ->
        {extract_assistant_text(entry), state}

      :error ->
        case Storage.get_entry(state.store, entry_id) do
          {:ok, nil, next_store} ->
            {nil, %{state | store: next_store}}

          {:ok, entry, next_store} ->
            {extract_assistant_text(entry), %{state | store: next_store}}
        end
    end
  end

  defp extract_assistant_text(%{kind: "assistant", data: data}) when is_map(data) do
    blocks = Map.get(data, "content", [])

    if is_list(blocks) do
      blocks
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => text} when is_binary(text) -> [text]
        _ -> []
      end)
      |> Enum.join("")
    else
      nil
    end
  end

  defp extract_assistant_text(_), do: nil

  defp dispatch_submission_settled(nil, _outcome), do: :ok

  defp dispatch_submission_settled(pubsub, outcome) do
    if Process.whereis(pubsub) != nil do
      msg = {:submission_settled, outcome}

      topics = [
        {:submission, outcome.session_id, outcome.request_id},
        {:submission_id, outcome.session_id, outcome.submission_id},
        {:session_signals, outcome.session_id}
      ]

      Enum.each(topics, fn topic ->
        Registry.dispatch(pubsub, topic, fn entries ->
          for {pid, _val} <- entries, do: send(pid, msg)
        end)
      end)
    end

    :ok
  end

  defp dispatch_pubsub(nil, _sid, _cid, _msg), do: :ok

  defp dispatch_pubsub(pubsub, sid, cid, msg) do
    if Process.whereis(pubsub) != nil do
      Registry.dispatch(pubsub, {:conversation, sid, cid}, fn entries ->
        for {pid, _val} <- entries, do: send(pid, msg)
      end)
    end

    :ok
  end

  defp notify_observers(state, staged, batch_seq) do
    observers_server = Map.get(state, :observers_server)

    if observers_server do
      case Map.get(staged, :raw_item) do
        {:command, _from, %{command: command, conversation_id: cid}} ->
          H.Extensions.Observers.notify(observers_server, :command_committed, %{
            session_id: state.session_id,
            conversation_id: to_string(cid),
            seq: batch_seq,
            command: command,
            receipt: Map.get(staged, :receipt) || %{}
          })

        _ ->
          :ok
      end

      Enum.each(staged.writes, fn
        {:put_task, %{status: "terminal"} = task} ->
          cid = get_in(task.checkpoint, ["conversation_id"])

          H.Extensions.Observers.notify(observers_server, :work_settled, %{
            session_id: state.session_id,
            conversation_id: if(cid, do: to_string(cid), else: ""),
            seq: batch_seq,
            task_id: to_string(task.id),
            task_kind: task.kind,
            outcome: task.outcome || %{}
          })

        _ ->
          :ok
      end)
    end

    :ok
  end
end
