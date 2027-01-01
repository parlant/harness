defmodule HWeb.Auth do
  @moduledoc """
  Owner authentication Plug and LiveView `on_mount` hook backed by `H.Auth`.

  Fail-closed in all environments: if `H.Auth` is unavailable or the browser
  session lacks a valid owner cookie, browsing and commands are rejected.
  """

  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  @session_key :h_owner_token
  @session_string_key "h_owner_token"

  @doc "Plug pipeline guard requiring an authenticated owner browser session."
  def require_authenticated_owner(conn, _opts) do
    token = get_session(conn, @session_key)

    if verify_session_token(token) do
      assign(conn, :authenticated_owner?, true)
    else
      conn
      |> redirect(
        to: login_path(if(conn.method == "GET", do: Phoenix.Controller.current_path(conn)))
      )
      |> halt()
    end
  end

  @doc "LiveView `on_mount` hook verifying the owner session on HTTP and WebSocket mount."
  def on_mount(:require_owner, _params, session, socket) do
    token = Map.get(session, @session_string_key)

    if verify_session_token(token) do
      {:cont,
       Phoenix.Component.assign(socket,
         authenticated_owner?: true,
         inspector_enabled?: not is_nil(Application.get_env(:harness_web, :inspector_workspace))
       )}
    else
      target =
        if Phoenix.LiveView.connected?(socket) do
          params = Phoenix.LiveView.get_connect_params(socket) || %{}
          params["return_to"]
        else
          case Phoenix.LiveView.get_connect_info(socket, :uri) do
            %URI{} = uri -> URI.to_string(%URI{path: uri.path, query: uri.query})
            _ -> nil
          end
        end

      {:halt, Phoenix.LiveView.redirect(socket, to: login_path(target))}
    end
  end

  @doc "Builds the sign-in URL with a validated, tab-local return destination."
  def login_path(target) do
    case return_to(target) do
      "/" -> "/login"
      path -> "/login?" <> URI.encode_query(%{"next" => path})
    end
  end

  @doc "Accepts local `/sessions/...` and `/workbench...` return paths only; unsafe or other paths fall back to `fallback`."
  @spec session_return_to(term(), String.t()) :: String.t()
  def session_return_to(target, fallback) when is_binary(fallback) do
    case return_to(target) do
      "/sessions/" <> _ = safe -> safe
      "/workbench" = safe -> safe
      "/workbench?" <> _ = safe -> safe
      "/workbench/" <> _ = safe -> safe
      _ -> fallback
    end
  end

  def return_to("/" <> rest = target) do
    # Browsers strip control characters and treat backslashes as URL separators.
    # Reject them rather than allowing a local path to become a network URL.
    if String.valid?(target) and
         not String.starts_with?(rest, "/") and
         not String.contains?(target, ["\\", "/%09"]) and
         not Regex.match?(~r/[\x00-\x20\x7f]/, target) and
         normalized_return_path(target) not in ["/login", "/login/link", "/logout"] do
      target
    else
      "/"
    end
  end

  def return_to(_), do: "/"

  @doc "Verifies a browser session token against `H.Auth`'s ETS table or the HTTP backend."
  @spec verify_session_token(term()) :: boolean()
  def verify_session_token(token) when is_binary(token) and byte_size(token) > 0 do
    backend = HWeb.Backend.impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :verify_browser_session, 2) do
      backend.verify_browser_session(token, [])
    else
      H.Auth.verify_cookie(token, auth_table())
    end
  end

  def verify_session_token(_), do: false

  @doc "Exchanges an owner bearer token for a browser session token via `H.Auth` or the HTTP backend."
  @spec create_browser_session(term()) ::
          {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  def create_browser_session(owner_token) when is_binary(owner_token) do
    backend = HWeb.Backend.impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :create_browser_session, 2) do
      backend.create_browser_session(owner_token, [])
    else
      H.Auth.create_browser_session(owner_token, auth_server(), auth_table())
    end
  end

  def create_browser_session(_), do: {:error, :unauthorized}

  @doc "Redeems a single-use sign-in code for a browser session token via `H.Auth` or the HTTP backend."
  @spec redeem_sign_in_code(term()) ::
          {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  def redeem_sign_in_code(code) when is_binary(code) and byte_size(code) > 0 do
    backend = HWeb.Backend.impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :redeem_sign_in_code, 2) do
      backend.redeem_sign_in_code(code, [])
    else
      H.Auth.redeem_sign_in_code(code, auth_server(), auth_table())
    end
  end

  def redeem_sign_in_code(_), do: {:error, :unauthorized}

  defp normalized_return_path(target) do
    case URI.parse(target).path do
      nil -> ""
      "/" -> "/"
      path -> String.trim_trailing(path, "/")
    end
  end

  defp auth_server do
    daemon_opts = HWeb.Backend.InVM.daemon_opts()
    Keyword.get(daemon_opts, :auth_server, H.Auth)
  end

  defp auth_table do
    daemon_opts = HWeb.Backend.InVM.daemon_opts()
    Keyword.get(daemon_opts, :auth_table, :h_auth)
  end
end
