defmodule H.Session.Server.Tools do
  @moduledoc """
  Tool worker spawning, argument validation, mutating workspace lease handling,
  sequential tool-round advancement, and interrupted/aborted tool settlement
  for `H.Session.Server`.
  """

  alias H.{Document, ExecutionEnv, Storage, Task, Tool}
  alias H.Session.{CodeMode, LiveOutput, Signals, Subagents}

  alias H.Session.Server.{
    ConversationEvents,
    Generation,
    StagedBatch,
    State,
    Stream,
    Submissions,
    Worker,
    WorkspaceWait
  }

  @doc """
  Computes the next `{:spawn_tool, cid, tid}` effects for a generation's tool round.

  Regular worker tools execute sequentially one at a time, whereas
  pending `"subagent"` tool calls dispatch and park concurrently without holding
  `Task.Supervisor` workers. While parked `"subagent"` calls remain `"waiting"`,
  any subsequent non-subagent tool calls in the same assistant turn can still advance.
  """
  def next_tool_spawn_effects(cid, child_ids, state) when is_list(child_ids) do
    children =
      child_ids
      |> Enum.map(&Map.get(state.tasks, &1))
      |> Enum.reject(&is_nil/1)

    non_subagent_active? =
      Enum.any?(children, fn t ->
        t.status in ["running", "waiting"] and t.checkpoint["name"] != "subagent"
      end)

    if non_subagent_active? do
      []
    else
      pending_subagents =
        Enum.filter(children, &(&1.status == "pending" and &1.checkpoint["name"] == "subagent"))

      first_pending_other =
        Enum.find(children, &(&1.status == "pending" and &1.checkpoint["name"] != "subagent"))

      Enum.map(pending_subagents, &{:spawn_tool, cid, &1.id}) ++
        if(first_pending_other, do: [{:spawn_tool, cid, first_pending_other.id}], else: [])
    end
  end

  def spawn_worker(cid, tool_task_id, state, apply_effects_fn) do
    case Map.get(state.tasks, tool_task_id) do
      %{status: "pending"} = tool_task ->
        if get_in(state.workspace_waits, [cid, :task_id]) == tool_task_id do
          state
        else
          prepare_worker(cid, tool_task, state, apply_effects_fn)
        end

      _ ->
        state
    end
  end

  defp prepare_worker(cid, task, state, apply_effects_fn) do
    name = task.checkpoint["name"]
    args = task.checkpoint["arguments"] || %{}
    tool = if Tool.selected?(name, state.docs[cid]["agent"]["tools"]), do: state.tools[name]

    with :ok <- CodeMode.admission_error(task, state, cid),
         {:ok, args} <- validate_tool(tool, name, args) do
      cond do
        requires_approval?(tool, name, task, state.docs[cid]["agent"]) ->
          park_for_approval(cid, task, tool, name, args, state, apply_effects_fn)

        tool == H.Tools.Subagent ->
          Subagents.spawn_or_dispatch(cid, task, args, state, apply_effects_fn)

        tool == H.Tools.WaitSignal ->
          Signals.dispatch_wait_signal(cid, task, args, state, apply_effects_fn)

        true ->
          with {:ok, env, task} <- bind_tool_cwd(tool, args, task, state),
               {:ok, state} <- maybe_acquire_tool_lease(tool, cid, task, env, state) do
            start_worker(cid, task, tool, args, env, state)
          else
            {:waiting, state} ->
              state

            {:error, diagnostic, message} ->
              commit_immediate_error(cid, task, message, diagnostic, state, apply_effects_fn)
          end
      end
    else
      {:error, diagnostic, message} ->
        commit_immediate_error(cid, task, message, diagnostic, state, apply_effects_fn)
    end
  end

  defp validate_tool(nil, name, _args),
    do: {:error, "unknown_tool", "Tool not available: #{name}"}

  defp validate_tool(tool, name, args) do
    case Tool.validate_args(tool, args) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        {:error, "invalid_arguments", "Invalid arguments for #{name}: #{reason}"}
    end
  end

  defp bind_tool_cwd(tool, args, task, state) do
    env = state.execution_env
    coding_tool? = tool in [H.Tools.Bash, H.Tools.Edit, H.Tools.Read, H.Tools.Write]
    pinned = task.checkpoint["exec_cwd"]

    if coding_tool? or tool.mutating?() do
      cwd = pinned || if(coding_tool?, do: args["cwd"]) || ExecutionEnv.cwd(env)

      case ExecutionEnv.bind_canonical_cwd(env, cwd, exact: is_binary(pinned)) do
        {:ok, bound} ->
          {:ok, bound, put_in(task.checkpoint["exec_cwd"], ExecutionEnv.cwd(bound))}

        {:error, reason} ->
          {:error, "invalid_cwd",
           "Cannot use working directory #{inspect(cwd)}: #{inspect(reason)}"}
      end
    else
      {:ok, env, task}
    end
  end

  defp start_worker(cid, tool_task, tool_mod, validated_args, env, state) do
    now = System.system_time(:millisecond)
    tool_task_id = tool_task.id
    call_id = tool_task.checkpoint["call_id"]
    name = tool_task.checkpoint["name"]

    {:ok, attempt_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    validated_args = CodeMode.worker_arguments(tool_task, validated_args)

    running_task =
      Task.start_running(tool_task, attempt_id, now, %{
        "phase" => "execute",
        "replay" => Atom.to_string(tool_mod.replay())
      })

    live = State.put_tool_status(state.docs[cid]["live"], call_id, "running")

    state =
      state
      |> State.put_task(running_task)
      |> State.put_doc(cid, "live", live)

    case Storage.commit(state.store, [
           [
             {:put_task, running_task},
             {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
           ]
         ]) do
      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        state = State.release_lease(cid, state)
        %{state | storage_failed: true}

      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}

        state =
          Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
            "live" => [["replace", live]]
          })

        server_pid = self()
        inc = state.incarnation
        sid = state.session_id

        output_preview =
          LiveOutput.limit(fn chunk ->
            send(
              server_pid,
              {:tool_output, inc, tool_task_id, attempt_id, cid, call_id, chunk}
            )
          end)

        abort_ref = if name == "bash", do: make_ref()

        tool_ctx =
          %{
            abort_ref: abort_ref,
            env: env,
            session_id: sid,
            conversation_id: cid,
            task_id: tool_task_id,
            scan_entries: fn q ->
              H.Session.Server.scan_entries(server_pid, cid, q)
            end,
            on_output: fn chunk, _total -> output_preview.(chunk) end
          }
          |> Map.merge(CodeMode.worker_context(tool_task, state, cid))

        worker_spec = %{
          server_pid: server_pid,
          inc: inc,
          tool_task_id: tool_task_id,
          attempt_id: attempt_id,
          abort_ref: abort_ref,
          tool_mod: tool_mod,
          validated_args: validated_args,
          tool_ctx: tool_ctx
        }

        {:ok, worker_pid} =
          Elixir.Task.Supervisor.start_child(
            state.task_sup,
            __MODULE__,
            :run_tool_worker,
            [%H.Credentials.Redacted{value: worker_spec}]
          )

        ref = Process.monitor(worker_pid)
        tool_timeout_ms = resolve_tool_timeout_ms(tool_mod, validated_args)

        worker_info = %Worker{
          abort_ref: abort_ref,
          task_id: tool_task_id,
          conv_id: cid,
          kind: :tool_call,
          pid: worker_pid,
          monitor_ref: ref,
          started_at: now,
          deadline_mono_ms: System.monotonic_time(:millisecond) + tool_timeout_ms
        }

        %{state | workers: Map.put(state.workers, attempt_id, worker_info)}
    end
  end

  @doc false
  def run_tool_worker(%H.Credentials.Redacted{value: spec}),
    do: run_tool_worker(spec)

  def run_tool_worker(%{
        server_pid: server_pid,
        inc: inc,
        tool_task_id: tool_task_id,
        attempt_id: attempt_id,
        abort_ref: abort_ref,
        tool_mod: tool_mod,
        validated_args: validated_args,
        tool_ctx: tool_ctx
      }) do
    Process.flag(:sensitive, true)
    if abort_ref, do: Process.flag(:trap_exit, true)
    t0 = System.monotonic_time(:millisecond)
    res = tool_mod.execute(validated_args, tool_ctx)
    dur = max(0, System.monotonic_time(:millisecond) - t0)
    send(server_pid, {:worker_done, inc, tool_task_id, attempt_id, {:tool_result, dur, res}})
  end

  def stage_done(tid, attempt_id, {:tool_result, duration_ms, tool_res}, state) do
    {worker, workers} = Map.pop(state.workers, attempt_id)
    if worker, do: Process.demonitor(worker.monitor_ref, [:flush])
    state = %{state | workers: workers}

    case Map.get(state.tasks, tid) do
      nil ->
        {:skip, state}

      %{status: "terminal"} ->
        {:skip, state}

      tool_task ->
        if CodeMode.plan_output?(tool_task, tool_res) do
          {:ok, out} = tool_res
          CodeMode.stage_plan(tool_task, out.details["code_value"], state)
        else
          stage_tool_result(tool_task, duration_ms, tool_res, state)
        end
    end
  end

  defp stage_tool_result(tool_task, duration_ms, tool_res, state) do
    now = System.system_time(:millisecond)
    cid = tool_task.checkpoint["conversation_id"]
    call_id = tool_task.checkpoint["call_id"]
    name = tool_task.checkpoint["name"]

    eph = Map.get(state.ephemeral, cid)
    live = Stream.merge_ephemeral_into_live(state.docs[cid]["live"], eph)
    state = Stream.clear_ephemeral_for_conv(state, cid)

    {_result, out_map} = tool_res
    out_map = H.CodeMode.ExecutionView.attach(out_map, tool_task, state.tasks)

    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    is_error = Map.get(out_map, :is_error, false) == true

    details =
      out_map |> Map.get(:details, %{}) |> State.stringify_json() |> put_result_cwd(tool_task)

    entry_data = %{
      "tool_call_id" => call_id,
      "name" => name,
      "content" => State.stringify_json(Map.get(out_map, :content, [])),
      "details" => details,
      "is_error" => is_error,
      "diagnostic" => Map.get(out_map, :diagnostic),
      "duration_ms" => duration_ms
    }

    entry =
      State.build_entry(
        entry_id,
        cid,
        CodeMode.result_kind(tool_task),
        CodeMode.entry_data(tool_task, entry_data, state.tasks),
        now
      )

    state = State.record_entry(state, cid, entry_id)

    done_task =
      Task.complete(
        tool_task,
        %{"entry_id" => entry_id, "is_error" => entry_data["is_error"]},
        now
      )

    live = State.put_tool_status(live, call_id, "done")
    state = state |> State.put_task(done_task) |> State.put_doc(cid, "live", live)

    stage_after_tool_settled(cid, done_task, entry, live, state, now, [{:release_lease, cid}])
  end

  def stage_after_tool_settled(
        cid,
        %{checkpoint: %{"code_parent_id" => _}} = task,
        entry,
        _live,
        state,
        now,
        effects
      ) do
    CodeMode.stage_child_settled(cid, task, entry, state, now, effects)
  end

  def stage_after_tool_settled(cid, done_tool_task, entry, live, state, now, base_effects) do
    {:task, gen_task_id} = done_tool_task.owner
    gen_task = Map.fetch!(state.tasks, gen_task_id)
    child_ids = gen_task.checkpoint["tool_task_ids"] || []

    children =
      child_ids
      |> Enum.map(&Map.get(state.tasks, &1))
      |> Enum.reject(&is_nil/1)

    next_spawn_effects = next_tool_spawn_effects(cid, child_ids, state)
    all_terminal? = Enum.all?(children, &(&1.status == "terminal"))

    cond do
      next_spawn_effects != [] ->
        writes = [
          {:append_entry, entry},
          {:put_task, done_tool_task},
          {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
        ]

        staged = %StagedBatch{
          raw_item: {:worker_done, done_tool_task.id, :none, :settled},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{
              entries: [entry],
              doc_ops: %{"live" => [["replace", live]]}
            }
          },
          effects: base_effects ++ next_spawn_effects
        }

        {:batch, staged, state}

      not all_terminal? ->
        writes = [
          {:append_entry, entry},
          {:put_task, done_tool_task},
          {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
        ]

        staged = %StagedBatch{
          raw_item: {:worker_done, done_tool_task.id, :none, :settled},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{
              entries: [entry],
              doc_ops: %{"live" => [["replace", live]]}
            }
          },
          effects: base_effects
        }

        {:batch, staged, state}

      true ->
        {round_writes, state, round_effects} =
          finish_tool_round_stage(gen_task, state, now, entry: entry)

        next_live = state.docs[cid]["live"]

        appended =
          [entry] ++
            Enum.flat_map(round_writes, fn
              {:append_entry, e} -> [e]
              _ -> []
            end)

        inbox_ops =
          Enum.flat_map(round_writes, fn
            {:put_doc, {:conversation, ^cid, "inbox"}, _} ->
              [["replace", state.docs[cid]["inbox"]]]

            _ ->
              []
          end)

        doc_ops =
          if inbox_ops == [] do
            %{"live" => [["replace", next_live]]}
          else
            %{"live" => [["replace", next_live]], "inbox" => inbox_ops}
          end

        writes = [{:append_entry, entry}, {:put_task, done_tool_task}] ++ round_writes

        staged = %StagedBatch{
          raw_item: {:worker_done, done_tool_task.id, :none, :settled},
          writes: writes,
          conv_events: %{cid => %ConversationEvents{entries: appended, doc_ops: doc_ops}},
          effects: base_effects ++ round_effects
        }

        {:batch, staged, state}
    end
  end

  def finish_tool_round_stage(gen_task, state, now, opts \\ []) do
    cid = gen_task.checkpoint["conversation_id"]

    case Generation.check_run_budget(gen_task, cid, state, now) do
      {:exceeded, failure} ->
        done_gen =
          Task.complete(
            gen_task,
            %{"status" => "unanswered", "reason" => "budget_exceeded"},
            now
          )

        sub_ids = gen_task.checkpoint["submission_ids"] || []

        {sub_writes, state} =
          Submissions.settle(sub_ids, :unanswered, "budget_exceeded", state, now)

        next_live =
          (state.docs[cid]["live"] || %{})
          |> Map.delete("run")
          |> Map.delete("generation")
          |> Map.delete("tools")
          |> Map.delete("approvals")
          |> Map.delete("workspace_wait")
          |> Map.put("run_failure", failure)

        state = State.put_task(state, done_gen)

        {promotion_writes, next_live, effects, state} =
          case Submissions.promote_queued_compaction(cid, state, now) do
            {:ok, writes, live, effects, state} -> {writes, live, effects, state}
            {:error, writes, state} -> {writes, next_live, [], state}
            :none -> {[], next_live, [], state}
          end

        state = State.put_doc(state, cid, "live", next_live)

        writes =
          [{:put_task, done_gen}] ++
            sub_writes ++
            promotion_writes ++
            [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

        {writes, state, effects}

      :ok ->
        turns = gen_task.checkpoint["turns"] || 1

        {steer_entries, steer_sub_writes, steer_sub_ids, inbox_ops, state} =
          Submissions.drain_inbox(cid, state, now, "steer")

        next_turns = turns + 1
        existing_sub_ids = gen_task.checkpoint["submission_ids"] || []

        next_gen = %{
          gen_task
          | status: "pending",
            restarts: 0,
            checkpoint:
              gen_task.checkpoint
              |> Map.merge(%{
                "turns" => next_turns,
                "retry_count" => 0,
                "phase" => "stream",
                "submission_ids" => existing_sub_ids ++ steer_sub_ids
              })
              |> Map.delete("tool_task_ids")
              |> Map.delete("dispatch_policy")
              |> Map.delete("retry")
              |> Map.delete("wait"),
            updated_at: now
        }

        next_live = Submissions.initial_generation_live(next_gen.id, next_turns)

        state =
          state
          |> State.put_task(next_gen)
          |> State.put_doc(cid, "live", next_live)

        writes =
          Enum.map(steer_entries, &{:append_entry, &1}) ++
            steer_sub_writes ++
            [
              {:put_task, next_gen},
              {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
            ] ++
            if(inbox_ops == [],
              do: [],
              else: [
                {:put_doc, {:conversation, cid, "inbox"},
                 Document.wrap("inbox", state.docs[cid]["inbox"])}
              ]
            )

        _ = opts
        {writes, state, [{:spawn_generation, cid, next_gen.id}]}
    end
  end

  def recover_unclean_tool_call(tool_task, state, now) do
    cp = tool_task.checkpoint
    cid = cp["conversation_id"]
    call_id = cp["call_id"]
    name = cp["name"]

    if cp["replay"] == "safe" and State.tool_replay_string(state.tools, name) == "safe" do
      pending_task = %{tool_task | status: "pending", updated_at: now}
      live = State.put_tool_status(state.docs[cid]["live"], call_id, "pending")

      state =
        state
        |> State.put_task(pending_task)
        |> State.put_doc(cid, "live", live)

      {
        [
          {:put_task, pending_task},
          {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
        ],
        state
      }
    else
      partial_output = get_in(state.docs[cid]["live"], ["tools", call_id, "output"]) || ""
      {:ok, entry_id, store} = Storage.mint_id(state.store)
      state = %{state | store: store}

      entry_data = %{
        "tool_call_id" => call_id,
        "name" => name,
        "content" => [
          %{"type" => "text", "text" => interrupted_tool_message(name, partial_output)}
        ],
        "details" =>
          put_result_cwd(%{"interrupted" => true, "partial_output" => partial_output}, tool_task),
        "is_error" => true,
        "diagnostic" => "interrupted"
      }

      entry =
        State.build_entry(
          entry_id,
          cid,
          CodeMode.result_kind(tool_task),
          CodeMode.entry_data(tool_task, entry_data, state.tasks),
          now
        )

      state = State.record_entry(state, cid, entry_id)

      done_task =
        Task.complete(
          tool_task,
          %{"entry_id" => entry_id, "is_error" => true, "diagnostic" => "interrupted"},
          now
        )

      live = State.put_tool_status(state.docs[cid]["live"], call_id, "done")

      state =
        state
        |> State.put_task(done_task)
        |> State.put_doc(cid, "live", live)

      {
        [
          {:append_entry, entry},
          {:put_task, done_task},
          {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
        ],
        state
      }
    end
  end

  def abort_child_tools(child_ids, cid, live, reason, state, now) do
    child_ids =
      Enum.flat_map(child_ids, fn id -> CodeMode.descendants(state.tasks[id], state) ++ [id] end)
      |> Enum.uniq()

    {writes_chunks_rev, state, kill_chunks_rev} =
      Enum.reduce(child_ids, {[], state, []}, fn tid, {acc_w, acc_s, acc_k} ->
        case Map.get(acc_s.tasks, tid) do
          nil ->
            {acc_w, acc_s, acc_k}

          %{status: "terminal"} ->
            {acc_w, acc_s, acc_k}

          tool_task ->
            call_id = tool_task.checkpoint["call_id"]
            name = tool_task.checkpoint["name"]
            partial_out = get_in(live, ["tools", call_id, "output"]) || ""

            {:ok, entry_id, store} = Storage.mint_id(acc_s.store)
            acc_s = %{acc_s | store: store}

            entry_data = %{
              "tool_call_id" => call_id,
              "name" => name,
              "content" => [
                %{"type" => "text", "text" => aborted_tool_message(name, partial_out)}
              ],
              "details" =>
                put_result_cwd(%{"aborted" => true, "partial_output" => partial_out}, tool_task),
              "is_error" => true,
              "diagnostic" => "aborted"
            }

            entry =
              State.build_entry(
                entry_id,
                cid,
                CodeMode.result_kind(tool_task),
                CodeMode.entry_data(tool_task, entry_data, acc_s.tasks),
                now
              )

            acc_s = State.record_entry(acc_s, cid, entry_id)
            aborted_tool = Task.abort(tool_task, reason, now)
            acc_s = State.put_task(acc_s, aborted_tool)

            {acc_s, subagent_effects} =
              case tool_task.memos do
                %{"child_session_id" => child_sid, "mode" => mode} = memos
                when is_binary(child_sid) and mode in ["wait", "await"] ->
                  child_cid = memos["child_conversation_id"] || 1
                  child_req_id = memos["child_request_id"]

                  acc_s =
                    if is_binary(child_req_id),
                      do: Subagents.remove_watch(acc_s, child_sid, child_req_id, tid),
                      else: acc_s

                  unwatch_eff =
                    if is_binary(child_req_id),
                      do: [{:unwatch_subagent, child_sid, child_req_id}],
                      else: []

                  {acc_s,
                   unwatch_eff ++ [{:abort_subagent, child_sid, child_cid, "parent_aborted"}]}

                _ ->
                  {acc_s, []}
              end

            waiting_workspace? = get_in(acc_s.workspace_waits, [cid, :task_id]) == tid
            held_lease? = tool_task.status == "running" and Map.has_key?(acc_s.held_leases, cid)

            next_live =
              acc_s.docs[cid]["live"]
              |> State.put_tool_status(call_id, "done")
              |> clear_approval_entry(tid)
              |> maybe_drop_workspace_wait(waiting_workspace?)

            acc_s = State.put_doc(acc_s, cid, "live", next_live)

            kill_eff =
              State.worker_kill_effects(acc_s, tid) ++
                subagent_effects ++
                [{:cancel_wake_timer, tid}] ++
                if(waiting_workspace? or held_lease?, do: [{:release_lease, cid}], else: [])

            {[[{:append_entry, entry}, {:put_task, aborted_tool}] | acc_w], acc_s,
             [kill_eff | acc_k]}
        end
      end)

    {
      writes_chunks_rev |> Enum.reverse() |> List.flatten(),
      state,
      kill_chunks_rev |> Enum.reverse() |> List.flatten()
    }
  end

  @doc """
  Aborts a single active `tool_call` task (including running workers, parked
  approvals, workspace waits, wait_signal timers, or parked subagents) without
  aborting sibling tools unless all sibling tools are now terminal.
  """
  def stage_abort_single_tool(tool_task, cid, reason, state, now) do
    {child_writes, state, child_effects} =
      abort_child_tools(
        CodeMode.descendants(tool_task, state),
        cid,
        state.docs[cid]["live"],
        reason,
        state,
        now
      )

    call_id = tool_task.checkpoint["call_id"]
    name = tool_task.checkpoint["name"]
    eph = Map.get(state.ephemeral, cid)
    live = Stream.merge_ephemeral_into_live(state.docs[cid]["live"], eph)
    state = Stream.clear_ephemeral_for_conv(state, cid)
    partial_out = get_in(live, ["tools", call_id, "output"]) || ""

    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    entry_data = %{
      "tool_call_id" => call_id,
      "name" => name,
      "content" => [%{"type" => "text", "text" => aborted_tool_message(name, partial_out)}],
      "details" =>
        put_result_cwd(
          %{"aborted" => true, "abort_reason" => reason, "partial_output" => partial_out},
          tool_task
        ),
      "is_error" => true,
      "diagnostic" => "aborted"
    }

    entry =
      State.build_entry(
        entry_id,
        cid,
        CodeMode.result_kind(tool_task),
        CodeMode.entry_data(tool_task, entry_data, state.tasks),
        now
      )

    state = State.record_entry(state, cid, entry_id)
    aborted_tool = Task.abort(tool_task, reason, now)
    state = State.put_task(state, aborted_tool)

    {state, subagent_effects} =
      case tool_task.memos do
        %{"child_session_id" => child_sid, "mode" => mode} = memos
        when is_binary(child_sid) and mode in ["wait", "await"] ->
          child_cid = memos["child_conversation_id"] || 1
          child_req_id = memos["child_request_id"]

          next_s =
            if is_binary(child_req_id),
              do: Subagents.remove_watch(state, child_sid, child_req_id, tool_task.id),
              else: state

          unwatch_eff =
            if is_binary(child_req_id),
              do: [{:unwatch_subagent, child_sid, child_req_id}],
              else: []

          {next_s, unwatch_eff ++ [{:abort_subagent, child_sid, child_cid, "parent_aborted"}]}

        _ ->
          {state, []}
      end

    was_waiting_workspace? = get_in(state.workspace_waits, [cid, :task_id]) == tool_task.id
    had_held_lease? = Map.has_key?(state.held_leases, cid) and tool_task.status == "running"

    live =
      live
      |> State.put_tool_status(call_id, "done")
      |> clear_approval_entry(tool_task.id)
      |> maybe_drop_workspace_wait(was_waiting_workspace?)

    state = State.put_doc(state, cid, "live", live)

    base_effects =
      State.worker_kill_effects(state, tool_task.id) ++
        subagent_effects ++
        [{:cancel_wake_timer, tool_task.id}] ++
        if(was_waiting_workspace? or had_held_lease?, do: [{:release_lease, cid}], else: [])

    {:batch, staged, state} =
      stage_after_tool_settled(cid, aborted_tool, entry, live, state, now, base_effects)

    child_entries =
      Enum.flat_map(child_writes, fn
        {:append_entry, e} -> [e]
        _ -> []
      end)

    event = %{staged.conv_events[cid] | entries: child_entries ++ staged.conv_events[cid].entries}
    {child_writes ++ staged.writes, event, child_effects ++ staged.effects, state}
  end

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

  def approval_required?(tool_mod, name, task, agent_doc) do
    requires_approval?(tool_mod, name, task, agent_doc)
  end

  def unsafe_running_tool?(task),
    do: task.kind == "tool_call" and task.checkpoint["replay"] != "safe"

  # Internal helpers

  defp resolve_tool_timeout_ms(tool_mod, validated_args) do
    case validated_args["timeout_ms"] do
      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        if Code.ensure_loaded?(tool_mod) and function_exported?(tool_mod, :default_timeout_ms, 0) do
          case tool_mod.default_timeout_ms() do
            ms when is_integer(ms) and ms > 0 -> ms
            _ -> 120_000
          end
        else
          120_000
        end
    end
  end

  defp put_result_cwd(details, task) do
    case task.checkpoint["exec_cwd"] do
      nil -> details
      cwd -> Map.put(details, "cwd", cwd)
    end
  end

  defp maybe_acquire_tool_lease(tool_mod, cid, task, env, state) do
    if tool_mod.mutating?() do
      WorkspaceWait.acquire(cid, task, {state.env_id, ExecutionEnv.cwd(env)}, state)
    else
      {:ok, state}
    end
  end

  defp commit_immediate_error(cid, tool_task, message, diagnostic, state, apply_effects_fn) do
    call_id = tool_task.checkpoint["call_id"]
    name = tool_task.checkpoint["name"]
    now = System.system_time(:millisecond)
    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    entry_data = %{
      "tool_call_id" => call_id,
      "name" => name,
      "content" => [%{"type" => "text", "text" => message}],
      "details" => %{"diagnostic" => diagnostic},
      "is_error" => true,
      "diagnostic" => diagnostic
    }

    entry =
      State.build_entry(
        entry_id,
        cid,
        CodeMode.result_kind(tool_task),
        CodeMode.entry_data(tool_task, entry_data, state.tasks),
        now
      )

    state = State.record_entry(state, cid, entry_id)

    done_task =
      Task.complete(
        tool_task,
        %{"entry_id" => entry_id, "is_error" => true, "diagnostic" => diagnostic},
        now
      )

    live =
      state.docs[cid]["live"]
      |> Map.delete("workspace_wait")
      |> State.put_tool_status(call_id, "done")

    state = state |> State.put_task(done_task) |> State.put_doc(cid, "live", live)

    {:batch, staged, state} =
      stage_after_tool_settled(cid, done_task, entry, live, state, now, [{:release_lease, cid}])

    case Storage.commit(state.store, [staged.writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state =
          Stream.apply_committed_batches([staged], [batch_seq], %{state | store: committed_store})

        apply_effects_fn.(staged.effects, state)

      {:error, reason} ->
        send(self(), {:stop_storage_failed, reason})
        %{state | storage_failed: true}
    end
  end

  defp interrupted_tool_message(name, "") do
    "Tool '#{name}' was interrupted by daemon crash before completing; it was not re-executed because replay is unsafe."
  end

  defp interrupted_tool_message(name, partial) do
    "Tool '#{name}' was interrupted by daemon crash before completing (not re-executed).\n\nPartial output:\n#{partial}"
  end

  defp aborted_tool_message(name, "") do
    "Tool '#{name}' was aborted."
  end

  defp aborted_tool_message(name, partial) do
    "Tool '#{name}' was aborted.\n\nPartial output:\n#{partial}"
  end

  defp requires_approval?(tool_mod, name, task, agent_doc) do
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

  defp park_for_approval(cid, tool_task, _tool_mod, name, validated_args, state, apply_effects_fn) do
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
      "arguments" => State.stringify_json(validated_args),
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

  defp maybe_drop_workspace_wait(live, true), do: Map.delete(live, "workspace_wait")
  defp maybe_drop_workspace_wait(live, false), do: live
end
