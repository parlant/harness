defmodule HWeb.ProviderEditLive do
  @moduledoc """
  LiveView for staging or editing custom OpenAI-compatible provider entries
  stored in `openai-compatible.json`.
  """
  use HWeb, :live_view

  alias HWeb.{Backend, Layouts}

  @example_model %{
    "vendor/model-id" => %{
      "name" => "Model display name",
      "context_window" => 128_000,
      "max_output_tokens" => 8_192,
      "supports_reasoning" => false,
      "supports_images" => false,
      "price_per_million_tokens" => %{
        "input" => 0,
        "output" => 0,
        "cache_read" => 0,
        "cache_write" => 0
      }
    }
  }

  @doc "Loads custom provider editor state for `requested` provider ID (`nil` for new)."
  @spec load_editor_state(String.t() | nil, :new | :edit) :: map()
  def load_editor_state(requested, action) when action in [:new, :edit] do
    {catalog, running} =
      case Backend.provider_catalog() do
        {:ok, catalog} -> {catalog, Map.get(catalog, :running, [])}
        {:error, _} -> {nil, []}
      end

    keys =
      case Backend.api_keys() do
        {:ok, %{providers: providers}} -> providers
        _ -> []
      end

    selected =
      if not is_nil(catalog) and is_binary(requested) and is_map_key(catalog.providers, requested) do
        requested
      else
        nil
      end

    missing? = action == :edit and not is_nil(catalog) and is_nil(selected)

    editor =
      if not is_nil(catalog) and not missing? do
        build_editor(catalog, selected)
      end

    key_profile =
      if not is_nil(selected) do
        Enum.find(keys, &(&1.provider == selected))
      end

    page_title =
      cond do
        missing? -> "Provider not found"
        not is_nil(selected) -> "Edit provider · #{selected}"
        action == :edit -> "Edit provider"
        true -> "New provider"
      end

    %{
      page_title: page_title,
      catalog: catalog,
      running: running,
      keys: keys,
      selected: selected,
      key_profile: key_profile,
      missing?: missing?,
      editor: editor
    }
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Custom provider",
       catalog: nil,
       running: [],
       keys: [],
       selected: nil,
       key_profile: nil,
       missing?: false,
       editor: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    requested =
      case socket.assigns.live_action do
        :edit -> params["id"]
        _ -> params["provider"]
      end

    action = if socket.assigns.live_action == :edit, do: :edit, else: :new
    {:noreply, assign(socket, load_editor_state(requested, action))}
  end

  defp build_editor(catalog, selected) do
    provider = catalog.providers[selected] || %{}

    to_form(
      %{
        "id" => selected || "",
        "name" => provider["name"] || "",
        "base_url" => provider["base_url"] || "",
        "models" => Jason.encode!(provider["models"] || @example_model, pretty: true),
        "revision" => catalog.revision
      },
      as: :provider
    )
  end
end
