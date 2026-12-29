defmodule HWeb.Backend.HTTP.Config do
  @moduledoc """
  Resolved transport and authentication configuration for `HWeb.Backend.HTTP`
  and `HWeb.Backend.HTTP.SSEBridge`.
  """

  alias H.Credentials.Redacted

  @default_timeout_ms 30_000
  @default_subscribe_timeout_ms 10_000

  @type t :: %__MODULE__{
          base_url: String.t(),
          unix_socket: nil | String.t(),
          token: Redacted.t(),
          host: String.t() | nil,
          timeout_ms: pos_integer(),
          subscribe_timeout_ms: pos_integer(),
          sse_sup: atom() | pid(),
          sse_registry: atom(),
          req_opts: keyword()
        }

  @enforce_keys [:base_url, :token, :host]
  defstruct [
    :base_url,
    :unix_socket,
    :token,
    :host,
    timeout_ms: @default_timeout_ms,
    subscribe_timeout_ms: @default_subscribe_timeout_ms,
    sse_sup: HWeb.Backend.HTTP.SSESupervisor,
    sse_registry: HWeb.Backend.HTTP.Registry,
    req_opts: []
  ]

  @doc "Resolves HTTP client config (`base_url`, `unix_socket`, redacted `token`, `host`)."
  @spec config(keyword()) :: {:ok, t()} | {:error, term()}
  def config(opts \\ []) when is_list(opts) do
    app_cfg = Application.get_env(:harness_web, :http_backend, [])

    merged =
      Keyword.merge(
        if(is_list(app_cfg), do: app_cfg, else: Map.to_list(app_cfg)),
        opts
      )

    data_dir =
      Keyword.get(merged, :data_dir) ||
        System.get_env("H_DATA_DIR") ||
        "~/.local/share/h"
        |> Path.expand()

    data_dir = Path.expand(data_dir)
    unix_socket = resolve_unix_socket(merged, data_dir)

    daemon_url =
      Keyword.get(merged, :daemon_url) || Keyword.get(merged, :url) ||
        System.get_env("H_DAEMON_URL")

    with {:ok, token} <- resolve_token(merged, data_dir),
         {:ok, base_url, socket_path, host} <- resolve_transport(daemon_url, unix_socket, merged) do
      {:ok,
       %__MODULE__{
         base_url: base_url,
         unix_socket: socket_path,
         token: token,
         host: host,
         timeout_ms: Keyword.get(merged, :timeout_ms, @default_timeout_ms),
         subscribe_timeout_ms:
           Keyword.get(merged, :subscribe_timeout_ms, @default_subscribe_timeout_ms),
         sse_sup: Keyword.get(merged, :sse_sup, HWeb.Backend.HTTP.SSESupervisor),
         sse_registry: Keyword.get(merged, :sse_registry, HWeb.Backend.HTTP.Registry),
         req_opts: Keyword.get(merged, :req_opts, [])
       }}
    end
  end

  @doc "Configures `:harness_web` `:backend` from environment (`H_WEB_BACKEND=http`)."
  @spec configure_from_env() :: :ok
  def configure_from_env do
    if System.get_env("H_WEB_BACKEND") == "http" do
      Application.put_env(:harness_web, :backend, HWeb.Backend.HTTP)
    end

    :ok
  end

  defp resolve_unix_socket(merged, data_dir) do
    case Keyword.fetch(merged, :unix_socket) do
      {:ok, path} ->
        path

      :error ->
        cond do
          Keyword.has_key?(merged, :daemon_url) or Keyword.has_key?(merged, :url) or
              is_binary(System.get_env("H_DAEMON_URL")) ->
            nil

          true ->
            Path.join(data_dir, "api.sock")
        end
    end
  end

  defp resolve_token(merged, data_dir) do
    case Keyword.get(merged, :token) do
      %Redacted{} = redacted ->
        {:ok, redacted}

      token when is_binary(token) ->
        trimmed = String.trim(token)

        if trimmed != "" do
          {:ok, %Redacted{value: trimmed}}
        else
          if Keyword.get(merged, :allow_missing_token, false),
            do: {:ok, %Redacted{value: ""}},
            else: {:error, :missing_auth_token}
        end

      nil ->
        token_path = Keyword.get(merged, :token_path) || Path.join(data_dir, "auth.token")

        case File.read(token_path) do
          {:ok, content} ->
            trimmed = String.trim(content)

            if trimmed != "" do
              {:ok, %Redacted{value: trimmed}}
            else
              {:error, :missing_auth_token}
            end

          {:error, _} ->
            if Keyword.get(merged, :allow_missing_token, false),
              do: {:ok, %Redacted{value: ""}},
              else: {:error, :missing_auth_token}
        end
    end
  end

  defp resolve_transport(daemon_url, unix_socket, merged) do
    cond do
      is_binary(unix_socket) and unix_socket != "" ->
        base = normalize_base_url(daemon_url || "http://localhost")
        host = Keyword.get(merged, :host) || "localhost"
        {:ok, base, unix_socket, host}

      is_binary(daemon_url) and daemon_url != "" ->
        base = normalize_base_url(daemon_url)
        host = Keyword.get(merged, :host) || host_from_url(base)
        {:ok, base, nil, host}

      true ->
        {:error, :missing_daemon_endpoint}
    end
  end

  defp normalize_base_url(url) do
    url |> String.trim() |> String.trim_trailing("/")
  end

  defp host_from_url(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and is_integer(port) ->
        formatted = if String.contains?(host, ":"), do: "[#{host}]", else: host
        "#{formatted}:#{port}"

      %URI{host: host} when is_binary(host) ->
        host

      _ ->
        nil
    end
  end
end
