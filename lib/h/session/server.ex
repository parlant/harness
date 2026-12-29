defmodule H.Session.Server do
  @moduledoc """
  Single mutation authority and durable coordinator for one `H` session.

  Never blocks on LLM calls, tool execution, or slow SSE consumers. Groups
  ready mailbox mutations via drain-batch commits (`H.Storage.commit/2`),
  fences effect workers by `{incarnation, task_id, attempt_id}`, and broadcasts
  single-encoded `ProcBin` commit and ephemeral frames via `H.PubSub`.
  """

  use GenServer

  require Logger

  alias H.{Document, Storage}
  alias H.Session.{ContextSummary, Signals, Subagents, UserShell}

  alias H.Session.Server.{
    Commands,
    Generation,
    Recovery,
    State,
    Stream,
    Submissions,
    Tools,
    WorkspaceWait
  }

  @max_drain 31
  @idle_timeout_ms :timer.minutes(5)

  # Client API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @spec get_detail(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def get_detail(server) do
    GenServer.call(server, :get_detail)
  end

  @spec get_tree(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def get_tree(server) do
    GenServer.call(server, :get_tree)
  end

  @spec get_conversation_model(GenServer.server(), pos_integer()) ::
          {:ok, nil | String.t()} | {:error, term()}
  def get_conversation_model(server, cid \\ 1) when is_integer(cid) do
    GenServer.call(server, {:get_conversation_model, cid})
  end

  @spec get_seq(GenServer.server()) :: {:ok, non_neg_integer()}
  def get_seq(server) do
    GenServer.call(server, :get_seq)
  end

  @spec scan_entries(GenServer.server(), pos_integer(), map()) ::
          {:ok, %{items: [map()], next_cursor: nil | pos_integer()}} | {:error, term()}
  def scan_entries(server, cid, query \\ %{}) when is_integer(cid) and is_map(query) do
    GenServer.call(server, {:scan_entries, cid, query})
  end

  @spec snapshot_or_replay(
          GenServer.server(),
          pos_integer(),
          nil | non_neg_integer(),
          pid() | nil
        ) ::
          {:ok,
           {:snapshot, non_neg_integer(), binary()} | {:replay, [{non_neg_integer(), binary()}]}}
          | {:error, term()}
  def snapshot_or_replay(server, cid, last_event_id, subscriber \\ nil) when is_integer(cid) do
    GenServer.call(server, {:snapshot_or_replay, cid, last_event_id, subscriber})
  end

  @spec get_submission_outcome(GenServer.server(), String.t(), pid() | nil) ::
          {:ok, map()} | {:error, :not_found}
  def get_submission_outcome(server, request_id, watcher \\ nil) when is_binary(request_id) do
    GenServer.call(server, {:get_submission_outcome, request_id, watcher})
  end

  @spec verify_visible_entry(GenServer.server(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, :not_found | :entry_not_visible}
  def verify_visible_entry(server, cid, entry_id)
      when is_integer(cid) and is_integer(entry_id) do
    GenServer.call(server, {:verify_visible_entry, cid, entry_id})
  end

  @spec execute_command(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def execute_command(server, cmd) when is_map(cmd) do
    GenServer.call(server, {:command, cmd}, 30_000)
  end

  @spec deliver_signal(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def deliver_signal(server, params) when is_map(params) do
    GenServer.call(server, {:deliver_signal, params}, 30_000)
  end

  @spec abort_all(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def abort_all(server, reason \\ "stopped") when is_binary(reason) do
    GenServer.call(server, {:abort_all, reason}, 30_000)
  end

  @spec export_branch(GenServer.server(), pos_integer(), nil | pos_integer()) ::
          {:ok, %{entries: [map()], agent: map()}} | {:error, term()}
  def export_branch(server, cid, at_entry_id \\ nil)
      when is_integer(cid) and (is_nil(at_entry_id) or is_integer(at_entry_id)) do
    GenServer.call(server, {:export_branch, cid, at_entry_id}, 30_000)
  end

  @spec seed_entries(GenServer.server(), [map()], pos_integer()) ::
          {:ok, %{seeded: non_neg_integer(), seq: non_neg_integer()}} | {:error, term()}
  def seed_entries(server, entries, cid \\ 1) when is_list(entries) and is_integer(cid) do
    GenServer.call(server, {:seed_entries, cid, entries}, 30_000)
  end

  @spec close(GenServer.server(), term()) :: :ok
  def close(server, reason \\ :shutdown) do
    GenServer.stop(server, reason)
  end

  @doc "Returns `true` when the session coordinator owns no active or queued work."
  @spec idle?(GenServer.server(), timeout()) :: boolean()
  def idle?(server, timeout \\ 5_000) do
    GenServer.call(server, :idle, timeout) == true
  catch
    :exit, {:noproc, _} -> true
    :exit, {:normal, _} -> true
    :exit, {:shutdown, _} -> true
    :exit, {{:shutdown, _}, _} -> true
    :exit, _ -> false
  end

  @doc "Returns `true` when all in-flight worker attempts have settled."
  @spec drained?(GenServer.server(), timeout()) :: boolean()
  def drained?(server, timeout \\ 5_000) do
    GenServer.call(server, :drained, timeout) == true
  catch
    :exit, {:noproc, _} -> true
    :exit, {:normal, _} -> true
    :exit, {:shutdown, _} -> true
    :exit, {{:shutdown, _}, _} -> true
    :exit, _ -> false
  end

  @doc "Returns the number of in-flight worker attempts currently supervised by `server`."
  @spec active_worker_count(GenServer.server(), timeout()) :: non_neg_integer()
  def active_worker_count(server, timeout \\ 2_000) do
    case GenServer.call(server, :active_worker_count, timeout) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  catch
    :exit, _ -> 0
  end

  @doc "Returns the longest remaining deadline (ms) across active workers on `server`."
  @spec max_worker_remaining_ms(GenServer.server(), timeout()) :: non_neg_integer()
  def max_worker_remaining_ms(server, timeout \\ 2_000) do
    case GenServer.call(server, :max_worker_remaining_ms, timeout) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  catch
    :exit, _ -> 0
  end

  @doc "Notifies a live coordinator to cancel retry wake and idle eviction timers during drain."
  @spec enter_drain(pid()) :: :ok
  def enter_drain(pid) when is_pid(pid) do
    send(pid, :enter_drain)
    :ok
  end

  # GenServer callbacks

  @impl true
  def init(opts) do
    # OTP shutdown must pass through terminate/2 to persist the clean-close policy.
    Process.flag(:trap_exit, true)
    session_id = Keyword.fetch!(opts, :session_id)
    storage_mod = Keyword.get(opts, :storage_mod, H.Storage.File)
    storage_opts = Recovery.build_storage_opts(opts, session_id)

    case Storage.open(storage_mod, storage_opts) do
      {:error, reason} ->
        {:stop, {:shutdown, {:storage_failed, reason}}}

      {:ok, store} ->
        case Recovery.init_from_store(store, opts, session_id) do
          {:ok, state, effects} ->
            state =
              state
              |> Map.merge(%{
                idle_timer: nil,
                idle_exit: opts[:idle_exit],
                idle_timeout_ms: idle_timeout(opts, storage_mod)
              })

            # A parked wait may need to start its child under the same runtime
            # supervisor. Do not call it synchronously from the child's init.
            {subagent_effects, local_effects} =
              Enum.split_with(effects, &match?({:resume_subagent, _, _}, &1))

            if subagent_effects != [], do: send(self(), {:resume_subagents, subagent_effects})
            state = apply_effects_list(local_effects, state)
            State.report_catalog_active(state)
            {:ok, update_idle_timer(state)}

          {:error, reason} ->
            Storage.close(store)
            {:stop, {:shutdown, {:storage_failed, reason}}}
        end
    end
  end

  @impl true
  def handle_call(probe, from, state)
      when probe in [:idle, :drained, :active_worker_count, :max_worker_remaining_ms],
      do: dispatch_call(probe, from, state)

  def handle_call(request, from, state) do
    case dispatch_call(request, from, cancel_idle_timer(state)) do
      {:reply, reply, next_state} -> {:reply, reply, update_idle_timer(next_state)}
      result -> result
    end
  end

  defp dispatch_call(:get_detail, _from, state) do
    detail = %{
      session_meta: state.session_meta,
      seq: state.idle_resume_seq || state.seq,
      cwd_exists: State.cwd_available?(state),
      conversations: state.conversations |> Map.values() |> Enum.sort_by(& &1.id),
      tasks: state.tasks |> Map.values() |> Enum.sort_by(& &1.id)
    }

    {:reply, {:ok, detail}, state}
  end

  defp dispatch_call(:get_tree, _from, state) do
    case Storage.list_entries(state.store) do
      {:ok, entries, next_store} ->
        {conversations, nodes, truncated} =
          H.Session.Tree.build_native(state.conversations, entries)

        tree = %{
          session_meta: state.session_meta,
          cwd_exists: State.cwd_available?(state),
          conversations: conversations,
          nodes: nodes,
          truncated: truncated
        }

        {:reply, {:ok, tree}, %{state | store: next_store}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_call(:idle, _from, state), do: {:reply, not State.session_active?(state), state}

  defp dispatch_call(:drained, _from, state), do: {:reply, map_size(state.workers) == 0, state}

  defp dispatch_call(:active_worker_count, _from, state),
    do: {:reply, map_size(state.workers), state}

  defp dispatch_call(:max_worker_remaining_ms, _from, state) do
    now_mono = System.monotonic_time(:millisecond)

    remaining =
      state.workers
      |> Map.values()
      |> Enum.reduce(0, fn worker, acc ->
        case Map.get(worker, :deadline_mono_ms) do
          deadline when is_integer(deadline) -> max(acc, max(0, deadline - now_mono))
          _ -> acc
        end
      end)

    {:reply, remaining, state}
  end

  defp dispatch_call(:get_seq, _from, state) do
    {:reply, {:ok, state.idle_resume_seq || state.seq}, state}
  end

  defp dispatch_call({:get_conversation_model, cid}, _from, state) do
    if Map.has_key?(state.conversations, cid) do
      {:reply, {:ok, get_in(state.docs, [cid, "agent", "model"])}, state}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call({:scan_entries, cid, query}, _from, state) do
    if Map.has_key?(state.conversations, cid) do
      full_query = Map.put(query, :conversation_id, cid)

      case Storage.scan_entries(state.store, full_query) do
        {:ok, page, next_store} ->
          {:reply, {:ok, page}, %{state | store: next_store}}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call({:snapshot_or_replay, cid, last_event_id, subscriber}, _from, state) do
    if Map.has_key?(state.conversations, cid) do
      case Stream.snapshot_or_replay(state, cid, last_event_id) do
        {:ok, {:replay, _} = payload, next_state} when is_pid(subscriber) ->
          Stream.broadcast_subagent_waits(next_state, cid, subscriber)
          {:reply, {:ok, payload}, next_state}

        {:ok, payload, next_state} ->
          {:reply, {:ok, payload}, next_state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call({:get_submission_outcome, request_id, watcher}, _from, state) do
    case Submissions.lookup(state, request_id) do
      {:not_found, next_state} ->
        {:reply, {:error, :not_found}, next_state}

      {:ok, sub, next_state} ->
        {outcome, final_state} = Stream.build_submission_outcome(next_state, sub)
        # The initial runtime is sent by the same coordinator as later updates,
        # so the watcher sees them in order even when the child changes during attach.
        if is_pid(watcher) and outcome.status in ["queued", "placed"] do
          send(watcher, {:submission_runtime, state.session_id, State.submission_runtime(state)})
        end

        {:reply, {:ok, outcome}, final_state}
    end
  end

  defp dispatch_call({:verify_visible_entry, cid, entry_id}, _from, state) do
    if Map.has_key?(state.conversations, cid) do
      case State.verify_visible_entry(state, cid, entry_id) do
        {:ok, entry, next_state} ->
          {:reply, {:ok, entry}, next_state}

        {:error, :entry_not_visible, next_state} ->
          {:reply, {:error, :entry_not_visible}, next_state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  defp dispatch_call({:command, cmd}, from, state) do
    process_with_drain({:command, from, cmd}, state)
  end

  defp dispatch_call({:deliver_signal, params}, from, state) do
    process_with_drain({:deliver_signal, from, params}, state)
  end

  defp dispatch_call({:abort_all, reason}, from, state) do
    process_with_drain({:abort_all, from, reason}, state)
  end

  defp dispatch_call({:seed_entries, cid, entries}, from, state) do
    process_with_drain({:seed_entries, from, cid, entries}, state)
  end

  defp dispatch_call({:export_branch, cid, at_entry_id}, _from, state) do
    if Map.has_key?(state.conversations, cid) do
      case do_export_branch(state, cid, at_entry_id) do
        {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
        {:error, reason, next_state} -> {:reply, {:error, reason}, next_state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_info({:worker_done, inc, tid, attempt_id, result}, state) do
    if valid_worker_message?(state, inc, tid, attempt_id) do
      process_with_drain({:worker_done, tid, attempt_id, result}, state)
    else
      {:noreply, state}
    end
  end

  def handle_info({:gen_chunk, inc, tid, attempt_id, cid, event}, state) do
    if valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
      {:noreply, Stream.handle_gen_chunk(state, cid, tid, event)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:tool_output, inc, tid, attempt_id, cid, call_id, chunk}, state) do
    if valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
      {:noreply, Stream.handle_tool_output(state, cid, tid, call_id, chunk)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:user_shell_output, inc, tid, attempt_id, cid, chunk}, state) do
    if valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
      {:noreply, UserShell.handle_output(state, cid, tid, chunk)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:emit_ephemeral, cid, token}, state) do
    {:noreply, state |> Stream.flush_ephemeral_broadcast(cid, token) |> update_idle_timer()}
  end

  def handle_info({:emit_ephemeral, cid}, state) do
    {:noreply, state |> Stream.flush_ephemeral_broadcast(cid, :untagged) |> update_idle_timer()}
  end

  def handle_info({:flush_live, cid, token}, state) do
    process_with_drain({:flush_live, cid, token}, state)
  end

  def handle_info({:flush_live, cid}, state) do
    process_with_drain({:flush_live, cid, :untagged}, state)
  end

  def handle_info({:wake_task, tid, token}, state) do
    process_with_drain({:wake_task, tid, token}, state)
  end

  def handle_info({:wake_task, tid}, state) do
    process_with_drain({:wake_task, tid, :untagged}, state)
  end

  def handle_info({:wait_signal, topic}, state) when is_binary(topic) do
    process_with_drain({:wait_signal, topic}, state)
  end

  def handle_info({:submission_settled, outcome}, state) do
    process_with_drain({:submission_settled, outcome}, state)
  end

  def handle_info({:subagent_failed, tid, reason}, state) do
    process_with_drain({:subagent_failed, tid, reason}, state)
  end

  def handle_info({:resume_subagents, effects}, state) do
    next = apply_effects_list(effects, state)
    State.maybe_report_catalog_runtime(state, next)
    {:noreply, update_idle_timer(next)}
  end

  def handle_info({:submission_runtime, child_sid, runtime}, state) do
    {:noreply, Subagents.handle_submission_runtime(child_sid, runtime, state)}
  end

  def handle_info({:workspace_lease_granted, token}, state) do
    {effects, state} = WorkspaceWait.granted(token, state)
    {:noreply, effects |> apply_effects_list(state) |> update_idle_timer()}
  end

  def handle_info({:workspace_lease_blocked, token, holder, lease_id}, state) do
    {:noreply, WorkspaceWait.blocked(token, holder, lease_id, state)}
  end

  def handle_info({:stop_workspace_holder, cwd, holder, lease_id}, state) do
    process_with_drain({:stop_workspace_holder, cwd, holder, lease_id}, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case State.find_worker_by_monitor(state.workers, ref) do
      nil ->
        {:noreply, state}

      {attempt_id, worker} ->
        # Every normal completion demonitors with [:flush] when staging :worker_done.
        # Reaching :DOWN with `worker` still in `state.workers` means the worker
        # exited without delivering :worker_done, so it must reconcile as an
        # interrupted attempt even if its exit reason was :normal or :shutdown.
        process_with_drain({:worker_crashed, worker.task_id, attempt_id, reason}, state)
    end
  end

  def handle_info(:enter_drain, state) do
    Enum.each(state.wake_timers, fn {_tid, timer_entry} -> cancel_timer_entry(timer_entry) end)
    {:noreply, cancel_idle_timer(%{state | wake_timers: %{}})}
  end

  def handle_info({:idle_timeout, token}, %{idle_timer: {_, token}} = state) do
    state = %{state | idle_timer: nil}

    if unloadable?(state) do
      case Recovery.checkpoint_idle(state) do
        {:ok, store} ->
          :atomics.put(state.idle_exit, 1, 1)
          {:stop, {:shutdown, :idle_unload}, %{state | store: store}}

        {:error, reason} ->
          {:stop, {:shutdown, {:storage_failed, reason}}, %{state | storage_failed: true}}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:stop_storage_failed, io_err}, state) do
    {:stop, {:shutdown, {:storage_failed, io_err}}, %{state | storage_failed: true}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    State.terminate_all_workers(state)
    State.release_all_leases(state)

    if reason != {:shutdown, :idle_unload} and Recovery.clean_shutdown_reason?(reason) and
         not state.storage_failed do
      Recovery.persist_clean_close(state)
    end

    Storage.close(state.store)
    :ok
  end

  # Arm only at a committed, quiescent boundary. A tagged message is needed
  # because a cancelled timer may already be in the mailbox.
  defp idle_timeout(opts, H.Storage.File) do
    # A remote/custom execution environment may not be re-bindable when a
    # viewer returns. Enable eviction only for the standard local host binding.
    if is_reference(opts[:idle_exit]) and opts[:env_id] == "host" and
         match?(
           {mod, _} when mod in [H.ExecutionEnv.Host, H.ExecutionEnv.Local],
           opts[:execution_env]
         ) do
      case Keyword.get(opts, :idle_session_timeout_ms, @idle_timeout_ms) do
        ms when is_integer(ms) and ms > 0 -> ms
        :infinity -> nil
        _ -> raise ArgumentError, "idle_session_timeout_ms must be positive or :infinity"
      end
    end
  end

  defp idle_timeout(_opts, _storage_mod), do: nil

  defp unloadable?(state) do
    state.idle_timeout_ms != nil and not state.storage_failed and not State.draining?(state) and
      map_size(state.workers) == 0 and map_size(state.wake_timers) == 0 and
      map_size(state.subagent_watches) == 0 and MapSet.size(state.wait_watches) == 0 and
      map_size(state.held_leases) == 0 and map_size(state.workspace_waits) == 0 and
      not State.session_active?(state) and
      Enum.all?(state.docs, fn {_cid, docs} -> docs["inbox"] == [] end) and
      Enum.all?(state.ephemeral, fn {_cid, eph} ->
        not eph.dirty and eph.pending_ops == [] and is_nil(eph.emit_timer) and
          is_nil(eph.flush_timer)
      end)
  end

  defp update_idle_timer(%{idle_timeout_ms: nil} = state), do: state

  defp update_idle_timer(state) do
    case {state.idle_timer, unloadable?(state)} do
      {nil, true} ->
        token = make_ref()
        timer = Process.send_after(self(), {:idle_timeout, token}, state.idle_timeout_ms)
        %{state | idle_timer: {timer, token}}

      {_, false} ->
        cancel_idle_timer(state)

      _ ->
        state
    end
  end

  defp cancel_idle_timer(%{idle_timer: nil} = state), do: state

  defp cancel_idle_timer(%{idle_timer: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | idle_timer: nil}
  end

  # Drain-batch execution loop

  defp process_with_drain(first_item, state) do
    items = [first_item | drain_mailbox(@max_drain, [])]

    case run_items(items, state) do
      {:noreply, next_state} -> {:noreply, update_idle_timer(next_state)}
      result -> result
    end
  end

  defp attach_context_summaries(staged_items, state) do
    {updated_items, summary_patches} =
      Enum.map_reduce(staged_items, %{}, fn staged, patches ->
        staged =
          if is_map(staged.state_before) do
            %{staged | state_before: apply_summary_patches(staged.state_before, patches)}
          else
            staged
          end

        Enum.reduce(staged.conv_events, {staged, patches}, fn {cid, ev},
                                                              {cur_staged, cur_patches} ->
          case ev.entries do
            [] ->
              {cur_staged, cur_patches}

            appended ->
              prev_summary =
                Map.get_lazy(cur_patches, cid, fn ->
                  get_in(state.docs, [cid, "summary"]) || %{}
                end)

              next_summary = ContextSummary.build(appended, prev_summary)

              if next_summary == prev_summary do
                {cur_staged, cur_patches}
              else
                doc_write =
                  {:put_doc, {:conversation, cid, "summary"},
                   Document.wrap("summary", next_summary)}

                next_ev = %{
                  ev
                  | doc_ops: Map.put(ev.doc_ops, "summary", [["replace", next_summary]])
                }

                next_staged = %{
                  cur_staged
                  | writes: cur_staged.writes ++ [doc_write],
                    conv_events: Map.put(cur_staged.conv_events, cid, next_ev)
                }

                {next_staged, Map.put(cur_patches, cid, next_summary)}
              end
          end
        end)
      end)

    {updated_items, apply_summary_patches(state, summary_patches)}
  end

  defp apply_summary_patches(state, patches) when map_size(patches) == 0, do: state

  defp apply_summary_patches(state, patches) do
    Enum.reduce(patches, state, fn {cid, summary}, acc ->
      State.put_doc(acc, cid, "summary", summary)
    end)
  end

  defp drain_mailbox(0, acc), do: Enum.reverse(acc)

  defp drain_mailbox(remaining, acc) do
    receive do
      {:"$gen_call", from, {:command, cmd}} ->
        drain_mailbox(remaining - 1, [{:command, from, cmd} | acc])

      {:"$gen_call", from, {:deliver_signal, params}} ->
        drain_mailbox(remaining - 1, [{:deliver_signal, from, params} | acc])

      {:worker_done, inc, tid, attempt_id, result} ->
        drain_mailbox(remaining - 1, [{:worker_done_fenced, inc, tid, attempt_id, result} | acc])

      {:flush_live, cid, token} ->
        drain_mailbox(remaining - 1, [{:flush_live, cid, token} | acc])

      {:flush_live, cid} ->
        drain_mailbox(remaining - 1, [{:flush_live, cid, :untagged} | acc])

      {:wake_task, tid, token} ->
        drain_mailbox(remaining - 1, [{:wake_task, tid, token} | acc])

      {:wake_task, tid} ->
        drain_mailbox(remaining - 1, [{:wake_task, tid, :untagged} | acc])

      {:wait_signal, topic} when is_binary(topic) ->
        drain_mailbox(remaining - 1, [{:wait_signal, topic} | acc])

      {:submission_settled, outcome} ->
        drain_mailbox(remaining - 1, [{:submission_settled, outcome} | acc])

      {:subagent_failed, tid, reason} ->
        drain_mailbox(remaining - 1, [{:subagent_failed, tid, reason} | acc])
    after
      0 ->
        Enum.reverse(acc)
    end
  end

  defp run_items([], state), do: {:noreply, state}

  defp run_items(items, state) do
    {staged_items, immediates, working_state, deferred_items} =
      stage_items(items, state, 0, [], [])

    {staged_items, working_state} = attach_context_summaries(staged_items, working_state)
    batches = Enum.map(staged_items, & &1.writes)

    if batches == [] do
      reply_immediates(immediates)
      post_effects = Enum.flat_map(immediates, & &1.effects)
      final_state = apply_effects_list(post_effects, working_state)
      State.maybe_report_catalog_runtime(state, final_state)
      {:noreply, final_state}
    else
      case Storage.commit(working_state.store, batches) do
        {:error, io_err} ->
          Logger.error("Session #{state.session_id} storage commit failed: #{inspect(io_err)}")
          {:stop, {:shutdown, {:storage_failed, io_err}}, %{state | storage_failed: true}}

        {:ok, %{stored: stored, seqs: seqs, refused: refused}, committed_store} ->
          {accepted_staged, rest_staged} = Enum.split(staged_items, stored)

          {accepted_immediates, deferred_immediates} =
            Enum.split_with(immediates, &(&1.batch_idx <= stored))

          base_state =
            case {refused, rest_staged} do
              {nil, _} ->
                working_state

              {_, [refused_item | _]} when is_map(refused_item.state_before) ->
                refused_item.state_before

              _ ->
                working_state
            end

          state_after_accepted =
            Stream.apply_committed_batches(accepted_staged, seqs, %{
              base_state
              | store: committed_store,
                idle_resume_seq: if(stored > 0, do: nil, else: base_state.idle_resume_seq)
            })

          if accepted_staged != [] and is_nil(refused) do
            State.maybe_report_catalog_runtime(state, state_after_accepted)
          end

          Stream.reply_committed_batches(accepted_staged, seqs)
          reply_immediates(accepted_immediates)

          accepted_effects = interleave_effects(accepted_staged, accepted_immediates)
          state_after_effects = apply_effects_list(accepted_effects, state_after_accepted)

          if accepted_staged == [] or not is_nil(refused) do
            State.maybe_report_catalog_runtime(state, state_after_effects)
          else
            State.maybe_report_catalog_runtime(state_after_accepted, state_after_effects)
          end

          case refused do
            nil ->
              run_items(deferred_items, state_after_effects)

            {_idx, reason} ->
              [refused_item | remaining_staged] = rest_staged

              if refused_item.reply_from do
                GenServer.reply(
                  refused_item.reply_from,
                  {:error, Submissions.map_storage_refusal(reason)}
                )
              end

              remaining_items =
                interleave_remaining_items(remaining_staged, deferred_immediates, stored + 1) ++
                  deferred_items

              run_items(remaining_items, state_after_effects)
          end
      end
    end
  end

  defp reply_immediates(immediates) do
    Enum.each(immediates, fn
      %{reply_from: from, reply_val: val} when not is_nil(from) -> GenServer.reply(from, val)
      _ -> :ok
    end)
  end

  defp interleave_effects(accepted_staged, accepted_immediates) do
    immediates_by_idx = Enum.group_by(accepted_immediates, & &1.batch_idx)
    stored = length(accepted_staged)

    batch_and_prior =
      accepted_staged
      |> Enum.with_index()
      |> Enum.flat_map(fn {staged, idx} ->
        prior_imm =
          immediates_by_idx
          |> Map.get(idx, [])
          |> Enum.flat_map(& &1.effects)

        prior_imm ++ staged.effects
      end)

    trailing_imm =
      immediates_by_idx
      |> Map.get(stored, [])
      |> Enum.flat_map(& &1.effects)

    batch_and_prior ++ trailing_imm
  end

  defp interleave_remaining_items(remaining_staged, deferred_immediates, start_idx) do
    immediates_by_idx = Enum.group_by(deferred_immediates, & &1.batch_idx)
    end_idx = start_idx + length(remaining_staged)

    staged_and_prior =
      remaining_staged
      |> Enum.with_index(start_idx)
      |> Enum.flat_map(fn {staged, idx} ->
        prior_imm =
          immediates_by_idx
          |> Map.get(idx, [])
          |> Enum.map(& &1.raw_item)

        prior_imm ++ [staged.raw_item]
      end)

    trailing_imm =
      immediates_by_idx
      |> Map.get(end_idx, [])
      |> Enum.map(& &1.raw_item)

    staged_and_prior ++ trailing_imm
  end

  defp stage_items([], state, _batch_idx, staged_rev, immediates_rev) do
    {Enum.reverse(staged_rev), Enum.reverse(immediates_rev), state, []}
  end

  defp stage_items(
         [{:command, _from, %{request_id: req_id, args: args}} = item | rest] = all,
         state,
         batch_idx,
         staged_rev,
         immediates_rev
       ) do
    if staged_request_id?(staged_rev, req_id) or
         (staged_rev != [] and Map.get(args, :expected_seq) != nil) do
      {Enum.reverse(staged_rev), Enum.reverse(immediates_rev), state, all}
    else
      stage_next_item(item, rest, state, batch_idx, staged_rev, immediates_rev)
    end
  end

  defp stage_items([item | rest], state, batch_idx, staged_rev, immediates_rev) do
    stage_next_item(item, rest, state, batch_idx, staged_rev, immediates_rev)
  end

  defp stage_next_item(item, rest, state, batch_idx, staged_rev, immediates_rev) do
    case stage_single_item(item, state, staged_rev) do
      {:skip, next_state} ->
        stage_items(rest, next_state, batch_idx, staged_rev, immediates_rev)

      {:immediate, reply_from, reply_val, effects, next_state} ->
        imm = %{
          batch_idx: batch_idx,
          raw_item: item,
          reply_from: reply_from,
          reply_val: reply_val,
          effects: effects
        }

        stage_items(rest, next_state, batch_idx, staged_rev, [imm | immediates_rev])

      {:batch, staged, next_state} ->
        staged = %{staged | raw_item: item, state_before: state}
        stage_items(rest, next_state, batch_idx + 1, [staged | staged_rev], immediates_rev)
    end
  end

  defp staged_request_id?(staged_rev, req_id) do
    Enum.any?(staged_rev, fn staged ->
      Enum.any?(staged.submissions, &(&1.request_id == req_id))
    end)
  end

  defp stage_single_item({:worker_done_fenced, inc, tid, attempt_id, result}, state, staged_rev) do
    if valid_worker_message?(state, inc, tid, attempt_id) do
      stage_single_item({:worker_done, tid, attempt_id, result}, state, staged_rev)
    else
      {:skip, state}
    end
  end

  defp stage_single_item({:command, from, cmd}, state, staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Commands.stage(from, cmd, state, staged_rev)
    end
  end

  defp stage_single_item({:deliver_signal, from, params}, state, _staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Signals.stage_deliver(from, params, state)
    end
  end

  defp stage_single_item({:stop_workspace_holder, cwd, holder, lease_id}, state, _staged_rev) do
    Commands.stage_stop_workspace_holder(cwd, holder, lease_id, state)
  end

  defp stage_single_item({:abort_all, from, reason}, state, _staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Commands.stage_abort_all(from, reason, state)
    end
  end

  defp stage_single_item({:seed_entries, from, cid, entries}, state, _staged_rev) do
    if daemon_closed?(state) do
      {:immediate, from, {:error, :daemon_draining}, [], state}
    else
      Commands.stage_seed_entries(from, cid, entries, state)
    end
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:generation_result, _} = result},
         state,
         _staged_rev
       ) do
    Generation.stage_done(tid, attempt_id, result, state)
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:compaction_result, _} = result},
         state,
         _staged_rev
       ) do
    Generation.stage_done(tid, attempt_id, result, state)
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:tool_result, _, _} = result},
         state,
         _staged_rev
       ) do
    Tools.stage_done(tid, attempt_id, result, state)
  end

  defp stage_single_item(
         {:worker_done, tid, attempt_id, {:user_shell_result, _, _} = result},
         state,
         _staged_rev
       ) do
    Commands.stage_user_shell_done(tid, attempt_id, result, state)
  end

  defp stage_single_item({:worker_crashed, tid, attempt_id, reason}, state, _staged_rev) do
    Recovery.stage_worker_crashed(tid, attempt_id, reason, state)
  end

  defp stage_single_item({:flush_live, cid, token}, state, _staged_rev) do
    Stream.stage_flush_live(cid, state, token)
  end

  defp stage_single_item({:wake_task, tid, token}, state, _staged_rev) do
    case consume_wake_timer(tid, token, state) do
      {:stale, state} ->
        {:skip, state}

      {:ok, state} ->
        if State.draining?(state) do
          {:skip, state}
        else
          case Map.get(state.tasks, tid) do
            %{kind: "tool_call", status: "waiting", wake: %{"on" => "signal"}} = task ->
              Signals.stage_timeout(task, state)

            _ ->
              Generation.stage_wake(tid, state)
          end
        end
    end
  end

  defp stage_single_item({:wait_signal, topic}, state, _staged_rev) do
    if State.draining?(state) do
      {:skip, state}
    else
      Generation.stage_wait_signal(topic, state)
    end
  end

  defp stage_single_item({:submission_settled, outcome}, state, _staged_rev) do
    Subagents.stage_settled(outcome, state)
  end

  defp stage_single_item({:subagent_failed, tid, reason}, state, _staged_rev) do
    Subagents.stage_failed(tid, reason, state)
  end

  defp daemon_closed?(%{maintenance_table: nil}), do: false

  defp daemon_closed?(%{maintenance_table: table}) do
    :ets.lookup_element(table, :open, 2, false) != true
  rescue
    ArgumentError -> true
  end

  # Effect execution (runs AFTER commit succeeds!)

  defp apply_effects_list([], state), do: state

  defp apply_effects_list([effect | rest], state) do
    next_state = apply_effect(effect, state)
    apply_effects_list(rest, next_state)
  end

  defp apply_effect({:spawn_generation, cid, tid}, state) do
    if State.draining?(state),
      do: state,
      else: Generation.spawn_generation_worker(cid, tid, state)
  end

  defp apply_effect({:spawn_tool, cid, tid}, state) do
    if State.draining?(state),
      do: state,
      else: Tools.spawn_worker(cid, tid, state, &apply_effects_list/2)
  end

  defp apply_effect({:spawn_user_shell, cid, tid}, state) do
    case Map.get(state.tasks, tid) do
      %{checkpoint: %{"phase" => "workspace_wait"}} ->
        if State.draining?(state), do: state, else: UserShell.spawn_worker(cid, tid, state)

      _ ->
        UserShell.spawn_worker(cid, tid, state)
    end
  end

  defp apply_effect({:spawn_compaction, cid, tid}, state) do
    if State.draining?(state),
      do: state,
      else: Generation.spawn_compaction_worker(cid, tid, state)
  end

  defp apply_effect({:arm_wake_timer, tid, delay_ms}, state) do
    if State.draining?(state) do
      cancel_wake_timer(tid, state)
    else
      state = cancel_wake_timer(tid, state)
      token = make_ref()
      ref = Process.send_after(self(), {:wake_task, tid, token}, delay_ms)
      %{state | wake_timers: Map.put(state.wake_timers, tid, {ref, token})}
    end
  end

  defp apply_effect({:cancel_wake_timer, tid}, state) do
    cancel_wake_timer(tid, state)
  end

  defp apply_effect({:watch_wait_signal, topic}, state) do
    if Generation.valid_wait_topic?(topic) do
      if MapSet.member?(state.wait_watches, topic) do
        state
      else
        if state.pubsub && Process.whereis(state.pubsub) do
          Registry.register(state.pubsub, {:wait_signal, topic}, nil)
        end

        state = %{state | wait_watches: MapSet.put(state.wait_watches, topic)}
        maybe_wake_if_wait_signal_ready(topic, state)
        state
      end
    else
      state
    end
  end

  defp apply_effect({:maybe_unwatch_wait_signal, topic}, state) do
    if is_binary(topic) and MapSet.member?(state.wait_watches, topic) and
         not has_wait_task?(state, topic) do
      if state.pubsub && Process.whereis(state.pubsub) do
        Registry.unregister(state.pubsub, {:wait_signal, topic})
      end

      %{state | wait_watches: MapSet.delete(state.wait_watches, topic)}
    else
      state
    end
  end

  defp apply_effect({:kill_worker, attempt_id, pid, ref}, state) do
    Process.demonitor(ref, [:flush])
    worker = Map.get(state.workers, attempt_id)
    if worker && worker.abort_ref, do: send(pid, {:abort_exec, worker.abort_ref})
    State.terminate_worker_pid(state.task_sup, pid)
    %{state | workers: Map.delete(state.workers, attempt_id)}
  end

  defp apply_effect({:stop_workspace_holder, cid, task_id, lease_id}, state) do
    WorkspaceWait.stop_holder(cid, task_id, lease_id, state)
  end

  defp apply_effect({:release_lease, cid}, state) do
    State.release_lease(cid, state)
  end

  defp apply_effect({:resume_subagent, cid, tid}, state) do
    if State.draining?(state), do: state, else: Subagents.resume_waiting(cid, tid, state)
  end

  defp apply_effect({:unwatch_subagent, child_sid, child_req_id}, state) do
    Subagents.unwatch(child_sid, child_req_id, state)
  end

  defp apply_effect({:abort_subagent, child_sid, child_cid, reason}, state) do
    Subagents.abort_child(child_sid, child_cid, reason, state)
  end

  defp cancel_wake_timer(tid, state) do
    case Map.pop(state.wake_timers, tid) do
      {nil, _timers} ->
        state

      {timer_entry, timers} ->
        cancel_timer_entry(timer_entry)
        %{state | wake_timers: timers}
    end
  end

  defp consume_wake_timer(tid, :untagged, state) do
    {:ok, cancel_wake_timer(tid, state)}
  end

  defp consume_wake_timer(tid, token, state) do
    case Map.get(state.wake_timers, tid) do
      {_ref, ^token} ->
        {:ok, %{state | wake_timers: Map.delete(state.wake_timers, tid)}}

      _ ->
        {:stale, state}
    end
  end

  defp cancel_timer_entry({ref, _token}) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer_entry(ref) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer_entry(_), do: :ok

  defp valid_worker_message?(state, inc, tid, attempt_id) do
    inc == state.incarnation and
      match?(%{^attempt_id => %{task_id: ^tid}}, state.workers)
  end

  defp valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
    inc == state.incarnation and
      match?(%{^attempt_id => %{task_id: ^tid, conv_id: ^cid}}, state.workers)
  end

  defp has_wait_task?(state, topic) do
    Enum.any?(state.tasks, fn {_id, task} ->
      task.status == "sleeping" and
        get_in(task.wake, ["reason"]) == "wait" and
        get_in(task.wake, ["topic"]) == topic
    end)
  end

  defp maybe_wake_if_wait_signal_ready("account_policy:openai_codex" = topic, state) do
    case state.provider_config[:codex_account_policy] do
      %{module: mod, sources: sources} when is_atom(mod) and is_list(sources) ->
        model = state.default_model || "openai_codex:gpt-6.2-sol"

        ordered =
          try do
            mod.order(model, sources)
          rescue
            _ -> []
          catch
            _, _ -> []
          end

        if is_list(ordered) and ordered != [] do
          send(self(), {:wait_signal, topic})
        end

      _ ->
        :ok
    end
  end

  defp maybe_wake_if_wait_signal_ready(_topic, _state), do: :ok

  defp do_export_branch(state, cid, nil) do
    {:ok, entries, state} = State.load_visible_entries(state, cid)
    agent = get_in(state.docs, [cid, "agent"]) || %{}
    {:ok, %{entries: entries, agent: agent}, state}
  end

  defp do_export_branch(state, cid, at_entry_id) do
    case State.verify_visible_entry(state, cid, at_entry_id) do
      {:ok, at_entry, state} ->
        {:ok, all_entries, state} = State.load_visible_entries(state, cid)
        prefix = Enum.filter(all_entries, &(&1.id <= at_entry_id))

        case H.Document.fork_docs(state.store, cid, at_entry.seq,
               default_model: state.default_model
             ) do
          {:ok, fork_docs, next_store} ->
            {:ok, %{entries: prefix, agent: fork_docs["agent"]}, %{state | store: next_store}}

          {:error, reason} ->
            {:error, reason, state}
        end

      {:error, :entry_not_visible, state} ->
        {:error, {:bad_request, "entry_not_visible"}, state}
    end
  end
end
