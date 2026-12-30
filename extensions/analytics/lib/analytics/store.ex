defmodule Extensions.Analytics.Store do
  @moduledoc """
  Supervised ETS + disk-backed analytics index store (`index.v1.etf`).

  Owns a `:public` ETS cache for fast queries, persists incremental session
  summaries keyed by `session_id` with `Scanner.fingerprint/2`, responds to
  advisory `mark_dirty/1` updates from `Extensions.Analytics.Observer`, and
  provides a read-only direct scan fallback when `Store` is not running (e.g.
  in lightweight LiveView unit tests).
  """

  use GenServer

  alias Extensions.Analytics.{Query, Scanner}

  @default_table :h_analytics_index
  @default_batch_size 25
  @default_sync_interval_ms 5_000
  @index_version 1

  @doc """
  Starts the supervised analytics index `Store` `GenServer`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    _data_dir = Keyword.fetch!(opts, :data_dir)
    gen_opts = if name = Keyword.get(opts, :name, __MODULE__), do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Marks `session_id` dirty so the next sync pass rescans it. Safe no-op when
  `Store` is not running.
  """
  @spec mark_dirty(String.t(), GenServer.server()) :: :ok
  def mark_dirty(session_id, server \\ __MODULE__)

  def mark_dirty(session_id, server) when is_binary(session_id) do
    if not is_nil(server) do
      GenServer.cast(server, {:mark_dirty, session_id})
    end

    :ok
  end

  @doc """
  Triggers a synchronous incremental index refresh against disk/catalog.
  """
  @spec sync_now(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def sync_now(server \\ __MODULE__)

  def sync_now(server) do
    GenServer.call(server, :sync_now, 60_000)
  catch
    :exit, _ -> {:error, :offline}
  end

  @doc """
  Queries analytics using `filters` (`window`, `source`, `subsessions`,
  `provider`, `model`, `cwd`, `cache`, `sort_by`, `sort_dir`).

  Uses the running `Store` ETS table when available (or reads/scans directly
  without starting `Store` when `opts[:data_dir]` is supplied and `Store` is
  not running).
  """
  @spec query(map(), keyword()) :: map()
  def query(filters \\ %{}, opts \\ [])

  def query(filters, opts) when is_map(filters) and is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    explicit_table = Keyword.get(opts, :table)
    table = explicit_table || @default_table
    sync? = Keyword.get(opts, :sync, false)

    if sync?, do: _ = sync_now(server)

    summaries =
      cond do
        not is_nil(explicit_table) and :ets.whereis(explicit_table) != :undefined ->
          read_ets_summaries(explicit_table)

        server == __MODULE__ and :ets.whereis(table) != :undefined and
            ets_live_owner?(table, server) ->
          read_ets_summaries(table)

        ets_table = call_store_or_nil(server, :table, 5_000) ->
          read_ets_summaries(ets_table)

        is_atom(table) and :ets.whereis(table) != :undefined ->
          read_ets_summaries(table)

        is_binary(data_dir = Keyword.get(opts, :data_dir)) ->
          direct_scan_summaries(data_dir, opts)

        true ->
          []
      end

    Query.run(summaries, filters, opts)
  end

  @doc """
  Returns current index sync stats (`status`, `total`, `scanned`, `errors`).
  """
  @spec stats(GenServer.server(), keyword()) :: map()
  def stats(server \\ __MODULE__, opts \\ [])

  def stats(server, opts) when is_list(opts) do
    table = Keyword.get(opts, :table, @default_table)

    cond do
      server == __MODULE__ and is_atom(table) and :ets.whereis(table) != :undefined and
          ets_live_owner?(table, server) ->
        case lookup_ets_meta(table) do
          %{stats: stats} when is_map(stats) -> stats
          _ -> offline_stats()
        end

      true ->
        case call_store_or_nil(server, :stats, 5_000) do
          stats when is_map(stats) -> stats
          _ -> offline_stats()
        end
    end
  end

  @doc """
  Returns the full turn + tool waterfall for `session_id` without waking
  `H.Session.Server`.
  """
  @spec inspect_session(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def inspect_session(session_id, opts \\ [])

  def inspect_session(session_id, opts) when is_binary(session_id) and is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    table = Keyword.get(opts, :table, @default_table)

    data_dir =
      case Keyword.get(opts, :data_dir) do
        dir when is_binary(dir) ->
          dir

        _ ->
          cond do
            server == __MODULE__ and is_atom(table) and :ets.whereis(table) != :undefined and
                ets_live_owner?(table, server) ->
              case lookup_ets_meta(table) do
                %{data_dir: dir} when is_binary(dir) -> dir
                _ -> call_store_or_nil(server, :data_dir, 5_000)
              end

            true ->
              call_store_or_nil(server, :data_dir, 5_000)
          end
      end

    if is_binary(data_dir) do
      Scanner.inspect_session(data_dir, session_id, opts)
    else
      {:error, :missing_data_dir}
    end
  end

  # GenServer callbacks

  @impl true
  def init(opts) do
    data_dir = opts |> Keyword.fetch!(:data_dir) |> Path.expand()
    table_name = Keyword.get(opts, :table, @default_table)
    catalog_table = Keyword.get(opts, :catalog_table, :h_catalog)
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)
    sync_interval_ms = Keyword.get(opts, :sync_interval_ms, @default_sync_interval_ms)
    auto_sync = Keyword.get(opts, :auto_sync, true)

    state_dir = Path.join([data_dir, "extensions_state", "analytics"])
    File.mkdir_p!(state_dir)
    index_path = Path.join(state_dir, "index.v1.etf")

    table =
      case :ets.whereis(table_name) do
        :undefined ->
          :ets.new(table_name, [:set, :public, :named_table, read_concurrency: true])

        existing ->
          :ets.delete_all_objects(existing)
          existing
      end

    cached = load_index_etf(index_path)

    initial_stats = %{
      status: :ready,
      total: map_size(cached),
      cached: map_size(cached),
      scanned: 0,
      pruned: 0,
      errors: 0,
      synced_at: nil
    }

    state = %{
      data_dir: data_dir,
      table: table,
      table_name: table_name,
      catalog_table: catalog_table,
      index_path: index_path,
      batch_size: max(1, batch_size),
      sync_interval_ms: sync_interval_ms,
      sync_timer_ref: nil,
      sync_gen: 0,
      dirty: MapSet.new(),
      last_sync_stats: initial_stats
    }

    rows =
      Enum.map(cached, fn {sid, {fp, summary}} -> {sid, fp, summary} end)

    :ets.insert(table, [ets_meta_row(state) | rows])

    if auto_sync do
      send(self(), :initial_sync)
    end

    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.sync_timer_ref, do: Process.cancel_timer(state.sync_timer_ref)
    :ok
  end

  @impl true
  def handle_cast({:mark_dirty, session_id}, state) do
    next_state = %{state | dirty: MapSet.put(state.dirty, session_id)}
    publish_ets_meta(next_state)
    {:noreply, next_state}
  end

  @impl true
  def handle_call(:table, _from, state) do
    {:reply, state.table, state}
  end

  @impl true
  def handle_call(:data_dir, _from, state) do
    {:reply, state.data_dir, state}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply, Map.put(state.last_sync_stats, :dirty, MapSet.size(state.dirty)), state}
  end

  @impl true
  def handle_call(:sync_now, _from, state) do
    next_state = run_incremental_sync(%{state | sync_gen: state.sync_gen + 1}, :full)
    {:reply, {:ok, next_state.last_sync_stats}, next_state}
  end

  @impl true
  def handle_info(:initial_sync, state) do
    next_state =
      %{state | sync_gen: state.sync_gen + 1}
      |> run_incremental_sync(:batched)
      |> schedule_tick()

    {:noreply, next_state}
  end

  @impl true
  def handle_info(:tick_sync, state) do
    next_state =
      %{state | sync_timer_ref: nil, sync_gen: state.sync_gen + 1}
      |> run_incremental_sync(:batched)
      |> schedule_tick()

    {:noreply, next_state}
  end

  @impl true
  def handle_info({:continue_sync, gen}, %{sync_gen: gen} = state) do
    {:noreply, run_incremental_sync(state, :batched)}
  end

  @impl true
  def handle_info({:continue_sync, _stale_gen}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # Sync internals

  defp schedule_tick(%{sync_interval_ms: ms} = state) when is_integer(ms) and ms > 0 do
    if state.sync_timer_ref, do: Process.cancel_timer(state.sync_timer_ref)
    ref = Process.send_after(self(), :tick_sync, ms)
    %{state | sync_timer_ref: ref}
  end

  defp schedule_tick(state), do: state

  defp run_incremental_sync(state, mode) when mode in [:full, :batched] do
    catalog_entries =
      Scanner.discover_catalog(state.data_dir, catalog_table: state.catalog_table)

    catalog_ids = MapSet.new(catalog_entries, & &1.session_id)
    pruned = prune_removed_entries(state.table, catalog_ids)
    limit = if mode == :full, do: :infinity, else: state.batch_size

    # Prioritize explicitly dirty sessions before cold/stale fingerprint checks.
    ordered_entries =
      Enum.sort_by(catalog_entries, fn entry ->
        if MapSet.member?(state.dirty, entry.session_id), do: 0, else: 1
      end)

    {scanned, errors, remaining_dirty, more_pending?} =
      Enum.reduce_while(ordered_entries, {0, 0, state.dirty, false}, fn entry,
                                                                        {scan_acc, err_acc,
                                                                         dirty_acc, _more?} ->
        sid = entry.session_id
        fp = Scanner.fingerprint(state.data_dir, entry)
        dirty? = MapSet.member?(dirty_acc, sid)

        needs_scan? =
          dirty? or
            case :ets.lookup(state.table, sid) do
              [{^sid, ^fp, _summary}] -> false
              _ -> true
            end

        cond do
          not needs_scan? ->
            {:cont, {scan_acc, err_acc, dirty_acc, false}}

          limit != :infinity and scan_acc + err_acc >= limit ->
            {:halt, {scan_acc, err_acc, dirty_acc, true}}

          true ->
            case Scanner.scan_session(state.data_dir, entry) do
              {:ok, summary} ->
                :ets.insert(state.table, {sid, fp, summary})
                {:cont, {scan_acc + 1, err_acc, MapSet.delete(dirty_acc, sid), false}}

              {:error, :enoent} ->
                {:cont, {scan_acc, err_acc + 1, MapSet.delete(dirty_acc, sid), false}}

              {:error, _reason} ->
                next_dirty =
                  if dirty? and File.dir?(Path.join([state.data_dir, "sessions", sid])) do
                    dirty_acc
                  else
                    MapSet.delete(dirty_acc, sid)
                  end

                {:cont, {scan_acc, err_acc + 1, next_dirty, false}}
            end
        end
      end)

    if scanned > 0 or pruned > 0 do
      persist_index_etf(state.index_path, state.table)
    end

    if mode == :batched and more_pending? do
      send(self(), {:continue_sync, state.sync_gen})
    end

    stats = %{
      status: :ready,
      total: length(catalog_entries),
      cached: count_ets_summaries(state.table),
      scanned: scanned,
      pruned: pruned,
      errors: errors,
      synced_at: System.system_time(:millisecond)
    }

    next_state = %{state | dirty: remaining_dirty, last_sync_stats: stats}
    publish_ets_meta(next_state)
    next_state
  end

  defp prune_removed_entries(table, live_ids) do
    :ets.foldl(
      fn
        {sid, _fp, _summary}, acc when is_binary(sid) ->
          if MapSet.member?(live_ids, sid) do
            acc
          else
            :ets.delete(table, sid)
            acc + 1
          end

        _meta, acc ->
          acc
      end,
      0,
      table
    )
  end

  defp read_ets_summaries(table) do
    :ets.foldl(
      fn
        {sid, _fp, summary}, acc when is_binary(sid) -> [summary | acc]
        _meta, acc -> acc
      end,
      [],
      table
    )
  rescue
    ArgumentError -> []
  end

  defp count_ets_summaries(table) do
    :ets.foldl(
      fn
        {sid, _fp, _summary}, acc when is_binary(sid) -> acc + 1
        _meta, acc -> acc
      end,
      0,
      table
    )
  end

  defp direct_scan_summaries(data_dir, opts) do
    data_dir
    |> Scanner.discover_catalog(opts)
    |> Enum.reduce([], fn entry, acc ->
      case Scanner.scan_session(data_dir, entry) do
        {:ok, summary} -> [summary | acc]
        {:error, _} -> acc
      end
    end)
    |> Enum.reverse()
  end

  defp load_index_etf(path) do
    case File.read(path) do
      {:ok, bin} ->
        try do
          case :erlang.binary_to_term(bin, [:safe]) do
            %{version: @index_version, entries: entries} when is_map(entries) -> entries
            _ -> %{}
          end
        rescue
          ArgumentError -> %{}
        end

      _ ->
        %{}
    end
  end

  defp persist_index_etf(path, table) do
    entries =
      :ets.foldl(
        fn
          {sid, fp, summary}, acc when is_binary(sid) -> Map.put(acc, sid, {fp, summary})
          _meta, acc -> acc
        end,
        %{},
        table
      )

    payload = :erlang.term_to_binary(%{version: @index_version, entries: entries})
    tmp = path <> ".tmp.#{System.unique_integer([:positive])}"
    File.mkdir_p!(Path.dirname(path))

    with :ok <- File.write(tmp, payload),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      err ->
        File.rm(tmp)
        err
    end
  end

  defp publish_ets_meta(state) do
    :ets.insert(state.table, ets_meta_row(state))
  end

  defp ets_meta_row(state) do
    {:__meta__,
     %{
       owner: self(),
       data_dir: state.data_dir,
       stats: Map.put(state.last_sync_stats, :dirty, MapSet.size(state.dirty))
     }}
  end

  defp lookup_ets_meta(table) do
    case :ets.lookup(table, :__meta__) do
      [{:__meta__, meta}] when is_map(meta) -> meta
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp ets_live_owner?(table, server) do
    expected_pid =
      cond do
        is_pid(server) -> server
        is_atom(server) -> Process.whereis(server)
        true -> nil
      end

    case lookup_ets_meta(table) do
      %{owner: pid} when is_pid(pid) and pid == expected_pid -> Process.alive?(pid)
      _ -> false
    end
  end

  defp offline_stats do
    %{status: :offline, total: 0, cached: 0, dirty: 0, errors: 0}
  end

  defp call_store_or_nil(nil, _msg, _timeout), do: nil

  defp call_store_or_nil(server, msg, timeout) do
    GenServer.call(server, msg, timeout)
  catch
    :exit, _ -> nil
  end
end
