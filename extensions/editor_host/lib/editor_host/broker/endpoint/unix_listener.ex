defmodule Extensions.EditorHost.Broker.Endpoint.UnixListener do
  @moduledoc false

  alias Extensions.EditorHost.Broker.Endpoint.Router

  def start_link(path, broker) do
    with :ok <- remove_stale_socket(path),
         {:ok, pid} <-
           Bandit.start_link(
             plug: {Router, [broker: broker]},
             ip: {:local, path},
             port: 0,
             thousand_island_options: [shutdown_timeout: 1_000]
           ) do
      case File.chmod(path, 0o600) do
        :ok ->
          {:ok, pid}

        {:error, reason} ->
          Supervisor.stop(pid)
          {:error, reason}
      end
    end
  end

  defp remove_stale_socket(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{mode: mode}} when Bitwise.band(mode, 0o170000) == 0o140000 ->
        case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 100) do
          {:ok, sock} ->
            :gen_tcp.close(sock)
            {:error, :eaddrinuse}

          {:error, reason} when reason in [:enoent, :econnrefused] ->
            File.rm(path)

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, _} ->
        {:error, :eexist}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
