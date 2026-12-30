defmodule H.Session.Server.Generation.CompactionRun do
  @moduledoc false

  require Logger

  alias H.{Document, Schema, Storage, Task}
  alias H.Session.Compaction
  alias H.Session.Server.Generation.Retry

  alias H.Session.Server.{
    ConversationEvents,
    StagedBatch,
    State,
    Stream,
    Submissions,
    Worker
  }

  @spec spawn_compaction_worker(pos_integer(), pos_integer(), map()) :: map()
  def spawn_compaction_worker(cid, comp_task_id, state) do
    case Map.get(state.tasks, comp_task_id) do
      %{kind: "compaction", status: status} = comp_task when status in ["pending", "sleeping"] ->
        now = System.system_time(:millisecond)
        cp = comp_task.checkpoint
        kept_from_id = cp["kept_from_id"]
        max_tokens = cp["max_tokens"] || state.compaction_max_tokens
        instructions = cp["instructions"]

        {:ok, entries, state} = State.load_visible_entries(state, cid)

        case Compaction.prepare(entries, kept_from_id: kept_from_id, max_tokens: max_tokens) do
          {:error, reason} ->
            commit_immediate_compaction_failure(
              %{
                cid: cid,
                task: comp_task,
                code: Atom.to_string(reason),
                message: "Compaction boundary is no longer valid (#{reason})"
              },
              state,
              now
            )

          {:ok, prep} ->
            {:ok, attempt_id, store} = Storage.mint_id(state.store)
            state = %{state | store: store}

            config = Retry.inference_config(state)

            policy =
              Retry.dispatch_policy(
                state.provider_mod,
                config,
                state.docs[cid]["agent"]["model"]
              )

            running_task = Task.start_running(comp_task, attempt_id, now, policy)
            live = state.docs[cid]["live"] || %{}

            comp_live =
              (Map.get(live, "compaction") || %{})
              |> Map.put("task_id", to_string(comp_task_id))
              |> Map.put("kept_from_id", kept_from_id)
              |> Map.put("status", "running")
              |> Retry.mark_retry_running()
              |> Retry.mark_wait_running()

            next_live =
              live |> Map.drop(["run", "generation"]) |> Map.put("compaction", comp_live)

            state =
              state
              |> State.put_task(running_task)
              |> State.put_doc(cid, "live", next_live)

            # Persist running intent before spawning worker!
            case Storage.commit(state.store, [
                   [
                     {:put_task, running_task},
                     {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
                   ]
                 ]) do
              {:error, io_err} ->
                Logger.error(
                  "Session #{state.session_id} compaction intent commit failed: #{inspect(io_err)}"
                )

                send(self(), {:stop_storage_failed, io_err})
                %{state | storage_failed: true}

              {:ok, %{seqs: [batch_seq]}, committed_store} ->
                state = %{state | store: committed_store, seq: batch_seq}

                state =
                  Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
                    "live" => [["replace", next_live]]
                  })

                harness_opts =
                  H.Session.CodeMode.context_options(state, cid)

                worker_spec = %{
                  server_pid: self(),
                  inc: state.incarnation,
                  comp_task_id: comp_task_id,
                  attempt_id: attempt_id,
                  cid: cid,
                  session_id: state.session_id,
                  agent: state.docs[cid]["agent"],
                  provider_mod: state.provider_mod,
                  config: config,
                  prep: prep,
                  instructions: instructions,
                  harness_id: Map.get(state, :harness_id) || "coding",
                  harness_opts: harness_opts
                }

                {:ok, worker_pid} =
                  Elixir.Task.Supervisor.start_child(
                    state.task_sup,
                    H.Session.Server.Generation,
                    :run_compaction_worker,
                    [%H.Credentials.Redacted{value: worker_spec}]
                  )

                ref = Process.monitor(worker_pid)

                worker_info = %Worker{
                  task_id: comp_task_id,
                  conv_id: cid,
                  kind: :compaction,
                  pid: worker_pid,
                  monitor_ref: ref,
                  started_at: now,
                  deadline_mono_ms:
                    System.monotonic_time(:millisecond) + Retry.stream_timeout_ms(config)
                }

                %{state | workers: Map.put(state.workers, attempt_id, worker_info)}
            end
        end

      _ ->
        state
    end
  end

  @spec stage_done(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_done(tid, attempt_id, comp_res, state) do
    {worker, workers} = Map.pop(state.workers, attempt_id)
    if worker, do: Process.demonitor(worker.monitor_ref, [:flush])
    state = %{state | workers: workers}

    case Map.get(state.tasks, tid) do
      nil ->
        {:skip, state}

      %{status: "terminal"} ->
        {:skip, state}

      comp_task ->
        now = System.system_time(:millisecond)
        cid = comp_task.checkpoint["conversation_id"]

        case comp_res do
          {:ok, result} ->
            stage_compaction_success(comp_task, cid, result, state, now)

          {:error, err} ->
            {:batch, staged, state} = stage_compaction_error(comp_task, cid, err, state, now)

            if is_integer(comp_task.checkpoint["attempt_id"]) do
              {staged, state} = Retry.mark_unaccounted_attempt(staged, state, cid)
              {:batch, staged, state}
            else
              {:batch, staged, state}
            end
        end
    end
  end

  @spec abort_compaction_run(map(), pos_integer(), String.t(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()]}
  def abort_compaction_run(comp_task, cid, reason, state, now) do
    aborted_task = Task.abort(comp_task, reason, now)
    state = State.put_task(state, aborted_task)

    sub_ids = comp_task.checkpoint["submission_ids"] || []
    {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, reason, state, now)

    next_live =
      if comp_task.checkpoint["phase"] == "queued" do
        # No provider attempt took place; do not mask an existing live failure.
        state.docs[cid]["live"] || %{}
      else
        compaction_failure(state.docs[cid]["live"], comp_task, reason, "Compaction aborted")
      end

    state = State.put_doc(state, cid, "live", next_live)

    writes =
      [{:put_task, aborted_task}] ++
        sub_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    effects =
      State.worker_kill_effects(state, comp_task.id) ++
        [{:cancel_wake_timer, comp_task.id}] ++
        Retry.wait_unwatch_effect(comp_task)

    {writes, state, effects}
  end

  @spec compaction_failure(map() | nil, map(), String.t(), String.t()) :: map()
  def compaction_failure(live, task, code, message) do
    (live || %{})
    |> Map.drop(["compaction", "run", "generation"])
    |> Map.put("compaction_failure", %{
      "reason" => code,
      "code" => code,
      "message" => message,
      "automatic" => task.checkpoint["automatic"] == true
    })
  end

  @spec run_compaction_worker(term()) :: term()
  def run_compaction_worker(%H.Credentials.Redacted{value: spec}),
    do: run_compaction_worker(spec)

  def run_compaction_worker(%{
        server_pid: server_pid,
        inc: inc,
        comp_task_id: comp_task_id,
        attempt_id: attempt_id,
        cid: cid,
        session_id: session_id,
        agent: agent,
        provider_mod: provider_mod,
        config: config,
        prep: prep,
        instructions: instructions,
        harness_id: harness_id,
        harness_opts: harness_opts
      }) do
    Process.flag(:sensitive, true)

    res =
      with {:ok, harness_mod} <- H.Harness.resolve(harness_id, harness_opts),
           req =
             Compaction.build_request(prep, agent,
               instructions: instructions,
               model: Map.get(agent, "model")
             ),
           projection = %{
             session_id: session_id,
             conversation_id: cid,
             purpose: :compaction,
             agent: agent,
             request: req
           },
           {:ok, prepared_req} <-
             H.Harness.apply_prepare_context(harness_mod, projection, req, harness_opts) do
        Compaction.summarize(prep, agent, provider_mod, config,
          instructions: instructions,
          request:
            prepared_req |> Map.put(:session_id, session_id) |> Map.put(:conversation_id, cid)
        )
      else
        {:error, %{code: "context_preparation_failed"} = err} ->
          {:error, err}

        {:error, :unknown_harness} ->
          {:error,
           %{
             code: "context_preparation_failed",
             message: "Context preparation failed (:unknown_harness).",
             retryable: false
           }}
      end

    send(server_pid, {:worker_done, inc, comp_task_id, attempt_id, {:compaction_result, res}})
  end

  defp commit_immediate_compaction_failure(
         %{cid: cid, task: comp_task, code: code, message: message},
         state,
         now
       ) do
    done_task = Task.complete(comp_task, %{"status" => "unanswered", "reason" => code}, now)
    sub_ids = comp_task.checkpoint["submission_ids"] || []
    {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, code, state, now)

    next_live = compaction_failure(state.docs[cid]["live"], comp_task, code, message)

    state =
      state
      |> State.put_task(done_task)
      |> State.put_doc(cid, "live", next_live)

    writes =
      [{:put_task, done_task}] ++
        sub_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    case Storage.commit(state.store, [writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}

        state =
          Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
            "live" => [["replace", next_live]]
          })

        Stream.broadcast_settled_submissions(state, writes, batch_seq)

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        %{state | storage_failed: true}
    end
  end

  defp stage_compaction_success(comp_task, cid, result, state, now) do
    {:ok, entries, state} = State.load_visible_entries(state, cid)

    case List.last(entries) do
      %{kind: "compaction", id: existing_entry_id} ->
        done_task =
          Task.complete(
            comp_task,
            %{"status" => "done", "entry_id" => existing_entry_id},
            now
          )

        sub_ids = comp_task.checkpoint["submission_ids"] || []
        {sub_writes, state} = Submissions.settle(sub_ids, :done, existing_entry_id, state, now)

        next_live = Map.delete(state.docs[cid]["live"] || %{}, "compaction")

        state =
          state
          |> State.put_task(done_task)
          |> State.put_doc(cid, "live", next_live)

        writes =
          [{:put_task, done_task}] ++
            sub_writes ++
            [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

        staged = %StagedBatch{
          raw_item: {:worker_done, comp_task.id, :none, {:compaction_result, {:ok, result}}},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          }
        }

        {:batch, staged, state}

      _ ->
        {:ok, entry_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store}

        entry_data = Compaction.entry_data(result)
        entry = State.build_entry(entry_id, cid, "compaction", entry_data, now)
        state = State.record_entry(state, cid, entry_id)

        usage_map = Schema.to_json_map(Map.get(result, :usage, %{}))
        {next_usage, usage_ops} = Document.accumulate_usage(state.docs[cid]["usage"], usage_map)
        state = State.put_doc(state, cid, "usage", next_usage)

        usage_writes =
          if usage_ops == [],
            do: [],
            else: [{:put_doc, {:conversation, cid, "usage"}, Document.wrap("usage", next_usage)}]

        done_task =
          Task.complete(
            comp_task,
            %{
              "status" => "done",
              "entry_id" => entry_id,
              "kept_from_id" => result.kept_from_id
            },
            now
          )

        sub_ids = comp_task.checkpoint["submission_ids"] || []
        automatic? = comp_task.checkpoint["automatic"] == true

        {sub_writes, state} =
          if automatic?,
            do: {[], state},
            else: Submissions.settle(sub_ids, :done, entry_id, state, now)

        state = State.put_task(state, done_task)

        # An automatic checkpoint has already compacted this boundary. A manual
        # request queued behind it cannot run against the same history; settle it
        # before the automatic run resumes and leaves follow-ups in the inbox.
        {queued_writes, state} =
          Submissions.fail_queued_compaction(cid, state, now, "already_compacted")

        {drained_entries, drained_sub_writes, next_sub_ids, inbox_ops, state} =
          if automatic? and comp_task.checkpoint["isolated_submission"] == true do
            {[], [], [], [], state}
          else
            Submissions.drain_inbox(cid, state, now, if(automatic?, do: "steer", else: nil))
          end

        next_sub_ids = if automatic?, do: sub_ids ++ next_sub_ids, else: next_sub_ids

        {next_run_writes, next_live, next_effects, state} =
          if drained_entries == [] and not automatic? do
            live = Map.delete(state.docs[cid]["live"] || %{}, "compaction")
            {[], live, [], State.put_doc(state, cid, "live", live)}
          else
            turns = comp_task.checkpoint["turns"] || 1

            run_opts =
              if automatic? do
                [
                  turns: turns,
                  run_budget_id: H.Session.CodeMode.budget_id(comp_task),
                  run_started_at: comp_task.checkpoint["run_started_at"] || now,
                  run_start_cost:
                    comp_task.checkpoint["run_start_cost"] ||
                      get_in(state.docs, [cid, "usage", "cost"]) || 0.0
                ]
              else
                [turns: turns]
              end

            {next_gen, live, state} =
              Submissions.start_pending_generation(
                cid,
                next_sub_ids,
                state,
                now,
                run_opts
              )

            {[{:put_task, next_gen}], live, [{:spawn_generation, cid, next_gen.id}], state}
          end

        all_entries = [entry | drained_entries]

        writes =
          Enum.map(all_entries, &{:append_entry, &1}) ++
            usage_writes ++
            sub_writes ++
            drained_sub_writes ++
            [{:put_task, done_task}] ++
            queued_writes ++
            next_run_writes ++
            [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}] ++
            if(inbox_ops == [],
              do: [],
              else: [
                {:put_doc, {:conversation, cid, "inbox"},
                 Document.wrap("inbox", state.docs[cid]["inbox"])}
              ]
            )

        doc_ops =
          %{"live" => [["replace", next_live]]}
          |> maybe_put_non_empty_ops("usage", usage_ops)
          |> maybe_put_non_empty_ops("inbox", inbox_ops)

        staged = %StagedBatch{
          raw_item: {:worker_done, comp_task.id, :none, {:compaction_result, {:ok, result}}},
          writes: writes,
          conv_events: %{cid => %ConversationEvents{entries: all_entries, doc_ops: doc_ops}},
          effects: next_effects
        }

        {:batch, staged, state}
    end
  end

  defp stage_compaction_error(comp_task, cid, err, state, now) do
    retryable = Map.get(err, :retryable, false) == true
    retry_count = (comp_task.checkpoint["retry_count"] || 0) + 1
    live = state.docs[cid]["live"] || %{}

    cond do
      Retry.valid_wait_error?(err) ->
        {writes, next_live, effects, state} =
          Retry.schedule_inference_wait(
            %{task: comp_task, cid: cid, live: live, error: err},
            state,
            now
          )

        staged = %StagedBatch{
          raw_item: {:worker_done, comp_task.id, :none, {:compaction_result, {:error, err}}},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          },
          effects: effects
        }

        {:batch, staged, state}

      retryable and retry_count <= state.retry_limit ->
        {writes, next_live, delay_ms, state} =
          Retry.schedule_inference_retry(
            %{task: comp_task, cid: cid, live: live, retry_count: retry_count, error: err},
            state,
            now
          )

        staged = %StagedBatch{
          raw_item: {:worker_done, comp_task.id, :none, {:compaction_result, {:error, err}}},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          },
          effects: [{:arm_wake_timer, comp_task.id, delay_ms}]
        }

        {:batch, staged, state}

      true ->
        failure = Retry.inference_failure(err, comp_task, state)
        code = failure["code"]
        message = failure["message"]

        done_task =
          Task.complete(comp_task, %{"status" => "unanswered", "reason" => code}, now)

        sub_ids = comp_task.checkpoint["submission_ids"] || []
        {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, code, state, now)

        next_live =
          compaction_failure(live, comp_task, code, message)
          |> update_in(["compaction_failure"], &Map.merge(&1, failure))

        state =
          state
          |> State.put_task(done_task)
          |> State.put_doc(cid, "live", next_live)

        staged = %StagedBatch{
          raw_item: {:worker_done, comp_task.id, :none, {:compaction_result, {:error, err}}},
          writes:
            [{:put_task, done_task}] ++
              sub_writes ++
              [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}],
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          }
        }

        {:batch, staged, state}
    end
  end

  defp maybe_put_non_empty_ops(map, _key, []), do: map
  defp maybe_put_non_empty_ops(map, key, ops), do: Map.put(map, key, ops)
end
