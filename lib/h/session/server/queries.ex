defmodule H.Session.Server.Queries do
  @moduledoc false

  alias H.{Document, Storage}
  alias H.Session.Server.{State, Stream, Submissions}
  alias H.Session.Tree

  @spec handle_query(term(), map()) :: {:reply, term(), map()}
  def handle_query(:get_detail, state) do
    detail = %{
      session_meta: state.session_meta,
      seq: state.idle_resume_seq || state.seq,
      cwd_exists: State.cwd_available?(state),
      conversations: state.conversations |> Map.values() |> Enum.sort_by(& &1.id),
      tasks: state.tasks |> Map.values() |> Enum.sort_by(& &1.id)
    }

    {:reply, {:ok, detail}, state}
  end

  def handle_query(:get_tree, state) do
    case Storage.list_entries(state.store) do
      {:ok, entries, next_store} ->
        {conversations, nodes, truncated} =
          Tree.build_native(state.conversations, entries)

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

  def handle_query(:idle, state), do: {:reply, not State.session_active?(state), state}

  def handle_query(:drained, state), do: {:reply, map_size(state.workers) == 0, state}

  def handle_query(:active_worker_count, state), do: {:reply, map_size(state.workers), state}

  def handle_query(:max_worker_remaining_ms, state) do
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

  def handle_query(:get_seq, state) do
    {:reply, {:ok, state.idle_resume_seq || state.seq}, state}
  end

  def handle_query({:get_conversation_model, cid}, state) do
    if Map.has_key?(state.conversations, cid) do
      {:reply, {:ok, get_in(state.docs, [cid, "agent", "model"])}, state}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def handle_query({:scan_entries, cid, query}, state) do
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

  def handle_query({:snapshot_or_replay, cid, last_event_id, subscriber}, state) do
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

  def handle_query({:get_submission_outcome, request_id, watcher}, state) do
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

  def handle_query({:verify_visible_entry, cid, entry_id}, state) do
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

  def handle_query({:export_branch, cid, at_entry_id}, state) do
    if Map.has_key?(state.conversations, cid) do
      case do_export_branch(state, cid, at_entry_id) do
        {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
        {:error, reason, next_state} -> {:reply, {:error, reason}, next_state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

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

        case Document.fork_docs(state.store, cid, at_entry.seq,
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
