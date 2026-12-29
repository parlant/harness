defmodule H.Session.Server.Commands.Approval do
  @moduledoc false

  alias H.{Document, Storage, Submission, Task}
  alias H.Session.Server.Commands.{Abort, Context}
  alias H.Session.Server.{ConversationEvents, StagedBatch, State, Tools}

  @spec stage_approve_tool(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_approve_tool(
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
    task_id = args.task_id
    decision = args.decision
    reason = Map.get(args, :reason)

    case Map.get(state.tasks, task_id) do
      nil ->
        {:immediate, from, {:error, :not_found}, [], state}

      task ->
        if not Abort.task_belongs_to_conv?(task, cid, state) do
          {:immediate, from, {:error, :not_found}, [], state}
        else
          if task.kind != "tool_call" or task.status != "waiting" or
               get_in(task.wake, ["on"]) != "approval" do
            {:immediate, from, {:error, {:conflict, "task_not_awaiting_approval"}}, [], state}
          else
            {:ok, sub_id, store} = Storage.mint_id(state.store)
            state = %{state | store: store}
            call_id = task.checkpoint["call_id"]
            name = task.checkpoint["name"]

            sub =
              Submission.new(%{
                id: sub_id,
                request_id: req_id,
                fingerprint: fp,
                kind: "approve_tool",
                status: "done",
                conversation_id: cid,
                reason: reason,
                created_at: now
              })

            if decision == "allow" do
              memos =
                (task.memos || %{})
                |> Map.put("approval_decision", "allow")
                |> Map.put("approved_at", now)
                |> maybe_put_non_empty_string("approval_reason", reason)

              pending_task = %{
                task
                | status: "pending",
                  wake: nil,
                  memos: memos,
                  checkpoint: Map.put(task.checkpoint, "phase", "approved"),
                  updated_at: now
              }

              live =
                (state.docs[cid]["live"] || %{})
                |> State.put_tool_status(call_id, "pending")
                |> Tools.clear_approval_entry(task.id)

              state = state |> State.put_task(pending_task) |> State.put_doc(cid, "live", live)

              writes = [
                {:check, {:unique_request_id, req_id, fp}},
                {:put_submission, sub},
                {:put_task, pending_task},
                {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
              ]

              staged = %StagedBatch{
                raw_item: Context.raw_item(ctx),
                writes: writes,
                conv_events: %{
                  cid => %ConversationEvents{doc_ops: %{"live" => [["replace", live]]}}
                },
                submissions: [sub],
                effects: [{:spawn_tool, cid, pending_task.id}],
                reply_from: from,
                receipt: Submission.to_receipt(sub, state.seq)
              }

              {:batch, staged, state}
            else
              {:ok, entry_id, store} = Storage.mint_id(state.store)
              state = %{state | store: store}

              deny_msg =
                if is_binary(reason) and String.trim(reason) != "" do
                  "Tool '#{name}' execution denied by operator: #{reason}"
                else
                  "Tool '#{name}' execution denied by operator."
                end

              entry_data = %{
                "tool_call_id" => call_id,
                "name" => name,
                "content" => [%{"type" => "text", "text" => deny_msg}],
                "details" =>
                  %{
                    "denied" => true,
                    "diagnostic" => "tool_denied"
                  }
                  |> maybe_put_non_empty_string("reason", reason),
                "is_error" => true,
                "diagnostic" => "tool_denied"
              }

              entry = State.build_entry(entry_id, cid, "tool_result", entry_data, now)
              state = State.record_entry(state, cid, entry_id)

              done_task =
                Task.complete(
                  task,
                  %{"entry_id" => entry_id, "is_error" => true, "diagnostic" => "tool_denied"},
                  now
                )

              live =
                (state.docs[cid]["live"] || %{})
                |> State.put_tool_status(call_id, "done")
                |> Tools.clear_approval_entry(task.id)

              state = state |> State.put_task(done_task) |> State.put_doc(cid, "live", live)

              {:batch, tool_staged, state} =
                Tools.stage_after_tool_settled(
                  %{cid: cid, task: done_task, entry: entry, live: live, effects: []},
                  state,
                  now
                )

              writes =
                [{:check, {:unique_request_id, req_id, fp}}, {:put_submission, sub}] ++
                  tool_staged.writes

              staged = %{
                tool_staged
                | raw_item: Context.raw_item(ctx),
                  writes: writes,
                  submissions: [sub],
                  reply_from: from,
                  receipt: Submission.to_receipt(sub, state.seq)
              }

              {:batch, staged, state}
            end
          end
        end
    end
  end

  defp maybe_put_non_empty_string(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp maybe_put_non_empty_string(map, _key, _value), do: map
end
