defmodule H.Session.Server.Tools.Approval do
  @moduledoc false

  alias H.{Document, Schema, Storage, Task}
  alias H.Session.Server.{State, Stream}

  @spec requires_approval?(module(), String.t(), map(), map() | nil) :: boolean()
  def requires_approval?(tool_mod, name, task, agent_doc) do
    if get_in(task.memos, ["approval_decision"]) == "allow" do
      false
    else
      case Map.get(agent_doc || %{}, "approval_policy", "never") do
        "mutating" -> tool_mod.mutating?()
        list when is_list(list) -> name in list
        _ -> false
      end
    end
  end

  @spec park_for_approval(map(), map(), ([term()], map() -> map())) :: map()
  def park_for_approval(
        %{cid: cid, task: tool_task, name: name, args: validated_args},
        state,
        apply_effects_fn
      ) do
    now = System.system_time(:millisecond)
    call_id = tool_task.checkpoint["call_id"]

    cwd =
      Map.get(validated_args, "cwd") ||
        tool_task.checkpoint["exec_cwd"] ||
        State.workspace_cwd(state.execution_env, state)

    waiting_task = %{
      Task.start_waiting(tool_task, now, %{"phase" => "approval"})
      | wake: %{"on" => "approval", "call_id" => call_id},
        started_at: tool_task.started_at || now
    }

    approval_record = %{
      "task_id" => to_string(waiting_task.id),
      "call_id" => call_id,
      "tool_name" => name,
      "arguments" => Schema.to_json_map(validated_args),
      "cwd" => cwd,
      "requested_at" => now
    }

    live =
      (state.docs[cid]["live"] || %{})
      |> State.put_tool_status(call_id, "awaiting_approval")
      |> update_in(["approvals"], fn existing ->
        Map.put(existing || %{}, to_string(waiting_task.id), approval_record)
      end)

    state = state |> State.put_task(waiting_task) |> State.put_doc(cid, "live", live)

    writes = [
      {:put_task, waiting_task},
      {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
    ]

    case Storage.commit(state.store, [writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}

        state =
          Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
            "live" => [["replace", live]]
          })

        State.report_catalog_active(state)
        apply_effects_fn.([], state)

      {:error, reason} ->
        send(self(), {:stop_storage_failed, reason})
        %{state | storage_failed: true}
    end
  end

  @spec clear_approval_entry(term(), pos_integer() | String.t()) :: term()
  def clear_approval_entry(live, task_id) when is_map(live) do
    case Map.get(live, "approvals") do
      approvals when is_map(approvals) ->
        remaining = Map.delete(approvals, to_string(task_id))

        if map_size(remaining) == 0,
          do: Map.delete(live, "approvals"),
          else: Map.put(live, "approvals", remaining)

      _ ->
        live
    end
  end

  def clear_approval_entry(live, _task_id), do: live
end
