defmodule H.Daemon.Boot do
  @moduledoc false
  use GenServer

  @boot_table :h_daemon_boot
  @drain_poll_ms 100
  @default_shutdown_timeout_ms 300_000
  @shutdown_commit_grace_ms 30_000
  @account_refresh_timeout_ms 14_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def options do
    case :ets.whereis(@boot_table) do
      :undefined ->
        if Process.whereis(H.Daemon.Instance), do: exit(:daemon_not_ready), else: nil

      table ->
        :ets.lookup_element(table, :options, 2)
    end
  rescue
    ArgumentError ->
      if Process.whereis(H.Daemon.Instance), do: exit(:daemon_not_ready), else: nil
  end

  @doc false
  def extensions_status do
    case :ets.whereis(@boot_table) do
      :undefined -> {:error, :daemon_unavailable}
      table -> {:ok, :ets.lookup_element(table, :extensions_summary, 2)}
    end
  rescue
    ArgumentError -> {:error, :daemon_unavailable}
  end

  @doc false
  def status(timeout \\ 5_000) do
    with {:ok, meta} <- GenServer.call(__MODULE__, :status_meta, timeout) do
      workers = count_active_workers(meta.opts)

      timeout_ms =
        case meta.remaining_deadline_ms do
          ms when is_integer(ms) and ms > 0 -> ms
          _ -> compute_shutdown_timeout_ms(meta.opts)
        end

      {:ok,
       %{
         "state" => meta.phase,
         "active_workers" => workers,
         "shutdown_timeout_ms" => timeout_ms
       }}
    end
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  @doc false
  def admit(table) do
    GenServer.call(__MODULE__, {:admit, table})
  catch
    :exit, _ -> {:error, :daemon_draining}
  end

  @doc false
  def release(token) when is_reference(token) do
    GenServer.cast(__MODULE__, {:release_token, token})
  end

  def release(pid) when is_pid(pid) do
    GenServer.cast(__MODULE__, {:release, pid})
  end

  @doc false
  def stop_if_idle(timeout \\ 10_000) do
    GenServer.call(__MODULE__, :stop_if_idle, timeout)
  end

  @doc false
  def begin_drain(timeout \\ 15_000) do
    GenServer.call(__MODULE__, :begin_drain, timeout)
  end

  @doc false
  def run_recovery(opts) do
    H.Daemon.recover_active_sessions(opts)
    H.Daemon.backfill_catalog_branches(opts)
  end

  @impl true
  def init(%{opts: opts, ext_state: ext_state}) do
    summary = H.Extensions.summarize(ext_state)
    table = :ets.new(@boot_table, [:set, :named_table, :protected, read_concurrency: true])
    :ets.insert(table, [{:options, opts}, {:extensions_summary, summary}])

    {:ok,
     %{
       boot_table: table,
       opts: opts,
       ext_state: ext_state,
       reservations: %{},
       phase: :running,
       drain_timer: nil,
       drain_deadline: nil,
       recovery_pid: nil,
       recovery_ref: nil
     }, {:continue, :recover_sessions}}
  end

  def init(opts) when is_list(opts) do
    ext_state = H.Extensions.empty_state(Keyword.get(opts, :no_extensions, false))
    init(%{opts: opts, ext_state: ext_state})
  end

  @impl true
  def handle_continue(:recover_sessions, state) do
    # Run boot recovery outside Boot's GenServer mailbox so recovered sessions
    # (such as a parent subagent re-attaching/submitting to its child via
    # H.Daemon.Maintenance.admit/2) cannot deadlock calling back into Boot.
    opts = state.opts
    {pid, ref} = start_recovery_worker(opts[:daemon_task_sup], opts)
    {:noreply, %{state | recovery_pid: pid, recovery_ref: ref}}
  end

  defp start_recovery_worker(task_sup, opts) when not is_nil(task_sup) do
    case Task.Supervisor.start_child(task_sup, __MODULE__, :run_recovery, [opts]) do
      {:ok, pid} -> {pid, Process.monitor(pid)}
      _ -> :erlang.spawn_opt(__MODULE__, :run_recovery, [opts], [:monitor])
    end
  catch
    :exit, _ -> :erlang.spawn_opt(__MODULE__, :run_recovery, [opts], [:monitor])
  end

  defp start_recovery_worker(_task_sup, opts) do
    :erlang.spawn_opt(__MODULE__, :run_recovery, [opts], [:monitor])
  end

  @impl true
  def handle_call(:options, _from, state), do: {:reply, state.opts, state}

  def handle_call(:extensions_status, _from, state) do
    {:reply, {:ok, H.Extensions.summarize(state.ext_state)}, state}
  end

  def handle_call(:status_meta, _from, state) do
    remaining =
      if state.drain_deadline do
        max(Process.read_timer(state.drain_deadline) || 0, 1)
      else
        nil
      end

    {:reply,
     {:ok,
      %{
        phase: phase_string(state.phase),
        remaining_deadline_ms: remaining,
        opts: state.opts
      }}, state}
  end

  def handle_call(:status, _from, state) do
    workers = count_active_workers(state.opts)
    timeout_ms = shutdown_timeout_ms(state)

    payload = %{
      "state" => phase_string(state.phase),
      "active_workers" => workers,
      "shutdown_timeout_ms" => timeout_ms
    }

    {:reply, {:ok, payload}, state}
  end

  def handle_call({:admit, table}, {pid, _}, state) do
    if table == state.opts[:maintenance_table] and :ets.lookup_element(table, :open, 2, false) do
      token = make_ref()
      mon_ref = Process.monitor(pid)
      entry = %{pid: pid, monitor: mon_ref}
      {:reply, {:ok, token}, put_in(state.reservations[token], entry)}
    else
      {:reply, {:error, :daemon_draining}, state}
    end
  end

  def handle_call(:stop_if_idle, _from, %{opts: opts, reservations: reservations} = state) do
    table = opts[:maintenance_table]

    cond do
      not is_pid(opts[:shutdown_owner]) or not Process.alive?(opts[:shutdown_owner]) ->
        {:reply, {:error, :shutdown_not_supported}, state}

      state.phase != :running or not is_nil(state.recovery_ref) or map_size(reservations) != 0 or
          not :ets.lookup_element(table, :open, 2, false) ->
        {:reply, {:error, :daemon_busy}, state}

      true ->
        :ets.insert(table, {:open, false})

        if idle?(opts) do
          close_all_sse_subscribers(opts)
          {:reply, {:ok, %{state: "stopping"}}, %{state | phase: :stopping}}
        else
          :ets.insert(table, {:open, true})
          {:reply, {:error, :daemon_busy}, state}
        end
    end
  end

  def handle_call(:begin_drain, _from, %{opts: opts} = state) do
    table = opts[:maintenance_table]

    cond do
      not is_pid(opts[:shutdown_owner]) or not Process.alive?(opts[:shutdown_owner]) ->
        {:reply, {:error, :shutdown_not_supported}, state}

      state.phase in [:draining, :stopping] ->
        {:reply,
         {:ok,
          %{state: phase_string(state.phase), shutdown_timeout_ms: shutdown_timeout_ms(state)}},
         state}

      true ->
        :ets.insert(table, [{:open, false}, {:draining, true}])
        notify_sessions_enter_drain(opts)
        timeout_ms = compute_shutdown_timeout_ms(opts)
        # Deliver the deadline directly to the launcher even if a later drain probe blocks Boot.
        deadline = Process.send_after(opts[:shutdown_owner], :drain_timeout, timeout_ms)
        state = maybe_finish_drain(%{state | phase: :draining, drain_deadline: deadline})

        {:reply, {:ok, %{state: phase_string(state.phase), shutdown_timeout_ms: timeout_ms}},
         state}
    end
  end

  @impl true
  def handle_cast({:release_token, token}, state) do
    {entry, reservations} = Map.pop(state.reservations, token)
    if entry, do: Process.demonitor(entry.monitor, [:flush])
    {:noreply, maybe_finish_if_reservations_empty(%{state | reservations: reservations})}
  end

  def handle_cast({:release, pid}, state) do
    {matching, remaining} =
      Enum.split_with(state.reservations, fn {_token, entry} -> entry.pid == pid end)

    Enum.each(matching, fn {_token, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    {:noreply, maybe_finish_if_reservations_empty(%{state | reservations: Map.new(remaining)})}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{recovery_ref: ref} = state) do
    state = %{state | recovery_pid: nil, recovery_ref: nil}
    {:noreply, maybe_finish_if_reservations_empty(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _}, state) do
    reservations =
      case Enum.find(state.reservations, fn {_token, entry} -> entry.monitor == ref end) do
        {token, _entry} -> Map.delete(state.reservations, token)
        nil -> state.reservations
      end

    {:noreply, maybe_finish_if_reservations_empty(%{state | reservations: reservations})}
  end

  def handle_info(:check_drain, %{phase: :draining} = state) do
    state = %{state | drain_timer: nil}
    {:noreply, maybe_finish_drain(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.drain_timer, do: Process.cancel_timer(state.drain_timer)
    if state.drain_deadline, do: Process.cancel_timer(state.drain_deadline)

    if state.recovery_ref, do: Process.demonitor(state.recovery_ref, [:flush])

    if is_pid(state.recovery_pid) and Process.alive?(state.recovery_pid) do
      Process.exit(state.recovery_pid, :shutdown)
    end

    Enum.each(state.reservations, fn {_token, entry} ->
      Process.demonitor(entry.monitor, [:flush])
    end)

    :ok
  end

  defp maybe_finish_if_reservations_empty(state) do
    if state.phase == :draining and map_size(state.reservations) == 0 do
      maybe_finish_drain(state)
    else
      state
    end
  end

  defp maybe_finish_drain(
         %{phase: :draining, opts: opts, reservations: reservations, recovery_ref: recovery_ref} =
           state
       ) do
    if is_nil(recovery_ref) and map_size(reservations) == 0 and drained?(opts) do
      if state.drain_timer, do: Process.cancel_timer(state.drain_timer)
      Process.cancel_timer(state.drain_deadline)
      close_all_sse_subscribers(opts)
      send(opts[:shutdown_owner], :shutdown_drained)
      %{state | phase: :stopping, drain_timer: nil, drain_deadline: nil}
    else
      arm_drain_poll(state)
    end
  end

  defp close_all_sse_subscribers(opts) do
    pubsub = opts[:pubsub]

    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      for pid <-
            Registry.select(pubsub, [
              {{:catalog, :"$1", :_}, [], [:"$1"]},
              {{{:conversation, :_, :_}, :"$1", :_}, [], [:"$1"]}
            ]) do
        send(pid, {:close_sse, :shutdown})
      end
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp arm_drain_poll(%{drain_timer: nil} = state) do
    %{state | drain_timer: Process.send_after(self(), :check_drain, @drain_poll_ms)}
  end

  defp arm_drain_poll(state), do: state

  defp notify_sessions_enter_drain(opts) do
    for pid <- live_session_pids(opts) do
      H.Session.Server.enter_drain(pid)
    end

    :ok
  end

  defp live_session_pids(opts) do
    Registry.select(opts[:registry], [{{{:session, :_}, :"$1", :_}, [], [:"$1"]}])
  catch
    :exit, _ -> []
  end

  defp drained?(opts) do
    sessions_drained? =
      Enum.all?(live_session_pids(opts), &H.Session.Server.drained?(&1, 5_000))

    sessions_drained? and H.Accounts.drained?(opts[:accounts], 5_000)
  end

  defp count_active_workers(opts) do
    session_workers =
      Enum.reduce(live_session_pids(opts), 0, fn pid, acc ->
        acc + H.Session.Server.active_worker_count(pid, 2_000)
      end)

    account_refreshes = H.Accounts.active_refresh_count(opts[:accounts], 2_000)
    session_workers + account_refreshes
  end

  defp shutdown_timeout_ms(%{drain_deadline: timer, opts: opts}) do
    if timer do
      max(Process.read_timer(timer) || 0, 1)
    else
      compute_shutdown_timeout_ms(opts)
    end
  end

  @doc false
  def compute_shutdown_timeout_ms(opts) do
    base_floor_ms = env_or_opt_shutdown_timeout_ms(opts)

    session_remaining_ms =
      Enum.reduce(live_session_pids(opts), 0, fn pid, acc ->
        max(acc, H.Session.Server.max_worker_remaining_ms(pid, 2_000))
      end)

    account_remaining_ms =
      if H.Accounts.active_refresh_count(opts[:accounts], 2_000) > 0 do
        @account_refresh_timeout_ms
      else
        0
      end

    max_remaining_ms = max(session_remaining_ms, account_remaining_ms)

    dynamic_required_ms =
      if max_remaining_ms > 0, do: max_remaining_ms + @shutdown_commit_grace_ms, else: 0

    max(base_floor_ms, dynamic_required_ms)
  end

  defp env_or_opt_shutdown_timeout_ms(opts) do
    case Keyword.get(opts, :shutdown_timeout_ms) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        case System.get_env("H_SHUTDOWN_TIMEOUT_MS") do
          nil ->
            @default_shutdown_timeout_ms

          raw ->
            case Integer.parse(String.trim(raw)) do
              {ms, ""} when ms > 0 -> ms
              _ -> @default_shutdown_timeout_ms
            end
        end
    end
  end

  defp phase_string(:running), do: "running"
  defp phase_string(:draining), do: "draining"
  defp phase_string(:stopping), do: "stopping"

  defp idle?(opts) do
    # A canceled caller may already be past the gate in a coordinator.
    # Synchronize once with each live session before trusting the catalog.
    deadline = System.monotonic_time(:millisecond) + 1500
    servers = live_session_pids(opts)

    Enum.all?(servers, fn pid ->
      remaining = max(1, deadline - System.monotonic_time(:millisecond))
      H.Session.Server.idle?(pid, remaining)
    end) and not Enum.any?(H.Catalog.list_sessions(opts[:catalog_table]), & &1.active) and
      H.Accounts.idle?(
        opts[:accounts],
        max(1, deadline - System.monotonic_time(:millisecond))
      )
  catch
    :exit, _ -> false
  end
end
