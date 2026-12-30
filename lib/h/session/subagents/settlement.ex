defmodule H.Session.Subagents.Settlement do
  @moduledoc false

  alias H.{Storage, Task}
  alias H.Session.Server.{State, Tools}
  alias H.Session.Subagents.Watches

  @max_answer_bytes 32_768

  @spec stage_settled(map(), map()) :: {:skip, map()} | {:batch, map(), map()}
  def stage_settled(outcome, state) when is_map(outcome) do
    child_sid = Map.get(outcome, :session_id)
    child_req_id = Map.get(outcome, :request_id)

    state.tasks
    |> Map.values()
    |> Enum.filter(fn t ->
      t.kind == "tool_call" and t.status == "waiting" and
        t.checkpoint["name"] == "subagent" and
        t.memos["child_session_id"] == child_sid and
        t.memos["child_request_id"] == child_req_id
    end)
    |> Enum.sort_by(& &1.id)
    |> case do
      [] ->
        {:skip, state}

      [tool_task | remaining] ->
        now = System.system_time(:millisecond)
        cid = tool_task.checkpoint["conversation_id"]
        call_id = tool_task.checkpoint["call_id"]
        memos = tool_task.memos || %{}

        state = Watches.remove_watch(state, child_sid, child_req_id, tool_task.id)

        unwatch_effects =
          if remaining == [] do
            [{:unwatch_subagent, child_sid, child_req_id}]
          else
            send(self(), {:submission_settled, outcome})
            []
          end

        {is_error, diagnostic, text, details} = build_settled_payload(outcome, memos)

        {:ok, entry_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store}

        duration_ms =
          if is_integer(tool_task.started_at),
            do: max(0, now - tool_task.started_at),
            else: 0

        entry_data = %{
          "tool_call_id" => call_id,
          "name" => "subagent",
          "content" => [%{"type" => "text", "text" => text}],
          "details" => details,
          "is_error" => is_error,
          "diagnostic" => diagnostic,
          "duration_ms" => duration_ms
        }

        entry = State.build_entry(entry_id, cid, "tool_result", entry_data, now)
        state = State.record_entry(state, cid, entry_id)

        done_task =
          Task.complete(
            tool_task,
            %{"entry_id" => entry_id, "is_error" => is_error, "diagnostic" => diagnostic},
            now
          )

        live = State.put_tool_status(state.docs[cid]["live"], call_id, "done")
        state = state |> State.put_task(done_task) |> State.put_doc(cid, "live", live)

        Tools.stage_after_tool_settled(
          %{cid: cid, task: done_task, entry: entry, live: live, effects: unwatch_effects},
          state,
          now
        )
    end
  end

  @spec stage_failed(pos_integer(), term(), map()) :: {:skip, map()} | {:batch, map(), map()}
  def stage_failed(tool_task_id, reason, state) do
    case Map.get(state.tasks, tool_task_id) do
      %{kind: "tool_call", status: status} = tool_task
      when status in ["waiting", "running", "pending"] ->
        now = System.system_time(:millisecond)
        cid = tool_task.checkpoint["conversation_id"]
        call_id = tool_task.checkpoint["call_id"]
        memos = tool_task.memos || %{}
        child_sid = memos["child_session_id"]
        child_req_id = memos["child_request_id"]

        state =
          if is_binary(child_sid) and is_binary(child_req_id),
            do: Watches.remove_watch(state, child_sid, child_req_id, tool_task.id),
            else: state

        unwatch_effects =
          if is_binary(child_sid) and is_binary(child_req_id),
            do: [{:unwatch_subagent, child_sid, child_req_id}],
            else: []

        diagnostic = format_diagnostic(reason)
        message = format_error_message(child_sid, reason)

        {:ok, entry_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store}

        entry_data = %{
          "tool_call_id" => call_id,
          "name" => "subagent",
          "content" => [%{"type" => "text", "text" => message}],
          "details" =>
            %{
              "child_session_id" => child_sid,
              "request_id" => child_req_id,
              "mode" => memos["mode"],
              "model" => memos["model"],
              "thinking" => memos["thinking"],
              "diagnostic" => diagnostic
            }
            |> Enum.reject(fn {_k, v} -> is_nil(v) end)
            |> Map.new(),
          "is_error" => true,
          "diagnostic" => diagnostic
        }

        entry = State.build_entry(entry_id, cid, "tool_result", entry_data, now)
        state = State.record_entry(state, cid, entry_id)

        done_task =
          Task.complete(
            tool_task,
            %{"entry_id" => entry_id, "is_error" => true, "diagnostic" => diagnostic},
            now
          )

        live = State.put_tool_status(state.docs[cid]["live"], call_id, "done")
        state = state |> State.put_task(done_task) |> State.put_doc(cid, "live", live)

        Tools.stage_after_tool_settled(
          %{cid: cid, task: done_task, entry: entry, live: live, effects: unwatch_effects},
          state,
          now
        )

      _ ->
        {:skip, state}
    end
  end

  @spec format_diagnostic(term()) :: String.t()
  def format_diagnostic(:not_found), do: "child_not_found"
  def format_diagnostic({:quarantined, _}), do: "child_quarantined"
  def format_diagnostic({:bad_request, _}), do: "invalid_arguments"
  def format_diagnostic({:conflict, msg}) when is_binary(msg), do: msg
  def format_diagnostic(:daemon_draining), do: "daemon_draining"
  def format_diagnostic(atom) when is_atom(atom), do: Atom.to_string(atom)
  def format_diagnostic(_), do: "subagent_error"

  @spec format_error_message(String.t() | nil, term()) :: String.t()
  def format_error_message(child_sid, :not_found),
    do: "Subagent session #{child_sid || "unknown"} was not found."

  def format_error_message(child_sid, {:quarantined, reason}),
    do: "Subagent session #{child_sid || "unknown"} is quarantined (#{reason})."

  def format_error_message(_child_sid, {:bad_request, msg}),
    do: "Subagent request rejected: #{msg}"

  def format_error_message(_child_sid, {:conflict, msg}), do: "Subagent conflict: #{msg}"

  def format_error_message(child_sid, reason),
    do: "Subagent #{child_sid || "unknown"} failed: #{inspect(reason)}"

  defp build_settled_payload(outcome, memos) do
    base_details = %{
      "child_session_id" => outcome.session_id,
      "child_conversation_id" => to_string(outcome.conversation_id),
      "request_id" => outcome.request_id,
      "submission_id" => to_string(outcome.submission_id),
      "answer_entry_id" =>
        if(outcome.answer_entry_id, do: to_string(outcome.answer_entry_id), else: nil),
      "status" => outcome.status,
      "mode" => memos["mode"],
      "cwd" => memos["cwd"],
      "model" => memos["model"],
      "thinking" => memos["thinking"],
      "read_only" => memos["read_only"] == true,
      "at_entry_id" => if(memos["at_entry_id"], do: to_string(memos["at_entry_id"]), else: nil)
    }

    if outcome.status == "done" do
      text = bound_answer_text(outcome.answer_text || "", outcome.session_id)
      {false, nil, text, base_details}
    else
      reason_str = outcome.reason || outcome.status
      text = "Subagent #{outcome.session_id} finished without answer (#{reason_str})."
      {true, reason_str, text, Map.put(base_details, "reason", outcome.reason)}
    end
  end

  defp bound_answer_text(text, child_sid) when is_binary(text) do
    if byte_size(text) <= @max_answer_bytes do
      text
    else
      truncate_utf8_bytes(text, @max_answer_bytes) <>
        "\n\n[Subagent output truncated — inspect full transcript in session #{child_sid}]"
    end
  end

  defp truncate_utf8_bytes(bin, max_bytes) do
    prefix = binary_part(bin, 0, min(byte_size(bin), max_bytes))
    drop_incomplete_utf8_tail(prefix)
  end

  defp drop_incomplete_utf8_tail(<<>>), do: <<>>

  defp drop_incomplete_utf8_tail(bin) do
    if String.valid?(bin) do
      bin
    else
      drop_incomplete_utf8_tail(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end
end
