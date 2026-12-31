defmodule H.Session.Server.Generation.Turn do
  @moduledoc false

  require Logger

  alias H.{Context, Document, Schema, Storage, Task}
  alias H.Session.Compaction
  alias H.Session.Subagents.ModelGuidance
  alias H.Session.Server.Generation.{Budget, CompactionRun, Retry}

  alias H.Session.Server.{
    ConversationEvents,
    Effects,
    StagedBatch,
    State,
    Stream,
    Submissions,
    Tools,
    Worker
  }

  @spec spawn_generation_worker(pos_integer(), pos_integer(), map()) :: map()
  def spawn_generation_worker(cid, gen_task_id, state) do
    case Map.get(state.tasks, gen_task_id) do
      %{kind: "generation", status: status} = gen_task when status in ["pending", "sleeping"] ->
        {:ok, entries, state} = State.load_visible_entries(state, cid)

        request =
          Context.build_request(
            entries,
            state.docs[cid]["agent"],
            State.build_tool_specs(state.tools)
            |> H.Session.CodeMode.offered_specs(
              state.harness_id,
              H.Session.CodeMode.context_options(state, cid)
            ),
            cwd: state.cwd
          )

        case Compaction.auto_boundary(entries, request, %{
               cwd: state.cwd,
               limits: state.auto_compaction,
               keep_recent_chars: state.compaction_keep_recent_chars,
               provider: state.provider_mod,
               provider_config: state.provider_config
             }) do
          nil ->
            start_generation_attempt(cid, gen_task, state, request)

          :no_progress ->
            fail_oversized_generation(gen_task, cid, state)

          kept_from_id ->
            checkpoint =
              Map.merge(gen_task.checkpoint, %{
                "automatic" => true,
                "phase" => "summarize",
                "kept_from_id" => kept_from_id,
                "max_tokens" => state.compaction_max_tokens,
                "retry_count" => 0
              })

            task = %{gen_task | kind: "compaction", checkpoint: checkpoint}

            # spawn_compaction_worker persists the new kind, boundary and live doc before calling the provider.
            CompactionRun.spawn_compaction_worker(cid, task.id, State.put_task(state, task))
        end

      _ ->
        state
    end
  end

  @spec stage_done(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_done(tid, attempt_id, gen_result, state) do
    {worker, workers} = Map.pop(state.workers, attempt_id)
    if worker, do: Process.demonitor(worker.monitor_ref, [:flush])
    state = %{state | workers: workers}

    case Map.get(state.tasks, tid) do
      nil ->
        {:skip, state}

      %{status: "terminal"} ->
        {:skip, state}

      gen_task ->
        now = System.system_time(:millisecond)
        cid = gen_task.checkpoint["conversation_id"]

        duration_ms =
          if not is_nil(worker) and is_integer(worker.started_at),
            do: max(now - worker.started_at, 0)

        state = Stream.clear_ephemeral_for_conv(state, cid)

        case gen_result do
          {:ok, resp} ->
            stage_generation_success(
              %{task: gen_task, cid: cid, resp: resp, duration_ms: duration_ms},
              state,
              now
            )

          {:cancelled, partial} ->
            {:batch, staged, state} =
              stage_generation_cancelled(gen_task, cid, partial, state, now)

            {staged, state} = Retry.mark_unaccounted_attempt(staged, state, cid)
            {:batch, staged, state}

          {:error, err} ->
            {:batch, staged, state} = stage_generation_error(gen_task, cid, err, state, now)

            if is_integer(gen_task.checkpoint["attempt_id"]) do
              {staged, state} = Retry.mark_unaccounted_attempt(staged, state, cid)
              {:batch, staged, state}
            else
              {:batch, staged, state}
            end
        end
    end
  end

  @spec abort_generation_run(map(), pos_integer(), String.t(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()]}
  def abort_generation_run(gen_task, cid, reason, state, now) do
    eph = Map.get(state.ephemeral, cid)
    live = Stream.merge_ephemeral_into_live(state.docs[cid]["live"], eph)
    state = Stream.clear_ephemeral_for_conv(state, cid)

    {partial_writes, state} = maybe_append_aborted_partial(cid, live, state, now)

    child_ids = gen_task.checkpoint["tool_task_ids"] || []

    {tool_writes, state, tool_kills} =
      Tools.abort_child_tools(
        %{child_ids: child_ids, cid: cid, live: live, reason: reason},
        state,
        now
      )

    aborted_gen = Task.abort(gen_task, reason, now)
    state = State.put_task(state, aborted_gen)

    sub_ids = gen_task.checkpoint["submission_ids"] || []
    {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, reason, state, now)

    next_live =
      live
      |> Map.delete("run")
      |> Map.delete("generation")
      |> Map.delete("tools")
      |> Map.delete("approvals")
      |> Map.delete("workspace_wait")
      |> Map.put("run_failure", %{"reason" => reason})

    state = State.put_doc(state, cid, "live", next_live)

    writes =
      partial_writes ++
        tool_writes ++
        [{:put_task, aborted_gen}] ++
        sub_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    effects =
      State.worker_kill_effects(state, gen_task.id) ++
        tool_kills ++
        [{:release_lease, cid}, {:cancel_wake_timer, gen_task.id}] ++
        Retry.wait_unwatch_effect(gen_task)

    {writes, state, effects}
  end

  @spec maybe_append_aborted_partial(pos_integer(), map() | nil, map(), integer()) ::
          {[H.Storage.write()], map()}
  def maybe_append_aborted_partial(cid, live, state, now) do
    msg = (live || %{}) |> Map.get("generation", %{}) |> Map.get("message", %{})
    thinking = Map.get(msg, "thinking", "")
    text = Map.get(msg, "text", "")
    tool_calls = Map.get(msg, "tool_calls", [])

    blocks =
      []
      |> maybe_prepend_block("text", text)
      |> maybe_prepend_block("thinking", thinking)

    if blocks != [] or (is_list(tool_calls) and tool_calls != []) do
      {:ok, entry_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      entry_data = %{
        "content" => blocks,
        "tool_calls" => State.stringify_tool_calls(tool_calls),
        "aborted" => true,
        "finish_reason" => "aborted"
      }

      entry = State.build_entry(entry_id, cid, "assistant", entry_data, now)
      state = State.record_entry(state, cid, entry_id)
      {[{:append_entry, entry}], state}
    else
      {[], state}
    end
  end

  @spec run_generation_worker(term()) :: term()
  def run_generation_worker(%H.Credentials.Redacted{value: spec}),
    do: run_generation_worker(spec)

  def run_generation_worker(%{
        server_pid: server_pid,
        inc: inc,
        gen_task_id: gen_task_id,
        attempt_id: attempt_id,
        cid: cid,
        session_id: session_id,
        agent: agent,
        provider_mod: provider_mod,
        config: config,
        request: request,
        harness_id: harness_id,
        harness_opts: harness_opts
      }) do
    Process.flag(:sensitive, true)

    emit = fn ev ->
      send(server_pid, {:gen_chunk, inc, gen_task_id, attempt_id, cid, ev})
    end

    hint =
      if Enum.any?(request.tools, &(&1.name == "subagent")) or
           "subagent" in get_in(harness_opts, [:code_mode_scope, :capabilities]) do
        ModelGuidance.hint(request[:model], provider_mod, config)
      else
        ""
      end

    harness_opts = Keyword.put(harness_opts, :subagent_model_hint, hint)

    res =
      with {:ok, harness_mod} <- H.Harness.resolve(harness_id, harness_opts),
           projection = %{
             session_id: session_id,
             conversation_id: cid,
             purpose: :generation,
             agent: agent,
             request: request
           },
           {:ok, prepared_request} <-
             H.Harness.apply_prepare_context(
               harness_mod,
               projection,
               request,
               harness_opts
             ) do
        case provider_mod.stream_turn(
               config,
               prepared_request
               |> enrich_subagent_request(hint)
               |> Map.put(:session_id, session_id)
               |> Map.put(:conversation_id, cid),
               emit
             ) do
          {:ok, resp} when is_map(resp) ->
            scope = %{
              session_id: session_id,
              conversation_id: cid,
              model: get_in(agent, ["model"]),
              finish_reason: to_string(Map.get(resp, :finish_reason) || "stop")
            }

            annotation = H.Harness.safe_project_response(harness_mod, resp, scope)
            {:ok, Map.put(resp, :precomputed_harness_annotation, annotation)}

          other ->
            other
        end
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

    send(server_pid, {:worker_done, inc, gen_task_id, attempt_id, {:generation_result, res}})
  end

  defp enrich_subagent_request(%{tools: specs} = request, hint) when is_list(specs) do
    Map.put(request, :tools, ModelGuidance.append_hint(specs, hint))
  end

  defp enrich_subagent_request(request, _hint), do: request

  defp fail_oversized_generation(gen_task, cid, state) do
    prev_state = state

    error = %{
      code: "compaction_no_progress",
      message:
        "Request exceeds the context budget, but automatic compaction cannot reduce it enough. Shorten the retained input or raise the limit.",
      retryable: false
    }

    {:batch, staged, state} =
      stage_generation_error(gen_task, cid, error, state, System.system_time(:millisecond))

    case Storage.commit(state.store, [staged.writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state =
          Stream.apply_committed_batches([staged], [batch_seq], %{state | store: committed_store})

        next_state = Effects.apply_effects_list(staged.effects, state)
        State.maybe_report_catalog_runtime(prev_state, next_state)
        next_state

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        %{state | storage_failed: true}
    end
  end

  defp start_generation_attempt(cid, gen_task, state, request) do
    gen_task_id = gen_task.id
    now = System.system_time(:millisecond)
    {:ok, attempt_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    config = Retry.inference_config(state)
    policy = Retry.dispatch_policy(state.provider_mod, config, request[:model])
    running_task = Task.start_running(gen_task, attempt_id, now, policy)

    state = State.put_task(state, running_task)

    # Persist running intent before spawning worker!
    case Storage.commit(state.store, [[{:put_task, running_task}]]) do
      {:error, io_err} ->
        Logger.error("Session #{state.session_id} intent commit failed: #{inspect(io_err)}")
        send(self(), {:stop_storage_failed, io_err})
        %{state | storage_failed: true}

      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}

        harness_opts = H.Session.CodeMode.context_options(state, cid)

        worker_spec = %{
          server_pid: self(),
          inc: state.incarnation,
          gen_task_id: gen_task_id,
          attempt_id: attempt_id,
          cid: cid,
          session_id: state.session_id,
          agent: state.docs[cid]["agent"],
          provider_mod: state.provider_mod,
          config: config,
          request: request,
          harness_id: Map.get(state, :harness_id) || "coding",
          harness_opts: harness_opts
        }

        {:ok, worker_pid} =
          Elixir.Task.Supervisor.start_child(
            state.task_sup,
            H.Session.Server.Generation,
            :run_generation_worker,
            [%H.Credentials.Redacted{value: worker_spec}]
          )

        ref = Process.monitor(worker_pid)

        worker_info = %Worker{
          task_id: gen_task_id,
          conv_id: cid,
          kind: :generation,
          pid: worker_pid,
          monitor_ref: ref,
          started_at: now,
          deadline_mono_ms: System.monotonic_time(:millisecond) + Retry.stream_timeout_ms(config)
        }

        %{state | workers: Map.put(state.workers, attempt_id, worker_info)}
    end
  end

  defp stage_generation_success(
         %{task: gen_task, cid: cid, resp: resp, duration_ms: duration_ms},
         state,
         now
       ) do
    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    tool_calls = State.stringify_tool_calls(Map.get(resp, :tool_calls, []))
    usage_map = Schema.to_json_map(Map.get(resp, :usage, %{}))

    entry_data = %{
      "content" => Schema.to_json_map(Map.get(resp, :content, [])),
      "tool_calls" => tool_calls,
      "finish_reason" => to_string(Map.get(resp, :finish_reason) || "stop"),
      "usage" => usage_map,
      "provider_meta" => Schema.to_json_map(Map.get(resp, :provider_meta, %{}))
    }

    entry_data =
      if is_integer(duration_ms) and duration_ms >= 0,
        do: Map.put(entry_data, "duration_ms", duration_ms),
        else: entry_data

    entry_data =
      case Map.get(resp, :reasoning_details) do
        [_ | _] = details ->
          Map.put(entry_data, "reasoning_details", Schema.to_json_map(details))

        _ ->
          entry_data
      end

    entry_data = maybe_put_harness_annotation(entry_data, resp, cid, state)

    entry = State.build_entry(entry_id, cid, "assistant", entry_data, now)
    state = State.record_entry(state, cid, entry_id)

    {next_usage, usage_ops} = Document.accumulate_usage(state.docs[cid]["usage"], usage_map)
    state = State.put_doc(state, cid, "usage", next_usage)

    usage_writes =
      if usage_ops == [],
        do: [],
        else: [{:put_doc, {:conversation, cid, "usage"}, Document.wrap("usage", next_usage)}]

    if tool_calls == [] do
      done_gen =
        Task.complete(gen_task, %{"status" => "done", "answer_entry_id" => entry_id}, now)

      sub_ids = gen_task.checkpoint["submission_ids"] || []
      {sub_writes, state} = Submissions.settle(sub_ids, :done, entry_id, state, now)
      state = State.put_task(state, done_gen)

      promotion = Submissions.promote_queued_compaction(cid, state, now, [entry])

      state =
        case promotion do
          {:ok, _, _, _, next_state} -> next_state
          {:error, _, next_state} -> next_state
          :none -> state
        end

      # The queued compact owns this boundary. Leave every follow-up in the
      # inbox until its marker is committed, including steer inputs.
      {drained_entries, drained_sub_writes, next_sub_ids, inbox_ops, state} =
        if match?({:ok, _, _, _, _}, promotion) do
          {[], [], [], [], state}
        else
          Submissions.drain_inbox(cid, state, now, :all)
        end

      {next_run_writes, next_live, next_effects, state} =
        case promotion do
          {:ok, writes, live, effects, state} ->
            {writes, live, effects, state}

          _ ->
            if drained_entries == [] do
              live = %{}
              {[], live, [], State.put_doc(state, cid, "live", live)}
            else
              {next_gen, live, state} =
                Submissions.start_pending_generation(cid, next_sub_ids, state, now)

              {[{:put_task, next_gen}], live, [{:spawn_generation, cid, next_gen.id}], state}
            end
        end

      all_entries = [entry | drained_entries]

      writes =
        Enum.map(all_entries, &{:append_entry, &1}) ++
          usage_writes ++
          sub_writes ++
          drained_sub_writes ++
          [{:put_task, done_gen}] ++
          case promotion do
            {:error, writes, _} -> writes
            _ -> []
          end ++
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
        raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:ok, resp}}},
        writes: writes,
        conv_events: %{cid => %ConversationEvents{entries: all_entries, doc_ops: doc_ops}},
        effects: next_effects
      }

      {:batch, staged, state}
    else
      case Budget.check_run_budget(gen_task, cid, state, now, check_turns?: false) do
        {:exceeded, failure} ->
          Budget.stage_exceeded_tool_turn(
            %{
              gen_task: gen_task,
              cid: cid,
              resp: resp,
              entry: entry,
              tool_calls: tool_calls,
              usage_writes: usage_writes,
              usage_ops: usage_ops,
              failure: failure
            },
            state,
            now
          )

        :ok ->
          {tool_tasks, live_tools, store} =
            tool_calls
            |> Enum.with_index()
            |> Enum.reduce({[], %{}, state.store}, fn {tc, idx}, {acc_t, acc_lt, acc_store} ->
              {:ok, tid, next_store} = Storage.mint_id(acc_store)
              call_id = tc["id"] || "call_#{tid}"
              name = tc["name"]

              t =
                Task.new(%{
                  id: tid,
                  kind: "tool_call",
                  owner: {:task, gen_task.id},
                  status: "pending",
                  checkpoint: %{
                    "conversation_id" => cid,
                    "assistant_entry_id" => entry_id,
                    "call_id" => call_id,
                    "name" => name,
                    "arguments" => tc["arguments"] || %{},
                    "index" => idx,
                    "phase" => "pending",
                    "replay" => State.tool_replay_string(state.tools, name)
                  },
                  created_at: now
                })

              slot = %{"id" => call_id, "name" => name, "status" => "pending", "output" => ""}

              slot =
                if name == "subagent" and get_in(tc, ["arguments", "mode"]) == "models",
                  do: Map.put(slot, "mode", "models"),
                  else: slot

              {[t | acc_t], Map.put(acc_lt, call_id, slot), next_store}
            end)

          tool_tasks = Enum.reverse(tool_tasks)
          tool_task_ids = Enum.map(tool_tasks, & &1.id)
          state = %{state | store: store}

          waiting_gen =
            Task.start_waiting(gen_task, now, %{
              "phase" => "tools",
              "tool_task_ids" => tool_task_ids
            })

          next_live =
            state.docs[cid]["live"]
            |> Map.delete("generation")
            |> Map.put("tools", live_tools)

          state =
            tool_tasks
            |> Enum.reduce(state, &State.put_task(&2, &1))
            |> State.put_task(waiting_gen)
            |> State.put_doc(cid, "live", next_live)

          spawn_effects = Tools.next_tool_spawn_effects(cid, tool_task_ids, state)

          writes =
            [{:append_entry, entry}] ++
              usage_writes ++
              [{:put_task, waiting_gen}] ++
              Enum.map(tool_tasks, &{:put_task, &1}) ++
              [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

          doc_ops =
            %{"live" => [["replace", next_live]]}
            |> maybe_put_non_empty_ops("usage", usage_ops)

          staged = %StagedBatch{
            raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:ok, resp}}},
            writes: writes,
            conv_events: %{cid => %ConversationEvents{entries: [entry], doc_ops: doc_ops}},
            effects: spawn_effects
          }

          {:batch, staged, state}
      end
    end
  end

  defp stage_generation_cancelled(gen_task, cid, _partial, state, now) do
    {writes, state, effects} = abort_generation_run(gen_task, cid, "aborted", state, now)
    next_live = state.docs[cid]["live"]

    appended =
      Enum.flat_map(writes, fn
        {:append_entry, e} -> [e]
        _ -> []
      end)

    staged = %StagedBatch{
      raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:cancelled, %{}}}},
      writes: writes,
      conv_events: %{
        cid => %ConversationEvents{
          entries: appended,
          doc_ops: %{"live" => [["replace", next_live]]}
        }
      },
      effects: effects
    }

    {:batch, staged, state}
  end

  defp stage_generation_error(gen_task, cid, err, state, now) do
    retryable = Map.get(err, :retryable, false) == true
    retry_count = (gen_task.checkpoint["retry_count"] || 0) + 1

    cond do
      Retry.valid_wait_error?(err) ->
        {writes, next_live, effects, state} =
          Retry.schedule_inference_wait(
            %{task: gen_task, cid: cid, live: state.docs[cid]["live"], error: err},
            state,
            now
          )

        staged = %StagedBatch{
          raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:error, err}}},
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
            %{
              task: gen_task,
              cid: cid,
              live: state.docs[cid]["live"],
              retry_count: retry_count,
              error: err
            },
            state,
            now
          )

        staged = %StagedBatch{
          raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:error, err}}},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          },
          effects: [{:arm_wake_timer, gen_task.id, delay_ms}]
        }

        {:batch, staged, state}

      true ->
        failure = Retry.inference_failure(err, gen_task, state)
        reason = Map.get(err, :code) || "model_error"

        done_task =
          Task.complete(
            gen_task,
            %{"status" => "unanswered", "reason" => to_string(reason)},
            now
          )

        sub_ids = gen_task.checkpoint["submission_ids"] || []

        {sub_writes, state} =
          Submissions.settle(sub_ids, :unanswered, "model_error", state, now)

        state = State.put_task(state, done_task)
        promotion = Submissions.promote_queued_compaction(cid, state, now)

        {promotion_writes, next_live, effects, state} =
          case promotion do
            {:ok, writes, live, effects, state} ->
              {writes, live, effects, state}

            {:error, writes, state} ->
              live = %{"run_failure" => Map.put(failure, "reason", "model_error")}
              {writes, live, [], State.put_doc(state, cid, "live", live)}

            :none ->
              live = %{"run_failure" => Map.put(failure, "reason", "model_error")}
              {[], live, [], State.put_doc(state, cid, "live", live)}
          end

        staged = %StagedBatch{
          raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:error, err}}},
          writes:
            [{:put_task, done_task}] ++
              sub_writes ++
              promotion_writes ++
              [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}],
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          },
          effects: effects
        }

        {:batch, staged, state}
    end
  end

  defp maybe_put_harness_annotation(
         entry_data,
         %{precomputed_harness_annotation: precomputed},
         _cid,
         _state
       ) do
    case precomputed do
      {:ok, annotation} -> Map.put(entry_data, "harness_annotation", annotation)
      :ignore -> entry_data
    end
  end

  defp maybe_put_harness_annotation(entry_data, resp, cid, state) do
    harness_id = Map.get(state, :harness_id) || "coding"
    daemon_opts = Map.get(state, :daemon_opts) || []

    case H.Harness.resolve(harness_id, daemon_opts) do
      {:ok, harness_mod} ->
        scope = %{
          session_id: state.session_id,
          conversation_id: cid,
          model: get_in(state.docs, [cid, "agent", "model"]),
          finish_reason: to_string(Map.get(resp, :finish_reason) || "stop")
        }

        case H.Harness.safe_project_response(harness_mod, resp, scope) do
          {:ok, annotation} -> Map.put(entry_data, "harness_annotation", annotation)
          :ignore -> entry_data
        end

      {:error, :unknown_harness} ->
        entry_data
    end
  end

  defp maybe_prepend_block(acc, type, value) when is_binary(value) and value != "",
    do: [%{"type" => type, "text" => value} | acc]

  defp maybe_prepend_block(acc, _type, _value), do: acc

  defp maybe_put_non_empty_ops(map, _key, []), do: map
  defp maybe_put_non_empty_ops(map, key, ops), do: Map.put(map, key, ops)
end
