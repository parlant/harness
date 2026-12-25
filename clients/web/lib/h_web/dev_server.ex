defmodule HWeb.DevServer do
  @moduledoc false

  alias HWeb.Backend.HTTP

  @enforce_keys [:data_dir, :ip, :host, :port]
  defstruct [:data_dir, :ip, :host, :port, no_extensions: false]

  def parse(args) do
    case OptionParser.parse(args,
           strict: [
             attach: :boolean,
             data_dir: :string,
             port: :integer,
             bind: :string,
             extensions: :boolean
           ]
         ) do
      {opts, [], []} -> build(opts)
      _ -> {:error, "Invalid options. See mix help hiweb.dev."}
    end
  end

  defp build(opts) do
    dir = Keyword.get(opts, :data_dir, System.get_env("H_DATA_DIR") || "~/.local/share/h")
    port = Keyword.get(opts, :port, 4001)

    with :ok <- require_attach(opts),
         :ok <- validate_directory(dir),
         :ok <- validate_port(port),
         {:ok, ip} <- parse_ip(Keyword.get(opts, :bind, "127.0.0.1")) do
      {:ok,
       %__MODULE__{
         data_dir: Path.expand(dir),
         ip: ip,
         host: ip |> :inet.ntoa() |> to_string(),
         port: port,
         no_extensions:
           not Keyword.get(opts, :extensions, System.get_env("H_NO_EXTENSIONS") != "1")
       }}
    end
  end

  defp require_attach(opts) do
    if opts[:attach] == true,
      do: :ok,
      else: {:error, "--attach is required; this command never starts a daemon."}
  end

  defp validate_directory(dir) do
    if String.trim(dir) != "", do: :ok, else: {:error, "--data-dir must not be empty."}
  end

  defp validate_port(port) when port in 1..65_535, do: :ok
  defp validate_port(_), do: {:error, "--port must be between 1 and 65535."}

  defp parse_ip(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, ip} when ip not in [{0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0}] -> {:ok, ip}
      _ -> {:error, "--bind must be a concrete IP address, not a wildcard or hostname."}
    end
  end

  def url(%__MODULE__{host: host, port: port}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    "http://#{host}:#{port}"
  end

  def loopback?(%__MODULE__{ip: {127, _, _, _}}), do: true
  def loopback?(%__MODULE__{ip: {0, 0, 0, 0, 0, 0, 0, 1}}), do: true
  def loopback?(_), do: false

  # Run after app.config (including runtime.exs), BEFORE app.start. There is no
  # embedded daemon, listener, store lock, or discovery worker in this process.
  def configure(%__MODULE__{} = config) do
    Application.put_env(:harness, :start_daemon, false, persistent: true)
    Application.put_env(:harness_web, :backend, HTTP, persistent: true)
    Application.put_env(:harness_web, :http_backend, backend_options(config), persistent: true)

    endpoint = Application.get_env(:harness_web, HWeb.Endpoint, [])

    Application.put_env(
      :harness_web,
      HWeb.Endpoint,
      Keyword.merge(endpoint,
        http: [ip: config.ip, port: config.port],
        url: [host: config.host, port: config.port],
        check_origin: [url(config)],
        dev_attach_authority: {config.host, config.port},
        standalone_listeners: [],
        secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64)),
        server: true
      ),
      persistent: true
    )

    :ok
  end

  # Load trusted, prebuilt packages through the existing startup validator, but
  # register only their UI. configure/2 is declarative; daemon children, policies,
  # and observers must never be started in this attach-only process.
  def load_extensions(%__MODULE__{} = config) do
    case H.Extensions.load_state(data_dir: config.data_dir, no_extensions: config.no_extensions) do
      {:ok, _opts, state} ->
        Application.put_env(:harness_web, :web_extensions, state.web_extensions, persistent: true)
        # Read-only pages such as Analytics can scan local data without starting
        # a second Store. Do not copy daemon runtime registrations into this VM.
        Application.put_env(:harness_web, :daemon_opts, [data_dir: config.data_dir],
          persistent: true
        )

        :ok

      {:error, _reason} ->
        {:error,
         "Cannot load configured extensions. Check extensions.json and rebuild compatible packages, " <>
           "then restart; use --no-extensions to bypass. No extension services were started."}
    end
  end

  def backend_options(%__MODULE__{data_dir: dir}) do
    [
      data_dir: dir,
      unix_socket: Path.join(dir, "api.sock"),
      daemon_url: "http://localhost",
      host: "localhost",
      req_opts: [redirect: false]
    ]
  end

  # Only an authenticated, read-only status request. Never boot, repair, create
  # a session, or shut down the remote instance. Do not print transport errors
  # or response bodies: they may carry credentials or private daemon details.
  def probe(%__MODULE__{} = config) do
    opts =
      Keyword.merge(backend_options(config),
        timeout_ms: 2_000,
        req_opts: [connect_options: [timeout: 2_000], redirect: false]
      )

    with {:ok, transport} <- HTTP.config(opts) do
      transport
      |> HTTP.build_req_opts("/api/v1/daemon/status")
      |> Req.get()
      |> case do
        {:ok, %Req.Response{status: 200, body: %{"state" => state}}}
        when is_binary(state) ->
          :ok

        {:ok, %Req.Response{status: status}} when status in [401, 403] ->
          {:error, "Daemon authentication failed; check the selected data directory."}

        {:ok, %Req.Response{}} ->
          {:error, "Daemon returned an unexpected status response; check release compatibility."}

        {:error, _} ->
          {:error, "Cannot reach the running daemon at the selected data directory's api.sock."}
      end
    else
      {:error, _} ->
        {:error, "Cannot read an owner token from the selected data directory's auth.token."}
    end
  end
end
