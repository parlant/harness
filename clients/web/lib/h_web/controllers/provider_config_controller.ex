defmodule HWeb.ProviderConfigController do
  @moduledoc """
  CSRF-protected POST endpoints for staging and removing custom
  OpenAI-compatible provider configurations.
  """
  use HWeb, :controller

  alias HWeb.Backend

  def create(conn, %{"provider" => params} = raw_params) when is_map(params) do
    return_to = raw_params["return_to"] || params["return_to"]

    case Backend.stage_provider(params) do
      :ok ->
        conn
        |> put_flash(:info, "Provider configuration saved for the next daemon restart.")
        |> redirect(to: safe_return_to(return_to, ~p"/settings"))

      {:error, reason} ->
        conn
        |> put_flash(:error, message(reason))
        |> redirect(to: safe_return_to(return_to, edit_path(params["id"])))
    end
  end

  def create(conn, raw_params) do
    return_to = if is_map(raw_params), do: raw_params["return_to"]

    conn
    |> put_flash(:error, message(:invalid_provider_config))
    |> redirect(to: safe_return_to(return_to, ~p"/settings/providers/new"))
  end

  def remove(conn, params) when is_map(params) do
    target = safe_return_to(params["return_to"], ~p"/settings")

    payload = %{
      "id" => params["provider_id"] || params["id"],
      "revision" => params["revision"]
    }

    case Backend.remove_provider(payload) do
      :ok ->
        conn
        |> put_flash(:info, "Custom provider removed for the next daemon restart.")
        |> redirect(to: target)

      {:error, reason} ->
        conn
        |> put_flash(:error, message(reason))
        |> redirect(to: target)
    end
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
