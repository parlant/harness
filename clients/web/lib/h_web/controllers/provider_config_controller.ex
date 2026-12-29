defmodule HWeb.ProviderConfigController do
  @moduledoc """
  CSRF-protected POST endpoints for staging and removing custom
  OpenAI-compatible provider configurations.
  """
  use HWeb, :controller

  alias HWeb.Backend

  def create(conn, %{"provider" => params}) when is_map(params) do
    case Backend.stage_provider(params) do
      :ok ->
        conn
        |> put_flash(:info, "Provider configuration saved for the next daemon restart.")
        |> redirect(to: ~p"/settings")

      {:error, reason} ->
        conn
        |> put_flash(:error, message(reason))
        |> redirect(to: edit_path(params["id"]))
    end
  end

  def create(conn, _params) do
    conn
    |> put_flash(:error, message(:invalid_provider_config))
    |> redirect(to: ~p"/settings/providers/new")
  end

  def remove(conn, params) when is_map(params) do
    payload = %{
      "id" => params["provider_id"] || params["id"],
      "revision" => params["revision"]
    }

    case Backend.remove_provider(payload) do
      :ok ->
        conn
        |> put_flash(:info, "Custom provider removed for the next daemon restart.")
        |> redirect(to: ~p"/settings")

      {:error, reason} ->
        conn
        |> put_flash(:error, message(reason))
        |> redirect(to: ~p"/settings")
    end
  end

  defp edit_path(id) when is_binary(id) and id != "" do
    if Regex.match?(~r/\A[a-z][a-z0-9_-]{0,31}\z/, id) do
      ~p"/settings/providers/#{id}/edit"
    else
      ~p"/settings/providers/new"
    end
  end

  defp edit_path(_), do: ~p"/settings/providers/new"

  defp message(:invalid_provider_config),
    do: "Invalid provider ID, HTTPS URL, or model catalog. Check the fields and try again."

  defp message(:stale_provider_config),
    do: "The catalog changed while you were editing it. Reopen the provider before saving again."

  defp message(:provider_key_binding),
    do: "That provider ID is already bound. Use a new ID for a different endpoint."

  defp message(:unknown_provider_config),
    do: "That custom provider is no longer in the saved catalog."

  defp message(_), do: "The daemon could not save the provider catalog."
end
