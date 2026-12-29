defmodule H.Session.Server.Commands.Branch do
  @moduledoc false

  alias H.{Document, Schema, Storage, Submission}
  alias H.Session.Server.Commands.Context
  alias H.Session.Server.{ConversationEvents, StagedBatch, State, Submissions}

  @spec stage_fork(Context.t(), :fork_only | :fork_and_submit, map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_fork(
        %Context{
          from: from,
          cid: parent_cid,
          request_id: req_id,
          fingerprint: fp,
          args: args,
          now: now
        } = ctx,
        mode,
        state
      )
      when mode in [:fork_only, :fork_and_submit] do
    at_entry_id = args.at_entry_id

    case State.verify_visible_entry(state, parent_cid, at_entry_id) do
      {:ok, at_entry, state} ->
        {:ok, fork_docs, store} =
          Document.fork_docs(state.store, parent_cid, at_entry.seq,
            default_model: state.default_model
          )

        {:ok, child_cid, store} = Storage.mint_id(store)
        state = %{state | store: store}

        child_conv = %{
          id: child_cid,
          parent: %{conversation_id: parent_cid, at: at_entry_id},
          owner: :ownerless,
          entry_ids: []
        }

        state = %{
          state
          | conversations: Map.put(state.conversations, child_cid, child_conv),
            docs: Map.put(state.docs, child_cid, fork_docs)
        }

        base_writes = [
          {:check, {:unique_request_id, req_id, fp}},
          {:put_conversation, child_conv},
          {:put_doc, {:conversation, child_cid, "agent"},
           Document.wrap("agent", fork_docs["agent"])},
          {:put_doc, {:conversation, child_cid, "live"},
           Document.wrap("live", fork_docs["live"])},
          {:put_doc, {:conversation, child_cid, "inbox"},
           Document.wrap("inbox", fork_docs["inbox"])},
          {:put_doc, {:conversation, child_cid, "usage"},
           Document.wrap("usage", fork_docs["usage"])}
        ]

        case mode do
          :fork_and_submit ->
            {:ok, entry_id, store} = Storage.mint_id(state.store)
            {:ok, sub_id, store} = Storage.mint_id(store)
            state = %{state | store: store}

            content = State.normalize_content(args.content)
            entry = State.build_entry(entry_id, child_cid, "user", %{"content" => content}, now)
            state = State.record_entry(state, child_cid, entry_id)

            sub =
              Submission.new(%{
                id: sub_id,
                request_id: req_id,
                fingerprint: fp,
                kind: "fork_and_submit",
                status: "placed",
                conversation_id: child_cid,
                entry_id: entry_id,
                when_busy: Map.get(args, :when_busy, "follow_up"),
                when_idle: Map.get(args, :when_idle, "start"),
                created_at: now
              })

            {gen_task, next_live, state} =
              Submissions.start_pending_generation(child_cid, [sub_id], state, now)

            writes =
              base_writes ++
                [
                  {:append_entry, entry},
                  {:put_submission, sub},
                  {:put_task, gen_task},
                  {:put_doc, {:conversation, child_cid, "live"}, Document.wrap("live", next_live)}
                ]

            doc_ops = %{
              "agent" => [["replace", fork_docs["agent"]]],
              "live" => [["replace", next_live]],
              "inbox" => [["replace", fork_docs["inbox"]]],
              "usage" => [["replace", fork_docs["usage"]]]
            }

            staged = %StagedBatch{
              raw_item: Context.raw_item(ctx),
              writes: writes,
              conv_events: %{
                child_cid => %ConversationEvents{entries: [entry], doc_ops: doc_ops}
              },
              submissions: [sub],
              effects: [{:spawn_generation, child_cid, gen_task.id}],
              reply_from: from,
              receipt: Submission.to_receipt(sub, state.seq)
            }

            {:batch, staged, state}

          :fork_only ->
            {:ok, sub_id, store} = Storage.mint_id(state.store)
            state = %{state | store: store}

            sub =
              Submission.new(%{
                id: sub_id,
                request_id: req_id,
                fingerprint: fp,
                kind: "fork",
                status: "done",
                conversation_id: child_cid,
                entry_id: at_entry_id,
                created_at: now
              })

            writes = base_writes ++ [{:put_submission, sub}]

            doc_ops = %{
              "agent" => [["replace", fork_docs["agent"]]],
              "live" => [["replace", fork_docs["live"]]],
              "inbox" => [["replace", fork_docs["inbox"]]],
              "usage" => [["replace", fork_docs["usage"]]]
            }

            staged = %StagedBatch{
              raw_item: Context.raw_item(ctx),
              writes: writes,
              conv_events: %{child_cid => %ConversationEvents{doc_ops: doc_ops}},
              submissions: [sub],
              reply_from: from,
              receipt: Submission.to_receipt(sub, state.seq)
            }

            {:batch, staged, state}
        end

      {:error, :entry_not_visible, state} ->
        {:immediate, from, {:error, {:bad_request, "entry_not_visible"}}, [], state}
    end
  end

  @spec stage_configure(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_configure(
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

    if not is_nil(expected_seq) and
         expected_seq not in [conv_seq, state.seq, state.idle_resume_seq] do
      {:immediate, from, {:error, {:conflict, "expected_seq mismatch"}}, [], state}
    else
      {:ok, sub_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      prev_agent = state.docs[cid]["agent"]
      {next_agent, doc_ops} = Document.configure_agent(prev_agent, args)
      state = State.put_doc(state, cid, "agent", next_agent)

      sub =
        Submission.new(%{
          id: sub_id,
          request_id: req_id,
          fingerprint: fp,
          kind: "configure",
          status: "done",
          conversation_id: cid,
          created_at: now
        })

      writes = [
        {:check, {:unique_request_id, req_id, fp}},
        {:put_submission, sub},
        {:put_doc, {:conversation, cid, "agent"}, Document.wrap("agent", next_agent)}
      ]

      wake_effects =
        if Map.has_key?(args, :model) and next_agent["model"] != prev_agent["model"] do
          state.tasks
          |> Map.values()
          |> Enum.filter(fn t ->
            t.owner == {:conversation, cid} and
              t.status == "sleeping" and
              t.kind in ["generation", "compaction"] and
              get_in(t.wake, ["reason"]) == "wait"
          end)
          |> Enum.sort_by(& &1.id)
          |> Enum.map(&{:arm_wake_timer, &1.id, 0})
        else
          []
        end

      staged = %StagedBatch{
        raw_item: Context.raw_item(ctx),
        writes: writes,
        conv_events: %{cid => %ConversationEvents{doc_ops: %{"agent" => doc_ops}}},
        submissions: [sub],
        effects: wake_effects,
        reply_from: from,
        receipt: Submission.to_receipt(sub, state.seq)
      }

      {:batch, staged, state}
    end
  end

  @spec stage_rename(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_rename(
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

    if not is_nil(expected_seq) and expected_seq not in [state.seq, state.idle_resume_seq] do
      {:immediate, from, {:error, {:conflict, "expected_seq mismatch"}}, [], state}
    else
      {:ok, sub_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      next_title = Map.get(args, :title)

      next_meta =
        state.session_meta
        |> Map.put(:title, next_title)
        |> Map.put(:title_explicit, true)

      state = %{state | session_meta: next_meta}

      sub =
        Submission.new(%{
          id: sub_id,
          request_id: req_id,
          fingerprint: fp,
          kind: "rename",
          status: "done",
          conversation_id: cid,
          title: next_title,
          created_at: now
        })

      writes = [
        {:check, {:unique_request_id, req_id, fp}},
        {:put_session_meta, next_meta},
        {:put_submission, sub}
      ]

      staged = %StagedBatch{
        raw_item: Context.raw_item(ctx),
        writes: writes,
        conv_events: %{cid => %ConversationEvents{}},
        submissions: [sub],
        reply_from: from,
        receipt: Submission.to_receipt(sub, state.seq)
      }

      {:batch, staged, state}
    end
  end

  @spec stage_seed_entries(term(), pos_integer(), [map()], map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_seed_entries(from, cid, raw_entries, state) do
    if raw_entries == [] do
      {:immediate, from, {:ok, %{seeded: 0, seq: state.seq}}, [], state}
    else
      now = System.system_time(:millisecond)

      # Seeded branches receive fresh IDs. Resolve every source ID before
      # building entries so a compaction marker can point at its copied boundary
      # even when that boundary precedes the marker in the source transcript.
      {ids, state} =
        Enum.map_reduce(raw_entries, state, fn _raw, acc_st ->
          {:ok, id, store} = Storage.mint_id(acc_st.store)
          {id, %{acc_st | store: store}}
        end)

      normalized_seeds = Enum.map(raw_entries, &normalize_seed_entry(&1, now))

      source_ids =
        normalized_seeds
        |> Enum.zip(ids)
        |> Enum.reduce(%{}, fn {%{source_id: source_id}, id}, acc ->
          if is_integer(source_id), do: Map.put(acc, source_id, id), else: acc
        end)

      with {:ok, entries} <- build_seed_entries(normalized_seeds, ids, source_ids, cid) do
        state = Enum.reduce(ids, state, &State.record_entry(&2, cid, &1))
        writes = Enum.map(entries, &{:append_entry, &1})

        staged = %StagedBatch{
          raw_item: {:seed_entries, from, cid, raw_entries},
          writes: writes,
          conv_events: %{cid => %ConversationEvents{entries: entries}},
          reply_from: from,
          receipt: %{seeded: length(entries)}
        }

        {:batch, staged, state}
      else
        {:error, reason} -> {:immediate, from, {:error, reason}, [], state}
      end
    end
  end

  defp normalize_seed_entry(raw, now) when is_map(raw) do
    %{
      source_id: Schema.get_field(raw, :id, nil, prefer: :atom),
      kind: Schema.get_field(raw, :kind, nil, prefer: :atom),
      data: Schema.to_json_map(Schema.get_field(raw, :data, %{}, prefer: :atom) || %{}),
      created_at: Schema.get_field(raw, :created_at, nil, prefer: :atom) || now
    }
  end

  defp build_seed_entries(normalized_seeds, ids, source_ids, cid) do
    normalized_seeds
    |> Enum.zip(ids)
    |> Enum.reduce_while({:ok, []}, fn {seed, id}, {:ok, acc} ->
      case remap_seed_compaction(seed.kind, seed.data, source_ids) do
        {:ok, data} ->
          {:cont, {:ok, [State.build_entry(id, cid, seed.kind, data, seed.created_at) | acc]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp remap_seed_compaction("compaction", data, source_ids) when is_map(data) do
    case Map.get(data, "kept_from_id") do
      nil ->
        {:ok, data}

      id when is_integer(id) and map_size(source_ids) == 0 ->
        # Directly seeded entries have no source IDs to translate.
        {:ok, data}

      id when is_integer(id) ->
        case Map.fetch(source_ids, id) do
          {:ok, new_id} ->
            {:ok, Map.put(data, "kept_from_id", new_id)}

          :error ->
            {:error, {:bad_request, "compaction boundary not in seeded entries"}}
        end

      _ ->
        {:error, {:bad_request, "invalid compaction boundary"}}
    end
  end

  defp remap_seed_compaction(_kind, data, _source_ids), do: {:ok, data}
end
