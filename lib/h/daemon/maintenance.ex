defmodule H.Daemon.Maintenance do
  @moduledoc false

  # Boot monitors callers so an exited HTTP handler cannot leak a reservation.
  # Session coordinators also check this gate when staging a command: a caller
  # that died or timed out may still have an unprocessed call in their mailbox.
  def admit(opts, fun) do
    case opts[:maintenance_table] do
      nil ->
        fun.()

      table ->
        with {:ok, token} <- H.Daemon.Boot.admit(table) do
          try do
            fun.()
          after
            H.Daemon.Boot.release(token)
          end
        end
    end
  end

  def stop_if_idle(opts) do
    with :ok <- ensure_managed_runtime(opts) do
      H.Daemon.Boot.stop_if_idle(10_000)
    end
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  def drain_and_stop(opts) do
    with :ok <- ensure_managed_runtime(opts) do
      H.Daemon.Boot.begin_drain(15_000)
    end
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  def extensions_status(opts) do
    case opts[:maintenance_table] do
      table when is_reference(table) ->
        H.Daemon.Boot.extensions_status()

      _ ->
        {:ok,
         H.Extensions.summarize(
           H.Extensions.empty_state(Keyword.get(opts, :no_extensions, false))
         )}
    end
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  def status(opts) do
    case opts[:maintenance_table] do
      table when is_reference(table) ->
        H.Daemon.Boot.status(5_000)

      _ ->
        {:ok,
         %{
           "state" => "running",
           "active_workers" => 0,
           "shutdown_timeout_ms" => H.Daemon.Boot.compute_shutdown_timeout_ms(opts)
         }}
    end
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  defp ensure_managed_runtime(opts) do
    case opts[:maintenance_table] do
      table when is_reference(table) ->
        if :ets.lookup_element(table, :managed, 2, false) == true do
          :ok
        else
          {:error, :shutdown_not_supported}
        end

      _ ->
        {:error, :shutdown_not_supported}
    end
  rescue
    ArgumentError -> {:error, :daemon_unavailable}
  end
end
