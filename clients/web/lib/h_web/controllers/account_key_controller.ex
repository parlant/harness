defmodule HWeb.AccountKeyController do
  @moduledoc """
  CSRF-protected POST endpoints for storing, selecting, and removing write-only
  provider API-key aliases in the daemon vault.
  """
  use HWeb, :controller

  alias HWeb.Backend

  def create(conn, params) do
    result = Backend.put_api_key(Map.take(params, ~w(provider source api_key)))
    respond(conn, result, "Provider profile saved.", params["return_to"])
  end

  def use(conn, params) do
    result = Backend.use_api_key(Map.take(params, ~w(provider source)))
    respond(conn, result, "Provider profile saved.", params["return_to"])
  end

  def remove(conn, params) do
    result = Backend.remove_api_key(Map.take(params, ~w(provider source)))
    respond(conn, result, "Provider key removed.", params["return_to"])
  end

  defp respond(conn, result, ok_message, return_to) do
    conn =
      case result do
        {:ok, _} ->
          put_flash(conn, :info, ok_message)

        {:error, :invalid_api_key_profile} ->
          put_flash(conn, :error, "Invalid provider, alias or key.")

        {:error, :unknown_account_source} ->
          put_flash(conn, :error, "Provider key alias not found.")

        {:error, :too_many_account_sources} ->
          put_flash(conn, :error, "At most eight aliases can be configured.")

        _ ->
          put_flash(conn, :error, "The daemon could not update that provider profile.")
      end

    target = safe_return_to(return_to, ~p"/settings/accounts")
    conn |> put_resp_header("cache-control", "no-store") |> redirect(to: target)
  end

  defp safe_return_to(rt, fallback) when is_binary(rt) do
    if String.starts_with?(rt, "/sessions/") and
         not String.starts_with?(rt, "//") and
         not String.contains?(rt, ["\\", "\r", "\n", "\t"]) do
      rt
    else
      fallback
    end
  end

  defp safe_return_to(_rt, fallback), do: fallback
end
