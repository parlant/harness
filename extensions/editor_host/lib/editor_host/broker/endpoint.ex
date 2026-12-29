defmodule Extensions.EditorHost.Broker.Endpoint do
  @moduledoc """
  Optional private local transport listener (Unix domain socket and/or loopback
  HTTP) for external live tool-host processes.

  Uses short-lived tool-host grants only; never accepts or exposes the daemon
  owner token.
  """

  use Supervisor

  alias Extensions.EditorHost.Broker.Endpoint.{Router, UnixListener}

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    Supervisor.start_link(__MODULE__, opts)
  end

  @doc false
  @spec start_link_with_info(keyword()) ::
          {:ok, pid(), non_neg_integer() | nil} | {:error, term()}
  def start_link_with_info(opts) do
    case start_link(opts) do
      {:ok, sup} ->
        port = find_http_port(sup)
        {:ok, sup, port}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def init(opts) do
    broker = Keyword.fetch!(opts, :broker)
    socket_path = Keyword.get(opts, :socket_path)
    http_port = Keyword.get(opts, :http_port)

    children =
      []
      |> maybe_add_http(http_port, broker)
      |> maybe_add_unix(socket_path, broker)

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp find_http_port(sup) do
    case Enum.find(Supervisor.which_children(sup), fn {id, _pid, _type, _mods} ->
           id == :editor_host_http
         end) do
      {:editor_host_http, pid, _, _} when is_pid(pid) ->
        case ThousandIsland.listener_info(pid) do
          {:ok, {_ip, port}} -> port
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp maybe_add_unix(children, nil, _broker), do: children

  defp maybe_add_unix(children, path, broker) when is_binary(path) do
    spec = %{
      id: :editor_host_unix,
      start: {UnixListener, :start_link, [path, broker]},
      type: :supervisor
    }

    [spec | children]
  end

  defp maybe_add_http(children, nil, _broker), do: children

  defp maybe_add_http(children, port, broker) when is_integer(port) do
    spec =
      Supervisor.child_spec(
        {Bandit,
         plug: {Router, [broker: broker]},
         ip: {127, 0, 0, 1},
         port: port,
         thousand_island_options: [shutdown_timeout: 1_000]},
        id: :editor_host_http
      )

    [spec | children]
  end
end
