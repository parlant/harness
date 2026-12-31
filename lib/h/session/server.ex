defmodule H.Session.Server do
  @moduledoc """
  Single mutation authority and durable coordinator for one `H` session.

  Never blocks on LLM calls, tool execution, or slow SSE consumers. Groups
  ready mailbox mutations via drain-batch commits (`H.Storage.commit/2`),
  fences effect workers by `{incarnation, task_id, attempt_id}`, and broadcasts
  single-encoded `ProcBin` commit and ephemeral frames via `H.PubSub`.
  """

  use GenServer

  alias H.Session.{Subagents, UserShell}

  alias H.Session.Server.{
    DrainBatch,
    Effects,
    Idle,
    Queries,
    Recovery,
    State,
    Stream,
    WorkspaceWait
  }

  alias H.Storage

  # Client API

  @doc "Starts a session coordinator `GenServer`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @doc "Authorizes a runtime-only Code Mode call from its fenced outer worker."
  @spec authorize_code_call(GenServer.server(), map()) ::
          :ok | {:ok, map()} | {:error, String.t(), String.t()}
  def authorize_code_call(server, request) do
    GenServer.call(server, {:code_mode_authorize, request})
  end

  @doc "Waits for a signal from a prepared, fenced Code Mode callback without creating a task."
  @spec wait_code_signal(GenServer.server(), map()) ::
          {:ok, map()} | {:error, String.t(), String.t()}
  def wait_code_signal(server, request) do
    GenServer.call(server, {:code_mode_signal_wait, request}, :infinity)
  end

  @doc "Registers one runtime-only Code Mode callback child from its fenced outer worker."
  @spec delegate_code_call(GenServer.server(), map(), pid()) ::
          :ok | {:error, String.t(), String.t()}
  def delegate_code_call(server, fence, pid) do
    GenServer.call(server, {:code_mode_delegate, fence, pid})
  end

  @doc false
  def code_subagent(server, operation),
    do: GenServer.call(server, {:code_subagent, operation}, 30_000)

  @doc false
  def code_subagent_target(server, operation),
    do: GenServer.call(server, {:code_subagent_target, operation}, 30_000)

  @doc "Changes the harness of a strictly empty root session, committing metadata and agent together."
  @spec change_harness(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def change_harness(server, harness_id) when is_binary(harness_id) do
    GenServer.call(server, {:change_harness, harness_id}, 30_000)
  end

  @doc false
  @spec mark_forked(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def mark_forked(server, source_id) when is_binary(source_id) do
    GenServer.call(server, {:mark_forked, source_id}, 30_000)
  end

  @doc "Returns session metadata, conversations, and active/completed tasks."
  @spec get_detail(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def get_detail(server) do
    GenServer.call(server, :get_detail)
  end

  @doc "Builds a bounded entry tree across all conversations in the session."
  @spec get_tree(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def get_tree(server) do
    GenServer.call(server, :get_tree)
  end

  @doc "Returns the currently configured `agent[\"model\"]` for `cid`."
  @spec get_conversation_model(GenServer.server(), pos_integer()) ::
          {:ok, nil | String.t()} | {:error, term()}
  def get_conversation_model(server, cid \\ 1) when is_integer(cid) do
    GenServer.call(server, {:get_conversation_model, cid})
  end

  @doc "Returns the session's current public commit sequence number."
  @spec get_seq(GenServer.server()) :: {:ok, non_neg_integer()}
  def get_seq(server) do
    GenServer.call(server, :get_seq)
  end

  @doc "Scans a paginated window of visible entries in `cid`."
  @spec scan_entries(GenServer.server(), pos_integer(), map()) ::
          {:ok, %{items: [map()], next_cursor: nil | pos_integer()}} | {:error, term()}
  def scan_entries(server, cid, query \\ %{}) when is_integer(cid) and is_map(query) do
    GenServer.call(server, {:scan_entries, cid, query})
  end

  @doc "Returns either missed commit frames from the 64-entry replay ring or a fresh JSON snapshot."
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

  @doc "Looks up a submission outcome by `request_id`, optionally priming `watcher` with live runtime state."
  @spec get_submission_outcome(GenServer.server(), String.t(), pid() | nil) ::
          {:ok, map()} | {:error, :not_found}
  def get_submission_outcome(server, request_id, watcher \\ nil) when is_binary(request_id) do
    GenServer.call(server, {:get_submission_outcome, request_id, watcher})
  end

  @doc "Verifies that `entry_id` exists and is visible along `cid`'s fork lineage."
  @spec verify_visible_entry(GenServer.server(), pos_integer(), pos_integer()) ::
          {:ok, map()} | {:error, :not_found | :entry_not_visible}
  def verify_visible_entry(server, cid, entry_id)
      when is_integer(cid) and is_integer(entry_id) do
    GenServer.call(server, {:verify_visible_entry, cid, entry_id})
  end

  @doc "Executes a validated command envelope through the coordinator's drain-batch writer."
  @spec execute_command(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def execute_command(server, cmd) when is_map(cmd) do
    GenServer.call(server, {:command, cmd}, 30_000)
  end

  @doc "Executes a fenced workspace layout tool operation on the session coordinator."
  @spec workspace_tool(GenServer.server(), map()) ::
          {:ok, map()} | {:error, String.t(), String.t()}
  def workspace_tool(server, request) when is_map(request) do
    GenServer.call(server, {:workspace_tool, request}, 30_000)
  end

  @doc "Delivers an external idempotent wake signal to the session."
  @spec deliver_signal(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def deliver_signal(server, params) when is_map(params) do
    GenServer.call(server, {:deliver_signal, params}, 30_000)
  end

  @doc "Aborts all non-terminal tasks across every conversation in the session."
  @spec abort_all(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def abort_all(server, reason \\ "stopped") when is_binary(reason) do
    GenServer.call(server, {:abort_all, reason}, 30_000)
  end

  @doc "Exports visible entries and `agent` configuration for `cid` (optionally cut off at `at_entry_id`)."
  @spec export_branch(GenServer.server(), pos_integer(), nil | pos_integer()) ::
          {:ok, %{entries: [map()], agent: map()}} | {:error, term()}
  def export_branch(server, cid, at_entry_id \\ nil)
      when is_integer(cid) and (is_nil(at_entry_id) or is_integer(at_entry_id)) do
    GenServer.call(server, {:export_branch, cid, at_entry_id}, 30_000)
  end

  @doc "Seeds entries into `cid` with fresh session-local IDs."
  @spec seed_entries(GenServer.server(), [map()], pos_integer()) ::
          {:ok, %{seeded: non_neg_integer(), seq: non_neg_integer()}} | {:error, term()}
  def seed_entries(server, entries, cid \\ 1) when is_list(entries) and is_integer(cid) do
    GenServer.call(server, {:seed_entries, cid, entries}, 30_000)
  end

  @doc "Cleanly stops the session coordinator."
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
              Map.merge(state, %{
                idle_timer: nil,
                idle_exit: opts[:idle_exit],
                idle_timeout_ms: Idle.idle_timeout(opts, storage_mod)
              })

            # A parked wait may need to start its child under the same runtime
            # supervisor. Do not call it synchronously from the child's init.
            {subagent_effects, local_effects} =
              Enum.split_with(effects, &match?({:resume_subagent, _, _}, &1))

            if subagent_effects != [], do: send(self(), {:resume_subagents, subagent_effects})
            state = Effects.apply_effects_list(local_effects, state)
            state = H.Session.CodeMode.LiveSubagents.schedule(state)
            State.report_catalog_active(state)
            {:ok, Idle.update_idle_timer(state)}

          {:error, reason} ->
            Storage.close(store)
            {:stop, {:shutdown, {:storage_failed, reason}}}
        end
    end
  end

  @impl true
  def handle_call(probe, _from, state)
      when probe in [:idle, :drained, :active_worker_count, :max_worker_remaining_ms] do
    Queries.handle_query(probe, state)
  end

  @impl true
  def handle_call({:code_mode_delegate, fence, child}, {pid, _tag}, state) do
    {reply, state} = H.Session.CodeMode.Live.delegate(fence, child, pid, state)
    {:reply, reply, state}
  end

  @impl true
  def handle_call({:code_mode_signal_wait, request}, from, state) do
    H.Session.CodeMode.Signals.register(request, from, state)
  end

  @impl true
  def handle_call({:code_mode_authorize, request}, {pid, _tag}, state) do
    {reply, state} = H.Session.CodeMode.Live.authorize(request, pid, state)
    {:reply, reply, state}
  end

  @impl true
  def handle_call({:code_subagent, operation}, {pid, _}, state) do
    {reply, next} = H.Session.CodeMode.LiveSubagents.handle(operation, pid, state)
    {:reply, reply, Idle.update_idle_timer(next)}
  end

  @impl true
  def handle_call({:code_subagent_target, {:submit, _, _, _} = operation}, {pid, _}, state) do
    # A queued cross-session call must not admit work after its local dispatch
    # owner died. Authorization is linearized at the parent's dispatch handoff;
    # this additional check closes the common cancelled-caller mailbox window.
    if node(pid) == node() and Process.alive?(pid) do
      {reply, next} = H.Session.CodeMode.SubagentTarget.handle(operation, state)
      {:reply, reply, Idle.update_idle_timer(next)}
    else
      {:reply, {:error, :dispatch_owner_gone}, state}
    end
  end

  @impl true
  def handle_call({:code_subagent_target, operation}, _from, state) do
    {reply, next} = H.Session.CodeMode.SubagentTarget.handle(operation, state)
    {:reply, reply, Idle.update_idle_timer(next)}
  end

  @impl true
  def handle_call(request, from, state) do
    case dispatch_call(request, from, Idle.cancel_idle_timer(state)) do
      {:reply, reply, next_state} -> {:reply, reply, Idle.update_idle_timer(next_state)}
      result -> result
    end
  end

  @impl true
  def handle_info({:worker_done, inc, tid, attempt_id, result}, state) do
    if Effects.valid_worker_message?(state, inc, tid, attempt_id) do
      DrainBatch.process_with_drain({:worker_done, tid, attempt_id, result}, state)
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:gen_chunk, inc, tid, attempt_id, cid, event}, state) do
    if Effects.valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
      {:noreply, Stream.handle_gen_chunk(state, cid, tid, event)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:tool_output, inc, tid, attempt_id, cid, call_id, chunk}, state) do
    if Effects.valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
      {:noreply, Stream.handle_tool_output(state, cid, tid, call_id, chunk)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:user_shell_output, inc, tid, attempt_id, cid, chunk}, state) do
    if Effects.valid_worker_stream_message?(state, inc, tid, attempt_id, cid) do
      {:noreply, UserShell.handle_output(state, cid, tid, chunk)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:emit_ephemeral, cid, token}, state) do
    {:noreply, state |> Stream.flush_ephemeral_broadcast(cid, token) |> Idle.update_idle_timer()}
  end

  @impl true
  def handle_info({:emit_ephemeral, cid}, state) do
    {:noreply,
     state |> Stream.flush_ephemeral_broadcast(cid, :untagged) |> Idle.update_idle_timer()}
  end

  @impl true
  def handle_info({:flush_live, cid, token}, state) do
    DrainBatch.process_with_drain({:flush_live, cid, token}, state)
  end

  @impl true
  def handle_info({:flush_live, cid}, state) do
    DrainBatch.process_with_drain({:flush_live, cid, :untagged}, state)
  end

  @impl true
  def handle_info({:wake_task, tid, token}, state) do
    DrainBatch.process_with_drain({:wake_task, tid, token}, state)
  end

  @impl true
  def handle_info({:wake_task, tid}, state) do
    DrainBatch.process_with_drain({:wake_task, tid, :untagged}, state)
  end

  @impl true
  def handle_info({:wait_signal, topic}, state) when is_binary(topic) do
    DrainBatch.process_with_drain({:wait_signal, topic}, state)
  end

  @impl true
  def handle_info({:submission_settled, outcome}, state) do
    DrainBatch.process_with_drain({:submission_settled, outcome}, state)
  end

  @impl true
  def handle_info({:subagent_failed, tid, reason}, state) do
    DrainBatch.process_with_drain({:subagent_failed, tid, reason}, state)
  end

  @impl true
  def handle_info({:resume_subagents, effects}, state) do
    next = Effects.apply_effects_list(effects, state)
    State.maybe_report_catalog_runtime(state, next)
    {:noreply, Idle.update_idle_timer(next)}
  end

  @impl true
  def handle_info({:submission_runtime, child_sid, runtime}, state) do
    {:noreply, Subagents.handle_submission_runtime(child_sid, runtime, state)}
  end

  @impl true
  def handle_info({:workspace_lease_granted, token}, state) do
    {effects, state} = WorkspaceWait.granted(token, state)
    {:noreply, effects |> Effects.apply_effects_list(state) |> Idle.update_idle_timer()}
  end

  @impl true
  def handle_info({:workspace_lease_blocked, token, holder, lease_id}, state) do
    {:noreply, WorkspaceWait.blocked(token, holder, lease_id, state)}
  end

  @impl true
  def handle_info({:stop_workspace_holder, cwd, holder, lease_id}, state) do
    DrainBatch.process_with_drain({:stop_workspace_holder, cwd, holder, lease_id}, state)
  end

  @impl true
  def handle_info({:code_signal_timeout, id}, state) do
    {:noreply, H.Session.CodeMode.Signals.timeout(id, state)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    state = H.Session.CodeMode.Signals.down(ref, state)

    case State.find_worker_by_monitor(state.workers, ref) do
      nil ->
        {:noreply, state}

      {attempt_id, worker} ->
        # Every normal completion demonitors with [:flush] when staging :worker_done.
        # Reaching :DOWN with `worker` still in `state.workers` means the worker
        # exited without delivering :worker_done, so it must reconcile as an
        # interrupted attempt even if its exit reason was :normal or :shutdown.
        DrainBatch.process_with_drain(
          {:worker_crashed, worker.task_id, attempt_id, reason},
          state
        )
    end
  end

  @impl true
  def handle_info(:enter_drain, state) do
    {:noreply, state |> Effects.cancel_all_wake_timers() |> Idle.cancel_idle_timer()}
  end

  @impl true
  def handle_info({:idle_timeout, token}, %{idle_timer: {_, token}} = state) do
    state = %{state | idle_timer: nil}

    if Idle.unloadable?(state) do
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

  @impl true
  def handle_info({:stop_storage_failed, io_err}, state) do
    {:stop, {:shutdown, {:storage_failed, io_err}}, %{state | storage_failed: true}}
  end

  @impl true
  def handle_info({:code_subagent_cleaned, incarnation, records}, state) do
    next = H.Session.CodeMode.LiveSubagents.cleaned(incarnation, records, state)
    {:noreply, Idle.update_idle_timer(next)}
  end

  @impl true
  def handle_info(:code_subagent_cleanup, state) do
    next = H.Session.CodeMode.LiveSubagents.cleanup(state)
    {:noreply, Idle.update_idle_timer(next)}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    state = H.Session.CodeMode.Signals.close(state)
    State.terminate_all_workers(state)
    State.release_all_leases(state)

    if reason != {:shutdown, :idle_unload} and Recovery.clean_shutdown_reason?(reason) and
         not state.storage_failed do
      Recovery.persist_clean_close(state)
    end

    Storage.close(state.store)
    :ok
  end

  # Private call router

  defp dispatch_call({:mark_forked, source_id}, _from, state) do
    H.Session.Server.HarnessChange.mark_forked(state, source_id)
  end

  defp dispatch_call({:change_harness, harness_id}, _from, state) do
    H.Session.Server.HarnessChange.change(state, harness_id)
  end

  defp dispatch_call({:workspace_tool, request}, _from, state) do
    {reply, next_state} = H.Session.Server.Commands.Workspace.handle_tool(request, state)
    {:reply, reply, next_state}
  end

  defp dispatch_call({:command, cmd}, from, state) do
    DrainBatch.process_with_drain({:command, from, cmd}, state)
  end

  defp dispatch_call({:deliver_signal, params}, from, state) do
    DrainBatch.process_with_drain({:deliver_signal, from, params}, state)
  end

  defp dispatch_call({:abort_all, reason}, from, state) do
    DrainBatch.process_with_drain({:abort_all, from, reason}, state)
  end

  defp dispatch_call({:seed_entries, cid, entries}, from, state) do
    DrainBatch.process_with_drain({:seed_entries, from, cid, entries}, state)
  end

  defp dispatch_call(query, _from, state) do
    Queries.handle_query(query, state)
  end
end
