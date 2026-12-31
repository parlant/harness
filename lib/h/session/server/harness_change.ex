defmodule H.Session.Server.HarnessChange do
  @moduledoc false

  alias H.{Catalog, Document, Harness, Storage}
  alias H.Daemon.Validation
  alias H.Session.Server.{Idle, State, Stream}

  @spec change(map(), String.t()) :: {:reply, term(), map()} | {:stop, term(), map()}
  def change(state, harness_id) do
    with {:ok, state} <- ensure_empty(state),
         {:ok, harness} <- Harness.resolve(harness_id, state.daemon_opts) do
      id = harness.id()

      if id == state.harness_id do
        {:reply, Catalog.get_session(state.session_id, state.catalog_table), state}
      else
        change_to(state, harness, id)
      end
    else
      {:error, :unknown_harness} ->
        {:reply, {:error, {:bad_request, "unknown harness: #{harness_id}"}}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @spec mark_forked(map(), String.t()) :: {:reply, term(), map()} | {:stop, term(), map()}
  def mark_forked(state, source_id) do
    if state.session_meta[:forked_from] do
      {:reply, :ok, state}
    else
      meta = Map.put(state.session_meta, :forked_from, source_id)

      case Storage.commit(state.store, [[{:put_session_meta, meta}]]) do
        {:ok, %{seqs: [seq]}, store} ->
          {:reply, :ok, %{state | store: store, seq: seq, session_meta: meta}}

        {:error, reason} ->
          {:stop, {:shutdown, {:storage_failed, reason}}, %{state | storage_failed: true}}
      end
    end
  end

  defp change_to(state, harness, id) do
    with {:ok, agent} <- bootstrap(harness, state),
         {:ok, tools} <- resolve_tools(harness, state) do
      meta =
        state.session_meta
        |> Map.delete("harness_id")
        |> Map.put(:harness_id, id)

      next_agent = Document.initial("agent", default_model: state.default_model)
      {next_agent, _} = Document.configure_agent(next_agent, agent)

      writes = [
        {:put_session_meta, meta},
        {:put_doc, {:conversation, 1, "agent"}, Document.wrap("agent", next_agent)}
      ]

      case Storage.commit(state.store, [writes]) do
        {:ok, %{seqs: [seq]}, store} ->
          next =
            state
            |> Map.merge(%{
              store: store,
              seq: seq,
              idle_resume_seq: nil,
              harness_id: id,
              session_meta: meta,
              tools: tools
            })
            |> State.put_doc(1, "agent", next_agent)

          next =
            Stream.broadcast_commit_frame(next, 1, seq, [], %{
              "agent" => [["replace", next_agent]]
            })

          # The session store is authoritative across crashes between this commit
          # and the catalog index update; Recovery reconciles the index on open.
          result = Catalog.set_harness(state.catalog, state.session_id, id)
          {:reply, result, Idle.update_idle_timer(next)}

        {:error, reason} ->
          {:stop, {:shutdown, {:storage_failed, reason}}, %{state | storage_failed: true}}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp ensure_empty(state) do
    with {:ok, entries, store} <- Storage.list_entries(state.store) do
      state = %{state | store: store}

      empty? =
        entries == [] and
          map_size(state.conversations) == 1 and
          match?(%{entry_ids: []}, state.conversations[1]) and
          map_size(state.tasks) == 0 and
          Enum.all?(state.recent_submissions, fn {_rid, sub} -> sub.kind == "workspace" end) and
          map_size(state.workers) == 0 and
          map_size(state.workspace_waits) == 0 and
          map_size(state.held_leases) == 0 and
          map_size(state.wake_timers) == 0 and
          map_size(state.signals["unconsumed"]) == 0 and
          map_size(state.signals["records"]) == 0 and
          Enum.all?(state.ephemeral, fn {_cid, eph} ->
            not eph.dirty and eph.pending_ops == [] and is_nil(eph.emit_timer) and
              is_nil(eph.flush_timer)
          end) and
          get_in(state.docs, [1, "inbox"]) == [] and
          get_in(state.docs, [1, "live"]) == %{} and
          is_nil(state.session_meta[:parent]) and
          is_nil(state.session_meta[:forked_from]) and
          not State.draining?(state) and
          catalog_change_allowed?(state)

      if empty?, do: {:ok, state}, else: {:error, {:conflict, "session is not empty"}}
    end
  end

  defp catalog_change_allowed?(state) do
    case Catalog.get_session(state.session_id, state.catalog_table) do
      {:ok, %{status: "ok", archived: false, parent: nil}} -> true
      _ -> false
    end
  end

  defp resolve_tools(harness, state) do
    opts = harness_opts(state)

    try do
      tools =
        case Keyword.fetch(state.daemon_opts, :explicit_tools) do
          {:ok, explicit} -> explicit
          :error -> harness.tools(opts)
        end
        |> State.resolve_tools()

      {:ok, tools}
    rescue
      _ -> {:error, :harness_unavailable}
    catch
      :exit, _ -> {:error, :harness_unavailable}
    end
  end

  defp bootstrap(harness, state) do
    opts = harness_opts(state)

    try do
      with {:ok, agent} when is_map(agent) <-
             harness.bootstrap_agent(state.execution_env, %{}, opts),
           {:ok, validated} <- Validation.validate_optional_agent(agent) do
        {:ok, validated}
      else
        _ -> {:error, :harness_unavailable}
      end
    rescue
      _ -> {:error, :harness_unavailable}
    catch
      :exit, _ -> {:error, :harness_unavailable}
    end
  end

  defp harness_opts(state) do
    opts =
      Keyword.put(
        state.daemon_opts,
        :session_depth,
        get_in(state.session_meta, [:parent, :depth]) || 0
      )

    case Keyword.fetch(opts, :explicit_tools) do
      {:ok, tools} -> Keyword.put(opts, :tools, tools)
      :error -> opts
    end
  end
end
