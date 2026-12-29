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

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       catalog: nil,
       running: [],
       keys: [],
       selected: nil,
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

    {catalog, running} =
      case safe_provider_catalog() do
        {:ok, catalog} -> {catalog, Map.get(catalog, :running, [])}
        {:error, _} -> {nil, []}
      end

    keys =
      case Backend.api_keys() do
        {:ok, %{providers: providers}} -> providers
        _ -> []
      end

    selected =
      if not is_nil(catalog) and is_binary(requested) and is_map_key(catalog.providers, requested),
        do: requested,
        else: nil

    missing? =
      socket.assigns.live_action == :edit and not is_nil(catalog) and is_nil(selected)

    editor =
      if catalog && !missing? do
        build_editor(catalog, selected)
      end

    {:noreply,
     assign(socket,
       catalog: catalog,
       running: running,
       keys: keys,
       page_title:
         cond do
           missing? -> "Provider not found"
           selected -> "Edit provider · #{selected}"
           socket.assigns.live_action == :edit -> "Edit provider"
           true -> "New provider"
         end,
       selected: selected,
       missing?: missing?,
       editor: editor
     )}
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :key_profile,
        if(assigns.selected, do: Enum.find(assigns.keys, &(&1.provider == assigns.selected)))
      )

    ~H"""
    <div class="screen">
      <Layouts.app_bar
        title={if @selected, do: "Edit #{@selected}", else: "Add custom provider"}
        section={:settings}
      >
        <:leading>
          <.link
            id="provider-edit-back"
            navigate={~p"/settings"}
            class="bar-button"
            aria-label="Back to Settings"
            title="Back to Settings"
          >
            <.icon name={:chevron_left} />
          </.link>
        </:leading>
      </Layouts.app_bar>

      <main class="screen-scroll" aria-label="Custom provider editor">
        <div id="provider-edit-page" class="settings-page">
          <section class="settings-card">
            <div class="settings-pane-header">
              <div>
                <h1 id="provider-editor-heading">
                  {if @selected, do: "Edit #{@selected}", else: "Add custom provider"}
                </h1>
                <p class="muted">
                  Configure a custom OpenAI-compatible Chat Completions endpoint shared with the terminal client.
                  Changes apply on the next daemon boot.
                </p>
              </div>
              <.link navigate={~p"/settings"} class="btn btn-sm">Back to Settings</.link>
            </div>

            <p
              :if={!@catalog}
              id="provider-catalog-unavailable"
              role="alert"
              class="flash-banner flash-error"
            >
              The catalog is unavailable or invalid. Check the daemon and its openai-compatible.json file.
            </p>

            <p :if={@missing?} id="provider-not-found" role="alert" class="flash-banner flash-error">
              Custom provider not found in the saved catalog.
            </p>

            <p
              :if={@catalog && @catalog.pending?}
              id="provider-restart-required"
              class="badge badge-warn"
            >
              Saved catalog differs from the running catalog. Restart the daemon when idle to apply it.
            </p>

            <div :if={@selected} class="provider-edit-status">
              <span :if={@selected not in @running} class="badge badge-warn">
                Pending restart
              </span>
              <span :if={@selected in @running} class="badge">Registered</span>
              <span :if={@key_profile} class="muted">
                {if @key_profile.active,
                  do: "Active key alias: #{@key_profile.active}",
                  else: "No stored key"}
              </span>
            </div>

            <.form
              :let={f}
              :if={@editor}
              for={@editor}
              id="provider-config-form"
              action={~p"/settings/providers"}
            >
              <input type="hidden" name={f[:revision].name} value={f[:revision].value} />
              <div class="provider-fields">
                <label class="field-group">
                  <span class="field-label">Provider ID</span>
                  <input
                    class="input mono"
                    name={f[:id].name}
                    value={f[:id].value}
                    required
                    maxlength="32"
                    pattern="[a-z][a-z0-9_\-]{0,31}"
                    readonly={f[:id].value != ""}
                  />
                </label>
                <label class="field-group">
                  <span class="field-label">Display name</span>
                  <input
                    class="input"
                    name={f[:name].name}
                    value={f[:name].value}
                    required
                    maxlength="120"
                  />
                </label>
              </div>
              <label class="field-group">
                <span class="field-label">HTTPS base URL</span>
                <input
                  class="input mono"
                  type="url"
                  name={f[:base_url].name}
                  value={f[:base_url].value}
                  placeholder="https://router.example.invalid/v1"
                  required
                  maxlength="512"
                  readonly={f[:id].value != ""}
                />
              </label>
              <label class="field-group">
                <span class="field-label">
                  Models (JSON object keyed by exact model ID)
                </span>
                <textarea
                  class="textarea mono"
                  id="provider-models"
                  name={f[:models].name}
                  rows="14"
                  required
                  spellcheck="false"
                >{f[:models].value}</textarea>
              </label>
              <p class="muted">
                Include token limits, image and reasoning support, and USD rates per million tokens.
                Use a new provider ID for a different endpoint. Never paste credentials here.
              </p>
              <div class="provider-edit-actions">
                <button type="submit" class="btn btn-primary">Save for next restart</button>
                <.link navigate={~p"/settings"} class="btn">Cancel</.link>
              </div>
            </.form>

            <div :if={@selected && @catalog} class="provider-edit-danger">
              <div>
                <strong>Remove custom provider</strong>
                <p class="muted">
                  Removes <code>{@selected}</code>
                  from the staged catalog for the next daemon restart. Stored API key aliases remain untouched.
                </p>
              </div>
              <form action={~p"/settings/providers/remove"} method="post">
                <input
                  type="hidden"
                  name="_csrf_token"
                  value={Plug.CSRFProtection.get_csrf_token()}
                />
                <input type="hidden" name="provider_id" value={@selected} />
                <input type="hidden" name="revision" value={@catalog.revision} />
                <button
                  id="provider-edit-remove-btn"
                  type="submit"
                  class="btn btn-sm btn-danger"
                >
                  Remove provider
                </button>
              </form>
            </div>
          </section>
        </div>
      </main>
    </div>
    """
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

  defp safe_provider_catalog do
    impl = Backend.impl()

    if function_exported?(impl, :provider_catalog, 1) do
      Backend.provider_catalog()
    else
      {:error, :unavailable}
    end
  end
end
