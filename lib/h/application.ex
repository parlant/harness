defmodule H.Application do
  @moduledoc """
  OTP application entry point. Embedded hosts can opt into the same daemon
  instance as `H.serve/1` by configuring `:harness, :data_dir`. Read
  [Embed the core in an OTP application on hiness.dev](https://hiness.dev/docs/architecture/#embed-the-core-in-an-otp-application)
  for store isolation and workspace boundaries.
  """
  use Application

  @impl true
  def start(_type, args) do
    Supervisor.start_link(children(args),
      strategy: :one_for_one,
      max_restarts: 0,
      name: H.Supervisor
    )
  end

  @doc false
  def supervisor_running?, do: Process.whereis(H.Supervisor) != nil

  @doc false
  def start_instance(opts) when is_list(opts) do
    case Supervisor.start_child(H.Supervisor, {H.Daemon.Instance, opts}) do
      {:error, {reason, _child}} -> {:error, unwrap_start_reason(reason)}
      result -> result
    end
  end

  defp unwrap_start_reason({:shutdown, {:failed_to_start_child, _, inner}}),
    do: unwrap_start_reason(inner)

  defp unwrap_start_reason(reason), do: reason

  @doc false
  def stop_instance do
    _ = Supervisor.terminate_child(H.Supervisor, H.Daemon.Instance)
    _ = Supervisor.delete_child(H.Supervisor, H.Daemon.Instance)
    :ok
  end

  @doc false
  def monitor_instance, do: Process.monitor(H.Daemon.Instance)

  @doc false
  def children(args \\ []) do
    data_dir = Keyword.get(args, :data_dir) || Application.get_env(:harness, :data_dir)

    daemon? =
      Keyword.get(
        args,
        :daemon,
        Application.get_env(:harness, :start_daemon, not is_nil(data_dir))
      )

    if daemon? and is_binary(data_dir) do
      embedded_opts = [
        data_dir: data_dir,
        api_socket: Application.get_env(:harness, :api_socket, false),
        discover_models: Application.get_env(:harness, :discover_models, false),
        http_port: Application.get_env(:harness, :http_port),
        no_extensions: Application.get_env(:harness, :no_extensions, false)
      ]

      args =
        if Keyword.has_key?(args, :auth),
          do: Keyword.put_new(args, :auth_server, args[:auth]),
          else: args

      [{H.Daemon.Instance, Keyword.merge(embedded_opts, args)}]
    else
      []
    end
  end
end
