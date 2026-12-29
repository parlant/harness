defmodule H.RemoteAgent.HTTP do
  @moduledoc """
  Authenticated HTTP / Unix domain socket server exposing an `H.RemoteAgent`
  over `/v1/*`.

  Supervises a dedicated `H.RemoteAgent` (owning an `H.ExecutionEnv.Host`) along
  with a TCP `Bandit` listener (`:ip`, `:port`, supporting `port: 0`) and/or a
  Unix domain socket listener (`:socket_path`).

  Security & execution guarantees:
    * Constant-time bearer authentication on all `/v1/*` routes: SHA-256 hashes
      of the provided and expected bearer tokens are compared via
      `Plug.Crypto.secure_compare/2`, returning `401` with `cache-control: no-store`.
    * Streaming command execution (`POST /v1/exec/stream`) sends NDJSON frames
      (`output`, `result`, `error`) with base64-encoded chunks and validates fences
      before spawning any OS process (`409` `"stale_fence"` on duplicate/older fences).
    * Monitors the underlying HTTP/UDS client socket (`active: :once` disconnect
      detection) so client disconnect immediately aborts the active `H.RemoteAgent`
      execution and reaps its OS process group (`SIGTERM` -> `SIGKILL`), just like
      lease expiry (`POST /v1/exec/renew`) and explicit abort (`POST /v1/exec/abort`).
  """

  use Supervisor

  alias H.ExecutionEnv.Host
  alias H.RemoteAgent

  @doc """
  Starts an `H.RemoteAgent.HTTP` supervision tree.

  ## Options
    * `:token` (required) - non-empty bearer token string
    * `:cwd` - working directory for the owned `H.ExecutionEnv.Host` (defaults to `File.cwd!/0`)
    * `:env` - optional prebuilt `H.ExecutionEnv.t()` instead of `:cwd`
    * `:id` - environment identifier (defaults to `H.ExecutionEnv.env_id(env)` or `"remote"`)
    * `:ip` - IPv4/IPv6 tuple to bind TCP listener on (default `{127, 0, 0, 1}`; pass `nil` with `:socket_path` for UDS-only)
    * `:port` - TCP port (default `0`; set `nil` to disable TCP when `:socket_path` is provided)
    * `:socket_path` - optional Unix domain socket path
    * `:startup_log` - Bandit startup log level or `false` (default `false`)
    * `:name` - optional supervisor registration name
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {name, init_opts} = Keyword.pop(opts, :name)
    {raw_token, init_opts} = Keyword.pop(init_opts, :token)
    token_digest = :crypto.hash(:sha256, validate_token!(raw_token))
    init_opts = Keyword.put(init_opts, :token_digest, token_digest)
    gen_opts = if name, do: [name: name], else: []
    Supervisor.start_link(__MODULE__, init_opts, gen_opts)
  end

  @doc "Returns the bound HTTP endpoint URL (`http://<ip>:<port>`) for a running supervisor, or `nil`."
  @spec endpoint_url(Supervisor.supervisor()) :: nil | String.t()
  def endpoint_url(supervisor) do
    case listener_info(supervisor) do
      {:ok, {ip, port}} -> "http://#{format_ip(ip)}:#{port}"
      :error -> nil
    end
  end

  @doc "Returns the bound TCP port for a running supervisor, or `nil`."
  @spec port(Supervisor.supervisor()) :: nil | :inet.port_number()
  def port(supervisor) do
    case listener_info(supervisor) do
      {:ok, {_ip, port}} -> port
      :error -> nil
    end
  end

  @doc "Returns the child `H.RemoteAgent` pid inside this supervisor."
  @spec agent_pid(Supervisor.supervisor()) :: nil | pid()
  def agent_pid(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {H.RemoteAgent, pid, _type, _mods} when is_pid(pid) -> pid
      _ -> nil
    end)
  end

  defp listener_info(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {:http_listener, pid, _type, _mods} when is_pid(pid) ->
        ThousandIsland.listener_info(pid)

      _ ->
        nil
    end)
    |> case do
      {:ok, {_ip, _port}} = ok -> ok
      _ -> :error
    end
  end

  defp format_ip({0, 0, 0, 0}), do: "127.0.0.1"
  defp format_ip({0, 0, 0, 0, 0, 0, 0, 0}), do: "[::1]"
  defp format_ip({_, _, _, _} = ip), do: to_string(:inet.ntoa(ip))
  defp format_ip({_, _, _, _, _, _, _, _} = ip), do: "[#{:inet.ntoa(ip)}]"

  @impl true
  def init(opts) do
    token_digest =
      case Keyword.get(opts, :token_digest) do
        digest when is_binary(digest) and byte_size(digest) == 32 ->
          digest

        _ ->
          :crypto.hash(:sha256, validate_token!(Keyword.get(opts, :token)))
      end

    env =
      case Keyword.get(opts, :env) do
        {mod, _state} = provided when is_atom(mod) ->
          provided

        nil ->
          cwd = Keyword.get(opts, :cwd) || File.cwd!()
          env_id = Keyword.get(opts, :id) || "remote"
          Host.new(cwd, env_id: env_id)

        other ->
          raise ArgumentError, "expected :env to be H.ExecutionEnv.t(), got: #{inspect(other)}"
      end

    agent_id = Keyword.get(opts, :id) || H.ExecutionEnv.env_id(env)
    socket_path = Keyword.get(opts, :socket_path)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    port = Keyword.get(opts, :port, if(is_binary(socket_path) and is_nil(ip), do: nil, else: 0))
    startup_log = Keyword.get(opts, :startup_log, false)

    validate_port!(port)

    tcp_enabled? = not is_nil(ip) and is_integer(port)
    unix_enabled? = is_binary(socket_path) and socket_path != ""

    if not tcp_enabled? and not unix_enabled? do
      raise ArgumentError,
            "expected at least one of :port (TCP with :ip) or :socket_path (Unix socket)"
    end

    agent_ref =
      case Keyword.get(opts, :agent_name) do
        nil ->
          table = :ets.new(:h_remote_agent_http, [:set, :public, read_concurrency: true])
          {:ets, table}

        name ->
          name
      end

    agent_opts =
      case agent_ref do
        {:ets, table} -> [env: env, id: agent_id, pid_table: table]
        name -> [env: env, id: agent_id, name: name]
      end

    router_opts = [
      agent: agent_ref,
      token_digest: token_digest
    ]

    tcp_children =
      if not is_nil(ip) and is_integer(port) do
        [
          Supervisor.child_spec(
            {Bandit,
             plug: {H.RemoteAgent.HTTP.Router, router_opts},
             ip: ip,
             port: port,
             startup_log: startup_log,
             thousand_island_options: [shutdown_timeout: 500]},
            id: :http_listener
          )
        ]
      else
        []
      end

    unix_children =
      if is_binary(socket_path) and socket_path != "" do
        [
          %{
            id: :unix_listener,
            start:
              {H.RemoteAgent.HTTP, :start_unix_listener, [socket_path, router_opts, startup_log]},
            type: :supervisor
          }
        ]
      else
        []
      end

    children =
      [
        Supervisor.child_spec({RemoteAgent, agent_opts}, id: H.RemoteAgent)
      ] ++ tcp_children ++ unix_children

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 0)
  end

  @doc false
  def start_unix_listener(socket_path, router_opts, startup_log) do
    File.mkdir_p!(Path.dirname(socket_path))

    with :ok <- remove_stale_unix_socket(socket_path),
         {:ok, pid} <-
           Bandit.start_link(
             plug: {H.RemoteAgent.HTTP.Router, router_opts},
             ip: {:local, socket_path},
             port: 0,
             startup_log: startup_log,
             thousand_island_options: [shutdown_timeout: 500]
           ) do
      case File.chmod(socket_path, 0o600) do
        :ok ->
          {:ok, pid}

        {:error, reason} ->
          Process.unlink(pid)
          Supervisor.stop(pid)
          {:error, reason}
      end
    end
  end

  defp remove_stale_unix_socket(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{mode: mode}} when Bitwise.band(mode, 0o170000) == 0o140000 ->
        case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 100) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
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

  defp validate_port!(nil), do: :ok
  defp validate_port!(port) when is_integer(port) and port >= 0 and port <= 65_535, do: :ok

  defp validate_port!(other) do
    raise ArgumentError, "expected :port to be nil or 0..65535, got: #{inspect(other)}"
  end

  defp validate_token!(%H.Credentials.Redacted{value: value}), do: validate_token!(value)

  defp validate_token!(token) when is_binary(token) do
    trimmed = String.trim(token)

    if trimmed == "" do
      raise ArgumentError, "expected non-empty :token"
    else
      trimmed
    end
  end

  defp validate_token!(_other) do
    raise ArgumentError, "expected non-empty :token string"
  end
end
