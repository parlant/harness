defmodule H.Session.Server.Commands do
  @moduledoc """
  Command envelope deduplication and staging (`submit`, `fork`, `fork_and_submit`,
  `configure`, `abort`, `withdraw`, `rename`, `compact`, and `user_shell`
  delegation) for `H.Session.Server`.
  """

  alias H.{Document, Storage, Submission, Task}
  alias H.Session.{Compaction, UserShell}

  alias H.Session.Server.{
    ConversationEvents,
    Generation,
    StagedBatch,
    State,
    Submissions,
    Tools
  }

  def stage(from, cmd, state, staged_rev) do
    req_id = cmd.request_id
    cid = cmd.conversation_id
    command = cmd.command
    args = cmd.args
    fingerprint = Submission.fingerprint(command, cid, args)

    case Submissions.lookup(state, req_id) do
      {:ok, existing, next_state} ->
        if existing.fingerprint == fingerprint do
          {:immediate, from, {:ok, Submission.to_receipt(existing, next_state.seq)}, [],
           next_state}
        else
          {:immediate, from,
           {:error, {:conflict, "request_id already used with different payload"}}, [],
           next_state}
        end

      {:not_found, next_state} ->
        if Map.has_key?(next_state.conversations, cid) do
          dispatch(from, command, cid, req_id, fingerprint, args, next_state, staged_rev)
        else
          {:immediate, from, {:error, :not_found}, [], next_state}
        end
    end
  end

  def stage_user_shell_done(tid, attempt_id, result, state) do
    case UserShell.stage_done(tid, attempt_id, result, state) do
      {:skip, next_state} ->
        {:skip, next_state}

      {:batch, staged, next_state} ->
        maybe_drain_inbox_after_user_shell(tid, staged, next_state)
    end
  end

  def stage_user_shell_crashed(tid, attempt_id, reason, state) do
    case UserShell.stage_crashed(tid, attempt_id, reason, state) do
      {:skip, next_state} -> {:skip, next_state}
      {:batch, staged, next_state} -> maybe_drain_inbox_after_user_shell(tid, staged, next_state)
    end
  end

  # Command dispatch

  defp dispatch(from, "submit", cid, req_id, fp, args, state, _staged_rev) do
    now = System.system_time(:millisecond)

    case args.type do
      "write" ->
        stage_submit_write(from, cid, req_id, fp, args, state, now)

      "continue" ->
        if State.cwd_available?(state) do
          stage_submit_continue(from, cid, req_id, fp, state, now)
        else
          {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
        end

      "input" ->
        if State.cwd_available?(state) do
          stage_submit_input(from, cid, req_id, fp, args, state, now)
        else
          {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
        end
    end
  end

  defp dispatch(from, "fork", cid, req_id, fp, args, state, _staged_rev) do
    stage_fork(from, cid, req_id, fp, args, state, :fork_only)
  end

  defp dispatch(from, "fork_and_submit", cid, req_id, fp, args, state, _staged_rev) do
    if State.cwd_available?(state) do
      stage_fork(from, cid, req_id, fp, args, state, :fork_and_submit)
    else
      {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
    end
  end

  defp dispatch(from, "configure", cid, req_id, fp, args, state, _staged_rev) do
    stage_configure(from, cid, req_id, fp, args, state)
  end

  defp dispatch(from, "abort", cid, req_id, fp, args, state, _staged_rev) do
    stage_abort(from, cid, req_id, fp, args, state)
  end

  defp dispatch(from, "approve_tool", cid, req_id, fp, args, state, _staged_rev) do
    stage_approve_tool(from, cid, req_id, fp, args, state)
  end

  defp dispatch(from, "workspace_wait", cid, req_id, fp, args, state, _staged_rev) do
    wait = get_in(state.docs, [cid, "live", "workspace_wait"])

    if not is_nil(wait) and wait["task_id"] == to_string(args.task_id) and
         (args.action == "cancel" or wait["lease_id"] == args.lease_id) do
      case args.action do
        "cancel" ->
          stage_abort(
            from,
            cid,
            req_id,
            fp,
            Map.put(args, :reason, "wait_cancelled"),
            state,
            "workspace_wait"
          )

        "stop_holder" ->
          now = System.system_time(:millisecond)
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
            raw_item:
              {:command, from,
               %{command: "workspace_wait", conversation_id: cid, request_id: req_id, args: args}},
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

  defp dispatch(from, "withdraw", cid, req_id, fp, args, state, staged_rev) do
    stage_withdraw(from, cid, req_id, fp, args, state, staged_rev)
  end

  defp dispatch(from, "rename", cid, req_id, fp, args, state, _staged_rev) do
    stage_rename(from, cid, req_id, fp, args, state)
  end

  defp dispatch(from, "user_shell", cid, req_id, fp, args, state, _staged_rev) do
    if State.cwd_available?(state) do
      UserShell.stage(from, cid, req_id, fp, args, state)
    else
      {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
    end
  end

  defp dispatch(from, "compact", cid, req_id, fp, args, state, _staged_rev) do
    if State.cwd_available?(state) do
      stage_compact(from, cid, req_id, fp, args, state)
    else
      {:immediate, from, {:error, {:conflict, "cwd_missing"}}, [], state}
    end
  end

  # Individual command stagers

  defp stage_submit_write(from, cid, req_id, fp, args, state, now) do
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
      raw_item:
        {:command, from,
         %{command: "submit", conversation_id: cid, request_id: req_id, args: args}},
      writes: writes,
      conv_events: %{cid => %ConversationEvents{entries: [entry]}},
      submissions: [sub],
      reply_from: from,
      receipt: Submission.to_receipt(sub, state.seq)
    }

    {:batch, staged, state}
  end

  defp stage_submit_input(from, cid, req_id, fp, args, state, now) do
    when_busy = Map.get(args, :when_busy, "follow_up")
    when_idle = Map.get(args, :when_idle, "start")
    content = State.normalize_content(args.content)

    if State.conversation_busy?(state, cid) or
         Enum.any?(state.tasks, fn {_id, t} ->
           t.kind == "compaction" and t.status == "waiting" and
             t.owner == {:conversation, cid} and t.checkpoint["phase"] == "queued"
         end) do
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
          raw_item:
            {:command, from,
             %{command: "submit", conversation_id: cid, request_id: req_id, args: args}},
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
          raw_item:
            {:command, from,
             %{command: "submit", conversation_id: cid, request_id: req_id, args: args}},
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

  defp stage_submit_continue(from, cid, req_id, fp, state, now) do
    if State.conversation_busy?(state, cid) or
         Enum.any?(state.tasks, fn {_id, t} ->
           t.kind == "compaction" and t.status == "waiting" and
             t.owner == {:conversation, cid} and t.checkpoint["phase"] == "queued"
         end) do
      {:immediate, from, {:error, {:conflict, "conversation_busy"}}, [], state}
    else
      {:ok, sub_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      {drained_entries, drained_sub_writes, drained_sub_ids, inbox_ops, state} =
        Submissions.drain_inbox(cid, state, now, nil)

      {:ok, has_target, state} = Submissions.has_answerable_context?(cid, drained_entries, state)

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
          raw_item:
            {:command, from,
             %{
               command: "submit",
               conversation_id: cid,
               request_id: req_id,
               args: %{type: "continue"}
             }},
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
          raw_item:
            {:command, from,
             %{
               command: "submit",
               conversation_id: cid,
               request_id: req_id,
               args: %{type: "continue"}
             }},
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

  defp stage_fork(from, parent_cid, req_id, fp, args, state, mode)
       when mode in [:fork_only, :fork_and_submit] do
    at_entry_id = args.at_entry_id
    now = System.system_time(:millisecond)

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
              raw_item:
                {:command, from,
                 %{
                   command: "fork_and_submit",
                   conversation_id: parent_cid,
                   request_id: req_id,
                   args: args
                 }},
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
              raw_item:
                {:command, from,
                 %{command: "fork", conversation_id: parent_cid, request_id: req_id, args: args}},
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

  defp stage_configure(from, cid, req_id, fp, args, state) do
    expected_seq = Map.get(args, :expected_seq)
    conv_seq = Map.get(state.conv_last_seq, cid, state.seq)

    if not is_nil(expected_seq) and
         expected_seq not in [conv_seq, state.seq, state.idle_resume_seq] do
      {:immediate, from, {:error, {:conflict, "expected_seq mismatch"}}, [], state}
    else
      now = System.system_time(:millisecond)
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
        raw_item:
          {:command, from,
           %{command: "configure", conversation_id: cid, request_id: req_id, args: args}},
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
      source_id: H.Schema.get_field(raw, :id, nil, prefer: :atom),
      kind: H.Schema.get_field(raw, :kind, nil, prefer: :atom),
      data: State.stringify_json(H.Schema.get_field(raw, :data, %{}, prefer: :atom) || %{}),
      created_at: H.Schema.get_field(raw, :created_at, nil, prefer: :atom) || now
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

  defp abort_conversation_tasks(cid, reason, state, now) do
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

  defp collect_task_aborts(tasks, state, fun) do
    {writes_rev, next_state, effects_rev} =
      Enum.reduce(tasks, {[], state, []}, fn task, {acc_w, acc_s, acc_eff} ->
        {w, st, eff} = fun.(task, acc_s)
        {Enum.reverse(w, acc_w), st, Enum.reverse(eff, acc_eff)}
      end)

    {Enum.reverse(writes_rev), next_state, Enum.reverse(effects_rev)}
  end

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

  defp stage_abort(from, cid, req_id, fp, args, state, command \\ "abort") do
    now = System.system_time(:millisecond)
    reason = Map.get(args, :reason) || "aborted"
    task_id = Map.get(args, :task_id)

    if is_integer(task_id) and command == "abort" do
      stage_task_abort(from, cid, req_id, fp, args, task_id, reason, state, now)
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
        raw_item:
          {:command, from,
           %{command: command, conversation_id: cid, request_id: req_id, args: args}},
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

  defp stage_task_abort(from, cid, req_id, fp, args, task_id, reason, state, now) do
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
              raw_item:
                {:command, from,
                 %{command: "abort", conversation_id: cid, request_id: req_id, args: args}},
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

  defp task_belongs_to_conv?(task, cid, state) do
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

  defp build_conv_event(writes, live) do
    appended =
      Enum.flat_map(writes, fn
        {:append_entry, e} -> [e]
        _ -> []
      end)

    %ConversationEvents{entries: appended, doc_ops: %{"live" => [["replace", live]]}}
  end

  defp stage_approve_tool(from, cid, req_id, fp, args, state) do
    task_id = args.task_id
    decision = args.decision
    reason = Map.get(args, :reason)

    case Map.get(state.tasks, task_id) do
      nil ->
        {:immediate, from, {:error, :not_found}, [], state}

      task ->
        if not task_belongs_to_conv?(task, cid, state) do
          {:immediate, from, {:error, :not_found}, [], state}
        else
          if task.kind != "tool_call" or task.status != "waiting" or
               get_in(task.wake, ["on"]) != "approval" do
            {:immediate, from, {:error, {:conflict, "task_not_awaiting_approval"}}, [], state}
          else
            now = System.system_time(:millisecond)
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
                raw_item:
                  {:command, from,
                   %{
                     command: "approve_tool",
                     conversation_id: cid,
                     request_id: req_id,
                     args: args
                   }},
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
                Tools.stage_after_tool_settled(cid, done_task, entry, live, state, now, [])

              writes =
                [{:check, {:unique_request_id, req_id, fp}}, {:put_submission, sub}] ++
                  tool_staged.writes

              staged = %{
                tool_staged
                | raw_item:
                    {:command, from,
                     %{
                       command: "approve_tool",
                       conversation_id: cid,
                       request_id: req_id,
                       args: args
                     }},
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

  defp stage_withdraw(from, cid, req_id, fp, args, state, staged_rev) do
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
      now = System.system_time(:millisecond)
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
        raw_item:
          {:command, from,
           %{command: "withdraw", conversation_id: cid, request_id: req_id, args: args}},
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

  defp stage_rename(from, cid, req_id, fp, args, state) do
    expected_seq = Map.get(args, :expected_seq)

    if not is_nil(expected_seq) and expected_seq not in [state.seq, state.idle_resume_seq] do
      {:immediate, from, {:error, {:conflict, "expected_seq mismatch"}}, [], state}
    else
      now = System.system_time(:millisecond)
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
        raw_item:
          {:command, from,
           %{command: "rename", conversation_id: cid, request_id: req_id, args: args}},
        writes: writes,
        conv_events: %{cid => %ConversationEvents{}},
        submissions: [sub],
        reply_from: from,
        receipt: Submission.to_receipt(sub, state.seq)
      }

      {:batch, staged, state}
    end
  end

  defp stage_compact(from, cid, req_id, fp, args, state) do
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
        now = System.system_time(:millisecond)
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
          raw_item:
            {:command, from,
             %{command: "compact", conversation_id: cid, request_id: req_id, args: args}},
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
            now = System.system_time(:millisecond)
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
              raw_item:
                {:command, from,
                 %{command: "compact", conversation_id: cid, request_id: req_id, args: args}},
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

  defp maybe_put_non_empty_string(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp maybe_put_non_empty_string(map, _key, _value), do: map
end
