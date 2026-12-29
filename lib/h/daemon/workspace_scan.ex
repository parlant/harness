defmodule H.Daemon.WorkspaceScan do
  @moduledoc false
  use GenServer

  alias H.{Catalog, EnvRegistry, ExecutionEnv, Schema}
  alias H.Daemon.{Validation, Workspace}
  alias H.ExecutionEnv.Host.FileSystem

  @batch 64
  @max_visited 100_000
  @max_rows 5_000
  @max_row_bytes 2_000_000
  @max_deferred 10_000
  @scan_ms 5_000
  @max_workers 4
  @wait_ms 60_000
  @heartbeat_ms 1_000
  @demand_ms 5_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  # The caller runs the transport, never the scan. One frame may be outstanding;
  # returning {:halt, acc} from emit stops demand and closes the scan.
  def stream(query, state, emit, opts) when is_map(query) and is_function(emit, 2) do
    server = Keyword.get(opts, :workspace_scan, __MODULE__)

    case admit(server, query, opts) do
      {:ok, pid, ref} ->
        mon = Process.monitor(pid)

        consumer = %{
          pid: pid,
          ref: ref,
          mon: mon,
          emit: emit,
          deadline: System.monotonic_time(:millisecond) + @wait_ms
        }

        try do
          consume(consumer, state)
        after
          send(pid, {ref, :cancel})
          Process.demonitor(mon, [:flush])
        end

      {:error, reason} ->
        emit.(error(reason), state)
    end
  end

  @doc false
  def run_scan_worker(%{pool: pool, owner: owner, ref: ref, query: query, opts: opts}) do
    owner_mon = Process.monitor(owner)
    pool_mon = Process.monitor(pool)

    emit = fn frame ->
      send(owner, {ref, frame})

      receive do
        {^ref, :next} ->
          :ok

        {^ref, :cancel} ->
          throw({ref, :cancel})

        {:DOWN, mon, :process, _, _} when mon == owner_mon or mon == pool_mon ->
          throw({ref, :cancel})
      after
        @demand_ms -> throw({ref, :cancel})
      end
    end

    check = fn ->
      receive do
        {^ref, :cancel} ->
          throw({ref, :cancel})

        {:DOWN, mon, :process, _, _} when mon == owner_mon or mon == pool_mon ->
          throw({ref, :cancel})
      after
        0 -> :ok
      end
    end

    check.()

    result =
      with {:ok, env, scan_target} <- target(query, opts) do
        case env do
          {adapter, _} when adapter in [ExecutionEnv.Host, ExecutionEnv.Local] ->
            scanner =
              Keyword.get(opts, :workspace_scanner, %{
                open: &Scandir.open(&1, cache: true),
                next: &Scandir.next/2,
                close: &Scandir.close/1
              })

            scan(scanner, scan_target, opts, %{emit: emit, check: check})

          _ ->
            # No new remote/custom environment protocol in this slice.
            with {:ok, view} <-
                   Workspace.browse(query, Keyword.put(opts, :browse_include_cursor, true), & &1) do
              emit.(%{
                type: "opened",
                env_id: view.env_id,
                path: view.path,
                parent_path: view.parent_path
              })

              emit.(%{type: "directories", directories: view.directories})
              {:ok, view.next_cursor != nil}
            end
        end
      end

    check.()

    case result do
      {:ok, partial?} -> send(owner, {ref, %{type: "done", partial: partial?}})
      {:error, reason} -> send(owner, {ref, error(reason)})
    end
  catch
    {^ref, :cancel} -> :ok
  end

  @impl true
  def init(opts) do
    # Never let Workspace alone fill all dirty I/O schedulers. This is not a
    # guarantee against concurrent blocked calls from elsewhere in the VM.
    max = Keyword.get(opts, :max_workers, @max_workers)
    limit = min(max, max(:erlang.system_info(:dirty_io_schedulers) - 1, 0))
    {:ok, %{limit: limit, task_sup: opts[:task_sup], workers: MapSet.new()}}
  end

  @impl true
  def handle_call({:scan, query, opts}, {owner, _}, state) do
    if MapSet.size(state.workers) >= state.limit do
      {:reply, {:error, :busy}, state}
    else
      ref = make_ref()
      spec = %{pool: self(), owner: owner, ref: ref, query: query, opts: opts}
      {pid, mon} = start_scan_worker(state.task_sup, spec)
      {:reply, {:ok, pid, ref}, %{state | workers: MapSet.put(state.workers, mon)}}
    end
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    {:noreply, %{state | workers: MapSet.delete(state.workers, mon)}}
  end

  defp admit(server, query, opts) do
    GenServer.call(server, {:scan, query, opts})
  catch
    :exit, _ -> {:error, :workspace_unavailable}
  end

  defp start_scan_worker(task_sup, spec) when not is_nil(task_sup) do
    case Task.Supervisor.start_child(task_sup, __MODULE__, :run_scan_worker, [spec]) do
      {:ok, pid} -> {pid, Process.monitor(pid)}
      _ -> :erlang.spawn_opt(__MODULE__, :run_scan_worker, [spec], [:monitor])
    end
  catch
    :exit, _ -> :erlang.spawn_opt(__MODULE__, :run_scan_worker, [spec], [:monitor])
  end

  defp start_scan_worker(_task_sup, spec) do
    :erlang.spawn_opt(__MODULE__, :run_scan_worker, [spec], [:monitor])
  end

  defp consume(consumer, state) do
    wait = consumer.deadline - System.monotonic_time(:millisecond)

    if wait > 0 do
      await_frame(consumer, state, min(@heartbeat_ms, wait))
    else
      consumer.emit.(error(:timeout), state)
    end
  end

  defp await_frame(%{pid: pid, ref: ref, mon: mon} = consumer, state, wait) do
    receive do
      {^ref, %{type: type} = frame} when type in ["done", "error"] ->
        consumer.emit.(frame, state)

      {^ref, frame} ->
        with {:cont, state} <- consumer.emit.(frame, state) do
          send(pid, {ref, :next})
          consume(consumer, state)
        end

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        consumer.emit.(error(:workspace_unavailable), state)
    after
      wait ->
        if System.monotonic_time(:millisecond) >= consumer.deadline do
          consumer.emit.(error(:timeout), state)
        else
          with {:cont, state} <- consumer.emit.(%{type: "waiting"}, state) do
            consume(consumer, state)
          end
        end
    end
  end

  defp target(query, opts) do
    id = Schema.get_field(query, :env_id)
    id = if id in [nil, ""], do: "host", else: id
    raw = Schema.get_field(query, :path)

    hidden? =
      Validation.parse_bool_param(Schema.get_field(query, :include_hidden), false)

    with {:ok, env, desc} <- EnvRegistry.fetch_env(id, opts),
         raw = if(raw in [nil, ""], do: desc.default_cwd, else: raw),
         :ok <- validate_raw_scan_path(raw),
         {:ok, path} <- ExecutionEnv.resolve_path(env, raw) do
      {:ok, env, %{env_id: desc.id, path: path, hidden?: hidden?}}
    else
      {:error, :einval} -> {:error, :invalid_path}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_raw_scan_path(raw)
       when is_binary(raw) and byte_size(raw) <= 4096 do
    if String.valid?(raw), do: :ok, else: {:error, :invalid_path}
  end

  defp validate_raw_scan_path(_), do: {:error, :invalid_path}

  defp scan(scanner, %{env_id: id, path: path, hidden?: hidden?}, opts, %{
         emit: emit,
         check: check
       }) do
    with {:ok, cursor} <- scanner.open.(path) do
      try do
        check.()

        emit.(%{
          type: "opened",
          env_id: id,
          path: path,
          parent_path: if(path == "/", do: nil, else: Path.dirname(path))
        })

        counts =
          Catalog.workspace_child_counts(id, path, Keyword.get(opts, :catalog_table, :h_catalog))

        scan = %{
          scanner: scanner,
          cursor: cursor,
          path: path,
          hidden?: hidden?,
          emit: emit,
          check: check,
          counts: counts,
          visited: 0,
          emitted: 0,
          row_bytes: 0,
          deferred: [],
          deferred_count: 0,
          partial?: false,
          deadline: System.monotonic_time(:millisecond) + @scan_ms
        }

        with {:ok, scan, partial?} <- enumerate(scan) do
          {:ok, decorate(scan) or partial?}
        end
      after
        scanner.close.(cursor)
      end
    end
  end

  defp enumerate(scan) do
    scan.check.()

    if scan.visited >= @max_visited or scan.emitted >= @max_rows or expired?(scan) do
      {:ok, scan, true}
    else
      budget = min(@batch, @max_visited - scan.visited)

      with {:ok, items, status} <- scan.scanner.next.(scan.cursor, budget) do
        scan.check.()

        {dirs, deferred, skipped} =
          Enum.reduce(items, {[], [], false}, fn {name, kind}, {dirs, deferred, skipped} ->
            cond do
              kind not in [:directory, :unknown, :symlink] or
                  (not scan.hidden? and String.starts_with?(name, ".")) ->
                {dirs, deferred, skipped}

              not String.valid?(name) ->
                {dirs, deferred, true}

              kind == :directory ->
                row = row(scan, name, "dir")
                {[row | dirs], [{row, kind} | deferred], skipped}

              true ->
                {dirs, [{name, kind} | deferred], skipped}
            end
          end)

        # Do not allocate an unbounded speculative metadata backlog even on
        # filesystems that always return DT_UNKNOWN.
        {scan, rows, limited?} = add_rows(scan, Enum.reverse(dirs))
        publish(scan, rows)

        published = MapSet.new(rows, & &1.path)

        pending =
          deferred
          |> Enum.filter(fn
            {%{path: path}, :directory} -> MapSet.member?(published, path)
            _ -> true
          end)
          |> Enum.take(@max_deferred - scan.deferred_count)

        scan = %{
          scan
          | visited: scan.visited + budget,
            deferred: pending ++ scan.deferred,
            deferred_count: scan.deferred_count + length(pending),
            partial?: scan.partial? or skipped or length(pending) < length(deferred)
        }

        cond do
          limited? -> {:ok, scan, true}
          status == :eof -> {:ok, scan, scan.partial?}
          true -> enumerate(scan)
        end
      end
    end
  end

  # Publish d_type directories first, before any metadata can stall. Unknown
  # entries and markers are deferred and never prevent other views from browsing.
  defp decorate(scan) do
    scan.deferred
    |> Enum.reverse()
    |> Enum.chunk_every(@batch)
    |> Enum.reduce_while({scan, false}, fn entries, {scan, partial?} ->
      {scan, rows, partial?} =
        Enum.reduce_while(entries, {scan, [], partial?}, fn entry, {scan, rows, partial?} ->
          scan.check.()

          if expired?(scan) do
            {:halt, {scan, rows, true}}
          else
            case metadata(scan, entry) do
              nil ->
                {:cont, {scan, rows, partial?}}

              {:update, row} ->
                {:cont, {scan, [row | rows], partial?}}

              {:new, row} ->
                {scan, accepted, limited?} = add_rows(scan, [row])
                {:cont, {scan, accepted ++ rows, partial? or limited?}}
            end
          end
        end)

      publish(scan, Enum.reverse(rows))
      if expired?(scan), do: {:halt, {scan, true}}, else: {:cont, {scan, partial?}}
    end)
    |> elem(1)
  end

  defp add_rows(scan, rows) do
    {scan, accepted, limited?} =
      Enum.reduce_while(rows, {scan, [], false}, fn row, {scan, acc, _limited?} ->
        bytes = scan.row_bytes + byte_size(row.path) + byte_size(row.name)

        if scan.emitted == @max_rows or bytes > @max_row_bytes do
          {:halt, {scan, acc, true}}
        else
          {:cont, {%{scan | emitted: scan.emitted + 1, row_bytes: bytes}, [row | acc], false}}
        end
      end)

    {scan, Enum.reverse(accepted), limited?}
  end

  defp metadata(scan, {%{} = row, :directory}) do
    case markers(scan, row) do
      %{markers: []} -> nil
      row -> {:update, row}
    end
  end

  defp metadata(scan, {name, kind}) do
    path = Path.join(scan.path, name)

    # Preserve directory symlinks without probing known protected home paths.
    # Do not decorate symlinks: their target could be a protected folder.
    if FileSystem.automatic_probe?(path) do
      case FileSystem.lstat(path) do
        {:ok, %{type: :directory}} ->
          {:new, markers(scan, row(scan, name, "dir"))}

        {:ok, %{type: :symlink}} when kind in [:unknown, :symlink] ->
          if FileSystem.dir?(path), do: {:new, row(scan, name, "symlink")}

        _ ->
          nil
      end
    end
  end

  defp markers(scan, row) do
    if FileSystem.automatic_probe?(row.path) do
      markers =
        Enum.filter(ExecutionEnv.default_markers(), fn marker ->
          scan.check.()
          not expired?(scan) and match?({:ok, _}, FileSystem.lstat(Path.join(row.path, marker)))
        end)

      %{row | markers: markers}
    else
      row
    end
  end

  defp row(scan, name, type) do
    path = Path.join(scan.path, name)
    {direct, subtree, active} = Map.get(scan.counts, path, {0, 0, 0})

    %{
      name: name,
      path: path,
      type: type,
      markers: [],
      direct_session_count: direct,
      subtree_session_count: subtree,
      active_session_count: active,
      latest_session: nil
    }
  end

  defp publish(_scan, []), do: :ok
  defp publish(scan, rows), do: scan.emit.(%{type: "directories", directories: rows})

  defp expired?(scan), do: System.monotonic_time(:millisecond) >= scan.deadline

  defp error(reason) do
    code =
      case reason do
        :enoent ->
          :not_found

        :enotdir ->
          :not_directory

        {:bad_request, _} ->
          :invalid_path

        code
        when code in [
               :not_found,
               :unknown_environment,
               :invalid_path,
               :eacces,
               :eperm,
               :busy,
               :timeout
             ] ->
          code

        _ ->
          :workspace_unavailable
      end

    %{type: "error", code: to_string(code)}
  end
end
