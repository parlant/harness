defmodule H.Session.Server.Commands.Compact do
  @moduledoc false

  alias H.{Document, Storage, Submission, Task}
  alias H.Session.Compaction
  alias H.Session.Server.Commands.Context
  alias H.Session.Server.{ConversationEvents, StagedBatch, State}

  @spec stage_compact(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_compact(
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
    expected_seq = Map.get(args, :expected_seq)
    conv_seq = Map.get(state.conv_last_seq, cid, state.seq)
    inbox = get_in(state.docs, [cid, "inbox"]) || []

    cond do
      not (is_integer(expected_seq) and expected_seq >= 0) ->
        {:immediate, from,
         {:error, {:bad_request, "expected_seq must be a non-negative integer"}}, [], state}

      expected_seq not in [conv_seq, state.seq, state.idle_resume_seq] ->
        {:immediate, from, {:error, {:conflict, "expected_seq mismatch"}}, [], state}

      Enum.any?(state.tasks, fn {_id, t} ->
        t.kind == "compaction" and t.owner == {:conversation, cid} and t.status != "terminal"
      end) or
          (Map.get(args, :when_busy) == "reject" and
             (State.conversation_busy?(state, cid) or inbox != [])) ->
        {:immediate, from, {:error, {:conflict, "conversation_busy"}}, [], state}

      State.conversation_busy?(state, cid) ->
        {:ok, sub_id, store} = Storage.mint_id(state.store)
        {:ok, task_id, store} = Storage.mint_id(store)
        state = %{state | store: store}

        sub =
          Submission.new(%{
            id: sub_id,
            request_id: req_id,
            fingerprint: fp,
            kind: "compact",
            status: "queued",
            conversation_id: cid,
            created_at: now
          })

        task =
          Task.new(%{
            id: task_id,
            kind: "compaction",
            owner: {:conversation, cid},
            status: "waiting",
            checkpoint: %{
              "conversation_id" => cid,
              "instructions" => Map.get(args, :instructions),
              "submission_ids" => [sub_id],
              "phase" => "queued",
              "retry_count" => 0
            },
            created_at: now
          })

        state = State.put_task(state, task)

        staged = %StagedBatch{
          raw_item: Context.raw_item(ctx),
          writes: [
            {:check, {:unique_request_id, req_id, fp}},
            {:put_submission, sub},
            {:put_task, task}
          ],
          submissions: [sub],
          reply_from: from,
          receipt: Submission.to_receipt(sub, state.seq)
        }

        {:batch, staged, state}

      true ->
        {:ok, entries, state} = State.load_visible_entries(state, cid)

        prep_opts = [
          keep_recent_chars: state.compaction_keep_recent_chars,
          max_tokens: state.compaction_max_tokens
        ]

        case Compaction.prepare(entries, prep_opts) do
          {:error, reason} ->
            {:immediate, from, {:error, {:conflict, Atom.to_string(reason)}}, [], state}

          {:ok, prep} ->
            {:ok, sub_id, store} = Storage.mint_id(state.store)
            {:ok, task_id, store} = Storage.mint_id(store)
            state = %{state | store: store}

            instructions = Map.get(args, :instructions)

            sub =
              Submission.new(%{
                id: sub_id,
                request_id: req_id,
                fingerprint: fp,
                kind: "compact",
                status: "placed",
                conversation_id: cid,
                created_at: now
              })

            task =
              Task.new(%{
                id: task_id,
                kind: "compaction",
                owner: {:conversation, cid},
                status: "pending",
                checkpoint: %{
                  "conversation_id" => cid,
                  "kept_from_id" => prep.kept_from_id,
                  "instructions" => instructions,
                  "max_tokens" => prep.max_tokens,
                  "retry_count" => 0,
                  "phase" => "summarize",
                  "submission_ids" => [sub_id]
                },
                created_at: now
              })

            next_live = %{
              "compaction" => %{
                "task_id" => to_string(task_id),
                "kept_from_id" => prep.kept_from_id,
                "status" => "pending"
              }
            }

            state =
              state
              |> State.put_task(task)
              |> State.put_doc(cid, "live", next_live)

            writes = [
              {:check, {:unique_request_id, req_id, fp}},
              {:put_submission, sub},
              {:put_task, task},
              {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
            ]

            staged = %StagedBatch{
              raw_item: Context.raw_item(ctx),
              writes: writes,
              conv_events: %{
                cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
              },
              submissions: [sub],
              effects: [{:spawn_compaction, cid, task_id}],
              reply_from: from,
              receipt: Submission.to_receipt(sub, state.seq)
            }

            {:batch, staged, state}
        end
    end
  end
end
