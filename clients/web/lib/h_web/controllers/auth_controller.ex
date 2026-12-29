defmodule HWeb.AuthController do
  @moduledoc """
  Handles owner token login and logout with CSRF-protected form submissions and
  encrypted HttpOnly session cookies.
  """
  use HWeb, :controller

  alias HWeb.Auth

  plug :put_sign_in_title

  def new(conn, params) do
    target = Auth.return_to(params["next"])

    if Auth.verify_session_token(get_session(conn, :h_owner_token)) do
      redirect(conn, to: target)
    else
      render(conn, :new, error: nil, next: target)
    end
  end

  def link(conn, %{"code" => code} = params) when is_binary(code) do
    target = Auth.return_to(params["next"])

    conn = put_resp_header(conn, "cache-control", "no-store")

    case Auth.redeem_sign_in_code(String.trim(code)) do
      {:ok, session_cookie} ->
        conn
        |> configure_session(renew: true)
        |> put_session(:h_owner_token, session_cookie)
        |> redirect(to: target)

      {:error, :auth_unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> render(:new, error: "Authentication service unavailable", next: target)

      {:error, :unauthorized} ->
        if Auth.verify_session_token(get_session(conn, :h_owner_token)) do
          redirect(conn, to: target)
        else
          conn
          |> put_status(:unauthorized)
          |> render(:new, error: "Sign-in link is invalid or expired", next: target)
        end
    end
  end

  def link(conn, params) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> redirect(to: Auth.login_path(params["next"]))
  end

  def create(conn, %{"token" => token} = params) when is_binary(token) do
    target = Auth.return_to(params["next"])

    case Auth.create_browser_session(String.trim(token)) do
      {:ok, session_cookie} ->
        conn
        |> configure_session(renew: true)
        |> put_session(:h_owner_token, session_cookie)
        |> redirect(to: target)

      {:error, :auth_unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> render(:new, error: "Authentication service unavailable", next: target)

      {:error, :unauthorized} ->
        conn
        |> put_status(:unauthorized)
        |> render(:new, error: "Invalid owner token", next: target)
    end
  end

  def create(conn, params) do
    conn
    |> put_status(:bad_request)
    |> render(:new, error: "Owner token is required", next: Auth.return_to(params["next"]))
  end

  def delete(conn, _params) do
    conn
    |> configure_session(drop: true)
    |> redirect(to: ~p"/login")
  end

  defp put_sign_in_title(conn, _opts), do: assign(conn, :page_title, "Owner Sign In")
end
