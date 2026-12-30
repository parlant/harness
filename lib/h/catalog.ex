defmodule H.Catalog do
  @moduledoc """
  Server-owned session metadata index (`<data_dir>/catalog/sessions.json`)
  backed by a `:protected` ETS table for lock-free concurrent reads.

  `H.Catalog` never opens `<data_dir>/sessions/<session_id>/` directly and
  never wakes unloaded sessions on read.
  """

  use GenServer

  alias H.Catalog.{DirectoryIndex, Store, Triage, Wire}

  @default_table :h_catalog
  @default_registry H.Registry

  @doc """
  Starts the catalog process.

  Options:
    * `:data_dir` (required) - root storage directory
    * `:name` - GenServer registration name (default `H.Catalog`, pass `nil` for unnamed)
    * `:table` - ETS table name (default `:h_catalog`)
    * `:pubsub` - `Registry` name for `:catalog` topic broadcasts (default `H.PubSub`, pass `nil` to disable)
    * `:registry` - `Registry` name for live session lookup (default `H.Registry`, pass `nil` to disable)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    _data_dir = Keyword.fetch!(opts, :data_dir)
    gen_opts = if name = Keyword.get(opts, :name, __MODULE__), do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Returns `true` when the catalog entry represents a root session (`parent == nil`)."
  @spec root_session?(map()) :: boolean()
  defdelegate root_session?(entry), to: DirectoryIndex

  @doc "Formats a catalog entry into the wire-level `SessionSummary` map."
  @spec wire_session(map(), keyword()) :: map()
  defdelegate wire_session(entry, opts \\ []), to: Wire

  @doc "Formats a list of catalog entries into `SessionSummary` wire maps with batched probes."
  @spec wire_sessions([map()], keyword()) :: [map()]
  defdelegate wire_sessions(entries, opts \\ []), to: Wire

  @doc "Returns an atomic catalog snapshot (`%{seq: pos_integer(), sessions: [map()]}`)."
  @spec snapshot(GenServer.server()) :: %{seq: pos_integer(), sessions: [map()]}
  def snapshot(server \\ __MODULE__) do
    GenServer.call(server, :snapshot)
  end

  @doc "Sanitizes an optional activity label to at most 120 printable characters."
  @spec sanitize_activity_label(term()) :: nil | String.t()
  defdelegate sanitize_activity_label(val), to: Wire

  @doc "Lists all catalog entries directly from ETS, sorted by `updated_at` descending."
  @spec list_sessions(atom()) :: [map()]
  defdelegate list_sessions(table \\ @default_table), to: DirectoryIndex

  @doc "Lists catalog entries directly from ETS scoped to `{env_id, cwd}`."
  @spec list_sessions_for_cwd(String.t() | nil, String.t(), keyword()) :: [map()]
  defdelegate list_sessions_for_cwd(env_id, cwd, opts \\ []), to: DirectoryIndex

  @doc false
  @spec workspace_child_counts(String.t(), String.t(), atom()) ::
          %{optional(String.t()) => {non_neg_integer(), non_neg_integer(), non_neg_integer()}}
  defdelegate workspace_child_counts(env_id, parent, table), to: DirectoryIndex

  @doc "Annotates directory entry maps in a single pass over ETS for `env_id`."
  @spec annotate_directories(String.t() | nil, [map()], keyword()) :: [map()]
  defdelegate annotate_directories(env_id, dir_entries, opts \\ []), to: DirectoryIndex

  @doc "Looks up a single session entry directly from ETS."
  @spec get_session(String.t(), atom()) :: {:ok, map()} | {:error, :not_found}
  defdelegate get_session(session_id, table \\ @default_table), to: DirectoryIndex

  @doc "Inserts or merges server-owned session metadata and persists to ETS and disk atomically."
  @spec put_session(GenServer.server(), map()) :: {:ok, map()} | {:error, String.t()}
  def put_session(server \\ __MODULE__, attrs) when is_map(attrs) do
    GenServer.call(server, {:put_session, attrs})
  end

  @doc false
  @spec publish_archive(GenServer.server(), map(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def publish_archive(server, attrs, staged_path) do
    GenServer.call(server, {:publish_archive, attrs, staged_path}, 60_000)
  end

  @doc "Creates an identity without overwriting a concurrently created session."
  @spec insert_session(GenServer.server(), map()) ::
          {:ok, map()} | {:existing, map()} | {:error, String.t()}
  def insert_session(server, attrs) when is_map(attrs) do
    GenServer.call(server, {:insert_session, attrs})
  end

  @doc "Updates the harness index after an empty session's store commits its profile change."
  @spec set_harness(GenServer.server(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found}
  def set_harness(server, session_id, harness_id)
      when is_binary(session_id) and is_binary(harness_id) do
    GenServer.call(server, {:set_harness, session_id, harness_id})
  end

  @doc "Applies worker-owned runtime updates without overwriting server-owned fields."
  @spec report_runtime(GenServer.server(), String.t(), map()) ::
          {:ok, map()} | {:error, :not_found}
  def report_runtime(server \\ __MODULE__, session_id, runtime_fields)
      when is_binary(session_id) and is_map(runtime_fields) do
    GenServer.call(server, {:report_runtime, session_id, runtime_fields})
  end

  @doc false
  @spec safe_report_runtime(GenServer.server() | nil, String.t(), map()) ::
          {:ok, map()} | {:error, :not_found | :catalog_unavailable}
  def safe_report_runtime(nil, _session_id, _runtime_fields), do: {:error, :catalog_unavailable}

  def safe_report_runtime(server, session_id, runtime_fields)
      when is_binary(session_id) and is_map(runtime_fields) do
    report_runtime(server, session_id, runtime_fields)
  catch
    :exit, _ -> {:error, :catalog_unavailable}
  end

  @doc false
  @spec backfill_branches(GenServer.server(), map()) :: :ok
  def backfill_branches(server, summaries) when is_map(summaries) do
    GenServer.call(server, {:backfill_branches, summaries}, 60_000)
  end

  @doc "Marks a session as quarantined (`status: \"quarantined\"`, `active: false`)."
  @spec quarantine(GenServer.server(), String.t(), term()) ::
          {:ok, map()} | {:error, :not_found}
  def quarantine(server \\ __MODULE__, session_id, reason) when is_binary(session_id) do
    GenServer.call(server, {:quarantine, session_id, reason})
  end

  @doc false
  @spec safe_quarantine(GenServer.server() | nil, String.t(), term()) ::
          {:ok, map()} | {:error, :not_found | :catalog_unavailable}
  def safe_quarantine(nil, _session_id, _reason), do: {:error, :catalog_unavailable}

  def safe_quarantine(server, session_id, reason) when is_binary(session_id) do
    quarantine(server, session_id, reason)
  catch
    :exit, _ -> {:error, :catalog_unavailable}
  end

  @doc "Updates catalog triage metadata (`needs_attention` and/or `tags`) without waking the session."
  @spec set_triage(GenServer.server(), String.t(), map()) ::
          {:ok, map()} | {:error, :not_found | {:conflict, String.t()} | String.t()}
  def set_triage(server \\ __MODULE__, session_id, attrs)
      when is_binary(session_id) and is_map(attrs) do
    GenServer.call(server, {:set_triage, session_id, attrs})
  end

  @doc "Updates one branch's catalog-only name, archive flag, or read flag."
  @spec set_branch_triage(GenServer.server(), String.t(), pos_integer(), map()) ::
          {:ok, map()} | {:error, :not_found | {:conflict, String.t()} | String.t()}
  def set_branch_triage(server, session_id, cid, attrs)
      when is_binary(session_id) and is_integer(cid) and is_map(attrs) do
    GenServer.call(server, {:set_branch_triage, session_id, cid, attrs})
  end

  @doc "Archives or unarchives a session in the catalog without waking it."
  @spec set_archived(GenServer.server(), String.t(), boolean(), keyword()) ::
          {:ok, map()} | {:error, :not_found | {:conflict, String.t()}}
  def set_archived(server \\ __MODULE__, session_id, archived?, opts \\ [])
      when is_binary(session_id) and is_boolean(archived?) and is_list(opts) do
    GenServer.call(server, {:set_archived, session_id, archived?, opts})
  end

  @doc false
  @spec safe_set_archived(GenServer.server() | nil, String.t(), boolean(), keyword()) ::
          {:ok, map()} | {:error, :not_found | :catalog_unavailable | {:conflict, String.t()}}
  def safe_set_archived(server, session_id, archived?, opts \\ [])
  def safe_set_archived(nil, _session_id, _archived?, _opts), do: {:error, :catalog_unavailable}

  def safe_set_archived(server, session_id, archived?, opts)
      when is_binary(session_id) and is_boolean(archived?) and is_list(opts) do
    set_archived(server, session_id, archived?, opts)
  catch
    :exit, _ -> {:error, :catalog_unavailable}
  end

  @doc "Broadcasts a fresh `:catalog` upsert reflecting live computed fields (`loaded`, `cwd_exists`)."
  @spec broadcast_live_state(GenServer.server(), String.t()) :: :ok
  def broadcast_live_state(server \\ __MODULE__, session_id) when is_binary(session_id) do
    GenServer.call(server, {:broadcast_live_state, session_id})
  end

  @doc false
  @spec safe_broadcast_live_state(GenServer.server() | nil, String.t()) :: :ok
  def safe_broadcast_live_state(nil, _session_id), do: :ok

  def safe_broadcast_live_state(server, session_id) when is_binary(session_id) do
    broadcast_live_state(server, session_id)
  catch
    :exit, _ -> :ok
  end

  @doc "Deletes a session entry from ETS and disk atomically."
  @spec delete_session(GenServer.server(), String.t()) :: :ok
  def delete_session(server \\ __MODULE__, session_id) when is_binary(session_id) do
    GenServer.call(server, {:delete_session, session_id})
  end

  @impl true
  def init(opts) do
    data_dir = opts |> Keyword.fetch!(:data_dir) |> Path.expand()
    table_name = Keyword.get(opts, :table, @default_table)
    pubsub = Keyword.get(opts, :pubsub, H.PubSub)
    registry = Keyword.get(opts, :registry, @default_registry)

    catalog_dir = Path.join(data_dir, "catalog")
    File.mkdir_p!(data_dir)
    File.chmod!(data_dir, 0o700)
    File.mkdir_p!(catalog_dir)
    File.chmod!(catalog_dir, 0o700)

    table = :ets.new(table_name, [:set, :protected, :named_table, read_concurrency: true])
    file_path = Path.join(catalog_dir, "sessions.json")
    entries = Store.load_sessions!(file_path)

    Enum.each(entries, fn {session_id, entry} ->
      :ets.insert(table, {session_id, entry})
    end)

    {:ok,
     %{
       table: table,
       file_path: file_path,
       entries: entries,
       pubsub: pubsub,
       registry: registry,
       seq: 1
     }}
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    sessions =
      state.entries
      |> Map.values()
      |> Enum.sort_by(&{&1.updated_at || 0, &1.session_id}, :desc)

    {:reply, %{seq: state.seq, sessions: sessions}, state}
  end

  def handle_call({:publish_archive, attrs, staged}, _from, state) do
    sid = attrs.session_id

    case Triage.prepare_publish_archive(state.entries, attrs) do
      {:unchanged, status} ->
        {:reply, {:ok, status}, state}

      {:error, _} = error ->
        {:reply, error, state}

      {:stage, entry, gen, old} ->
        dir = Path.dirname(staged)
        dest = H.Archive.path(dir, sid, gen)

        case File.rename(staged, dest) do
          :ok ->
            next_state = commit_entry(state, sid, entry)
            if old, do: File.rm(H.Archive.path(dir, sid, old.generation))
            {:reply, {:ok, if(old, do: "updated", else: "created")}, next_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({operation, attrs}, _from, state)
      when operation in [:put_session, :insert_session] do
    case Triage.validate_put_attrs(attrs) do
      {:ok, validated} ->
        now = System.system_time(:millisecond)
        session_id = validated.session_id
        existing = Map.get(state.entries, session_id)

        if operation == :insert_session and existing do
          {:reply, {:existing, existing}, state}
        else
          entry = Triage.build_entry(existing, validated, now)
          {:reply, {:ok, entry}, commit_entry(state, session_id, entry)}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:set_harness, session_id, harness_id}, _from, state) do
    case Map.fetch(state.entries, session_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, %{harness_id: ^harness_id} = existing} ->
        {:reply, {:ok, existing}, state}

      {:ok, existing} ->
        updated = %{existing | harness_id: harness_id}
        {:reply, {:ok, updated}, commit_entry(state, session_id, updated)}
    end
  end

  def handle_call({:report_runtime, session_id, runtime_fields}, _from, state) do
    case Map.fetch(state.entries, session_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, existing} ->
        case Triage.apply_runtime(existing, runtime_fields, System.system_time(:millisecond)) do
          {:changed, updated} ->
            {:reply, {:ok, updated}, commit_entry(state, session_id, updated)}

          :unchanged ->
            {:reply, {:ok, existing}, state}
        end
    end
  end

  def handle_call({:backfill_branches, summaries}, _from, state) do
    updated = Triage.backfill_entries(state.entries, summaries)

    if updated == [] do
      {:reply, :ok, state}
    else
      entries = Enum.reduce(updated, state.entries, &Map.put(&2, &1.session_id, &1))
      Store.persist_entries!(state.file_path, entries)
      :ets.insert(state.table, Enum.map(updated, &{&1.session_id, &1}))

      seq =
        updated
        |> Enum.reject(&(&1.branches == []))
        |> Enum.reduce(state.seq, fn entry, seq ->
          Wire.broadcast_upsert(state.pubsub, state.registry, seq + 1, entry)
          seq + 1
        end)

      {:reply, :ok, %{state | entries: entries, seq: seq}}
    end
  end

  def handle_call({:quarantine, session_id, reason}, _from, state) do
    case Map.fetch(state.entries, session_id) do
      :error ->
        {:reply, {:error, :not_found}, state}

      {:ok, existing} ->
        case Triage.quarantine_entry(existing, reason, System.system_time(:millisecond)) do
          {:changed, updated} ->
            {:reply, {:ok, updated}, commit_entry(state, session_id, updated)}

          :unchanged ->
            {:reply, {:ok, existing}, state}
        end
    end
  end

  def handle_call({:set_triage, session_id, attrs}, _from, state) do
    case Triage.set_triage(state.entries, session_id, attrs, System.system_time(:millisecond)) do
      {:ok, {:changed, updated}} ->
        {:reply, {:ok, updated}, commit_entry(state, session_id, updated)}

      {:ok, {:unchanged, existing}} ->
        {:reply, {:ok, existing}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:set_branch_triage, session_id, cid, attrs}, _from, state) do
    case Triage.set_branch_triage(
           state.entries,
           session_id,
           cid,
           attrs,
           System.system_time(:millisecond)
         ) do
      {:ok, {:changed, updated}} ->
        {:reply, {:ok, updated}, commit_entry(state, session_id, updated)}

      {:ok, {:unchanged, existing}} ->
        {:reply, {:ok, existing}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:set_archived, session_id, archived?, opts}, _from, state) do
    case Triage.set_archived(
           state.entries,
           session_id,
           archived?,
           opts,
           System.system_time(:millisecond)
         ) do
      {:ok, {:changed, updated}} ->
        {:reply, {:ok, updated}, commit_entry(state, session_id, updated)}

      {:ok, {:unchanged, existing}} ->
        {:reply, {:ok, existing}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:broadcast_live_state, session_id}, _from, state) do
    case Map.fetch(state.entries, session_id) do
      {:ok, entry} ->
        next_seq = state.seq + 1
        Wire.broadcast_upsert(state.pubsub, state.registry, next_seq, entry)
        {:reply, :ok, %{state | seq: next_seq}}

      :error ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:delete_session, session_id}, _from, state) do
    entries = Map.delete(state.entries, session_id)

    if map_size(entries) != map_size(state.entries) do
      Store.persist_entries!(state.file_path, entries)
      :ets.delete(state.table, session_id)
      next_seq = state.seq + 1
      Wire.broadcast_removed(state.pubsub, next_seq, session_id)
      {:reply, :ok, %{state | entries: entries, seq: next_seq}}
    else
      {:reply, :ok, state}
    end
  end

  defp commit_entry(state, session_id, entry) do
    entries = Map.put(state.entries, session_id, entry)
    Store.persist_entries!(state.file_path, entries)
    :ets.insert(state.table, {session_id, entry})
    next_seq = state.seq + 1
    Wire.broadcast_upsert(state.pubsub, state.registry, next_seq, entry)
    %{state | entries: entries, seq: next_seq}
  end
end
