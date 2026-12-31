defmodule HWeb.AccountsLive.Components do
  @moduledoc """
  Stateless function components for `HWeb.AccountsLive`, `HWeb.ProviderEditLive`,
  and the embedded `HWeb.SettingsPaneLive` workbench pane.
  """

  use HWeb, :html

  alias HWeb.AgentSettingsComponents

  attr :embedded?, :boolean, default: false
  attr :return_to, :string, default: nil
  attr :active_tab, :string, required: true
  attr :provider_count, :integer, required: true
  attr :configured_key_count, :integer, required: true
  attr :key_count, :integer, required: true
  attr :signed_in_codex_count, :integer, required: true
  attr :source_count, :integer, required: true
  attr :provider_catalog, :map, default: nil
  attr :catalogue_note, :string, default: nil
  attr :providers, :list, required: true
  attr :keys_note, :string, default: nil
  attr :key_rows, :list, required: true
  attr :selected_key_provider, :string, default: nil
  attr :login_note, :string, default: nil
  attr :allow_credits, :boolean, required: true
  attr :provider_status_note, :string, default: nil
  attr :codex_credits_error, :string, default: nil
  attr :add_account_form, :any, required: true
  attr :sources, :list, required: true
  attr :flow, :map, default: nil

  def accounts_body(assigns) do
    ~H"""
    <div
      id="account-settings"
      class={["settings-page settings-page-wide", @embedded? && "is-embedded"]}
    >
      <header class="account-intro">
        <h1>Settings</h1>
        <p class="muted">
          Manage providers, custom endpoints, API keys, and Codex device accounts.
        </p>
      </header>

      <div class="settings-two-pane">
        <nav
          class="settings-nav"
          role="tablist"
          aria-label="Settings categories"
          aria-orientation="vertical"
        >
          <button
            id="accounts-tab-catalogue"
            type="button"
            role="tab"
            class={["settings-nav-item", @active_tab == "catalogue" && "is-active"]}
            aria-selected={to_string(@active_tab == "catalogue")}
            aria-controls="accounts-pane-catalogue"
            phx-click="select_tab"
            phx-value-tab="catalogue"
          >
            <span class="settings-nav-title">Providers &amp; models</span>
            <span class="settings-nav-meta">{@provider_count} providers</span>
          </button>
          <button
            id="accounts-tab-keys"
            type="button"
            role="tab"
            class={["settings-nav-item", @active_tab == "keys" && "is-active"]}
            aria-selected={to_string(@active_tab == "keys")}
            aria-controls="accounts-pane-keys"
            phx-click="select_tab"
            phx-value-tab="keys"
          >
            <span class="settings-nav-title">API key profiles</span>
            <span class="settings-nav-meta">
              {@configured_key_count}/{@key_count} configured
            </span>
          </button>
          <button
            id="accounts-tab-codex"
            type="button"
            role="tab"
            class={["settings-nav-item", @active_tab == "codex" && "is-active"]}
            aria-selected={to_string(@active_tab == "codex")}
            aria-controls="accounts-pane-codex"
            phx-click="select_tab"
            phx-value-tab="codex"
          >
            <span class="settings-nav-title">Codex device accounts</span>
            <span class="settings-nav-meta">
              {@signed_in_codex_count}/{@source_count} ready
            </span>
          </button>
        </nav>

        <div class="settings-pane-stack">
          <section
            id="accounts-pane-catalogue"
            role="tabpanel"
            aria-labelledby="accounts-tab-catalogue"
            class="settings-card"
            hidden={@active_tab != "catalogue"}
          >
            <div class="settings-pane-header">
              <div>
                <h2 id="catalog-heading">Providers &amp; models</h2>
                <p class="muted">
                  Built-in and custom providers in this daemon. Choose active models when
                  <.link navigate={~p"/workspaces"}>starting a session</.link>
                  or inside a session's Agent settings.
                </p>
              </div>
              <button
                :if={@provider_catalog && @embedded?}
                id="add-custom-provider-link"
                type="button"
                phx-click="open_provider_edit"
                class="btn btn-sm btn-primary"
              >
                <.icon name={:plus} class="icon-xs" /> Add custom provider
              </button>
              <.link
                :if={@provider_catalog && not @embedded?}
                id="add-custom-provider-link"
                navigate={~p"/settings/providers/new"}
                class="btn btn-sm btn-primary"
              >
                <.icon name={:plus} class="icon-xs" /> Add custom provider
              </.link>
            </div>
            <p
              :if={not is_nil(@provider_catalog) and @provider_catalog.pending?}
              id="provider-restart-required"
              class="badge badge-warn"
            >
              Saved custom provider catalog differs from the running catalog. Restart the daemon when idle to apply it.
            </p>
            <p class="muted settings-disclaimer">
              Being listed does not guarantee availability. Metadata is not a benchmark or price quote; verify current prices and terms with each provider.
            </p>
            <p :if={@catalogue_note} id="catalogue-note" role="status" class="muted">
              {@catalogue_note}
            </p>
            <div class="account-provider-grid">
              <article
                :for={provider <- @providers}
                class="account-provider"
                id={"catalog-#{provider.id}"}
              >
                <div class="account-provider-header">
                  <span class="provider-mark" aria-hidden="true">
                    <img :if={provider.icon} src={provider.icon} alt="" />
                    <span :if={is_nil(provider.icon)}>{provider.mark}</span>
                  </span>
                  <div class="account-provider-title">
                    <div class="account-provider-title-row">
                      <h3>{provider.name}</h3>
                      <span :if={provider.custom?} class="badge">Custom</span>
                      <span
                        :if={provider.custom? and not provider.running?}
                        class="badge badge-warn"
                      >
                        Pending restart
                      </span>
                      <span :if={provider.pending_removal?} class="badge badge-warn">
                        Removing on restart
                      </span>
                    </div>
                    <code>{provider.id}</code>
                  </div>
                </div>
                <p class="account-provider-desc">{provider.description}</p>
                <p class="muted account-provider-eval">
                  <strong>Consider:</strong> {provider.evaluation}
                </p>
                <div :if={provider.profile} class="account-credential-status">
                  <span class={["badge", provider.profile.active && "badge-ok"]}>
                    {if provider.profile.active,
                      do: "Stored key alias: #{provider.profile.active}",
                      else: "No stored API key"}
                  </span>
                  <button
                    type="button"
                    class="btn btn-sm"
                    phx-click="select_key_provider"
                    phx-value-provider={provider.id}
                  >
                    Manage key
                  </button>
                </div>
                <div :if={provider.id == "openai_codex"} class="account-credential-status">
                  <span class={["badge", @source_count > 0 && "badge-ok"]}>
                    {if @source_count > 0,
                      do: "#{@source_count} Codex alias(es)",
                      else: "No Codex device accounts"}
                  </span>
                  <button
                    type="button"
                    class="btn btn-sm"
                    phx-click="select_tab"
                    phx-value-tab="codex"
                  >
                    Manage device accounts
                  </button>
                </div>
                <div
                  :if={provider.staged? and not is_nil(@provider_catalog)}
                  class="account-provider-actions"
                >
                  <button
                    :if={@embedded?}
                    id={"edit-provider-#{provider.id}"}
                    type="button"
                    phx-click="open_provider_edit"
                    phx-value-provider_id={provider.id}
                    class="btn btn-sm"
                  >
                    Edit
                  </button>
                  <.link
                    :if={not @embedded?}
                    id={"edit-provider-#{provider.id}"}
                    navigate={~p"/settings/providers/#{provider.id}/edit"}
                    class="btn btn-sm"
                  >
                    Edit
                  </.link>
                  <form action={~p"/settings/providers/remove"} method="post">
                    <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
                    <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
                    <input type="hidden" name="provider_id" value={provider.id} />
                    <input type="hidden" name="revision" value={@provider_catalog.revision} />
                    <button
                      id={"remove-provider-#{provider.id}"}
                      type="submit"
                      class="btn btn-sm btn-danger"
                    >
                      Remove
                    </button>
                  </form>
                </div>
                <details :if={provider.model_count > 0} class="account-models">
                  <summary>
                    {provider.model_count} {if provider.model_count == 1,
                      do: "model",
                      else: "models"}
                  </summary>
                  <ul>
                    <li
                      :for={model <- provider.models}
                      class="account-model"
                      id={"model-#{model.id}"}
                    >
                      <div class="account-model-title">
                        <span class="model-mark" aria-hidden="true">
                          <img :if={model.display_icon} src={model.display_icon} alt="" />
                          <span :if={is_nil(model.display_icon)}>{model.display_mark}</span>
                        </span>
                        <strong>{model.name || model.id}</strong>
                      </div>
                      <code>{model.id}</code>
                      <p :if={not model.in_picker?} class="muted">
                        Not in the current picker; check provider configuration and model availability.
                      </p>
                      <p>{model.display_description}</p>
                      <p :if={not model.auto?} class="muted">
                        Context: {model[:context_window] || "unknown"} tokens · output limit: {model[
                          :max_output_tokens
                        ] || "unknown"} tokens
                        <span :if={model[:supports_tools]}> · tools advertised</span>
                        <span :if={model[:supports_reasoning]}> · reasoning advertised</span>
                        <span :if={model[:supports_images]}> · images advertised</span>
                      </p>
                      <p class="account-model-price">{model.display_price}</p>
                      <p :if={model[:unavailable_reason]} class="badge badge-warn">
                        {model[:unavailable_reason]}
                      </p>
                    </li>
                  </ul>
                </details>
                <p :if={provider.model_count == 0} class="muted">
                  No models shown for this provider.
                </p>
              </article>
            </div>
          </section>

          <section
            id="accounts-pane-keys"
            role="tabpanel"
            aria-labelledby="accounts-tab-keys"
            class="settings-card"
            hidden={@active_tab != "keys"}
          >
            <div class="settings-pane-header">
              <div>
                <h2>API-key profiles</h2>
                <p class="muted">
                  Keys are write-only and stored in the daemon vault. Saving the first alias selects it for that provider.
                </p>
              </div>
            </div>
            <p :if={@keys_note} role="alert" class="flash-banner flash-error">{@keys_note}</p>

            <form
              :if={@key_rows != []}
              id="save-api-key"
              class="api-key-form"
              action={~p"/settings/accounts/keys"}
              method="post"
              autocomplete="off"
            >
              <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
              <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
              <div class="api-key-form-grid">
                <label class="field-group">
                  <span class="field-label">Provider</span>
                  <select class="select" name="provider" required>
                    <option
                      :for={profile <- @key_rows}
                      value={profile.provider}
                      selected={profile.provider == @selected_key_provider}
                    >
                      {profile.meta.name} ({profile.provider})
                    </option>
                  </select>
                </label>
                <label class="field-group">
                  <span class="field-label">Alias</span>
                  <input
                    class="input mono"
                    name="source"
                    value="default"
                    required
                    maxlength="32"
                    pattern="[a-z][a-z0-9_-]{0,31}"
                  />
                </label>
                <label class="field-group api-key-secret-field">
                  <span class="field-label">API key</span>
                  <input
                    class="input mono"
                    type="password"
                    name="api_key"
                    required
                    maxlength="2048"
                    autocomplete="new-password"
                    placeholder="sk-..."
                  />
                </label>
              </div>
              <div class="api-key-form-actions">
                <button class="btn btn-primary" type="submit">Save key</button>
              </div>
            </form>

            <div :if={@key_rows != []} class="api-key-provider-list">
              <article
                :for={profile <- @key_rows}
                class={[
                  "api-key-provider-card",
                  profile.provider == @selected_key_provider && "is-selected"
                ]}
                id={"key-provider-#{profile.provider}"}
              >
                <.key_provider_header profile={profile} meta={profile.meta} />

                <div :if={profile.sources != []} class="api-key-aliases">
                  <div
                    :for={source <- profile.sources}
                    id={"key-#{profile.provider}-#{source}"}
                    class="api-key-alias-row"
                  >
                    <div class="api-key-alias-name">
                      <span class="mono">{source}</span>
                      <span :if={source == profile.active} class="badge badge-ok">active</span>
                    </div>
                    <div class="api-key-alias-actions">
                      <form
                        :if={source != profile.active}
                        action={~p"/settings/accounts/keys/use"}
                        method="post"
                      >
                        <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
                        <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
                        <input type="hidden" name="provider" value={profile.provider} />
                        <input type="hidden" name="source" value={source} />
                        <button type="submit" class="btn btn-sm">Use alias</button>
                      </form>
                      <form action={~p"/settings/accounts/keys/remove"} method="post">
                        <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
                        <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
                        <input type="hidden" name="provider" value={profile.provider} />
                        <input type="hidden" name="source" value={source} />
                        <button type="submit" class="btn btn-sm btn-danger">Remove</button>
                      </form>
                    </div>
                  </div>
                </div>
              </article>
            </div>
          </section>

          <section
            id="accounts-pane-codex"
            role="tabpanel"
            aria-labelledby="accounts-tab-codex"
            class="settings-card"
            hidden={@active_tab != "codex"}
          >
            <div id="codex-accounts" class="codex-pane">
              <div class="settings-pane-header">
                <div class="api-key-provider-ident">
                  <span class="provider-mark" aria-hidden="true">
                    <img src="/assets/images/catalog/openai.svg" alt="" />
                  </span>
                  <div>
                    <h2>Codex device accounts</h2>
                    <p class="muted">
                      Shared across this daemon's terminal and web clients via OpenAI device sign-in.
                    </p>
                  </div>
                </div>
              </div>

              <p :if={@login_note} role="alert" class="flash-banner flash-error">{@login_note}</p>

              <AgentSettingsComponents.codex_credits_toggle
                :if={is_nil(@login_note)}
                id="accounts-codex-credits"
                allow_credits={@allow_credits}
                status_note={@provider_status_note}
                error={@codex_credits_error}
                event="toggle_codex_credits"
              />

              <p :if={@provider_status_note} id="provider-status-note" class="muted sr-only">
                {@provider_status_note}
              </p>

              <.form
                :if={is_nil(@login_note)}
                for={@add_account_form}
                id="add-account"
                class="codex-add-form"
                phx-submit="add"
              >
                <label class="field-group">
                  <span class="field-label">Account alias</span>
                  <div class="codex-add-row">
                    <input
                      id="account-alias"
                      class="input mono"
                      name={@add_account_form[:source].name}
                      type="text"
                      value={@add_account_form[:source].value}
                      maxlength="32"
                      pattern="[a-z][a-z0-9_-]{0,31}"
                      required
                    />
                    <button class="btn" type="submit">Add alias</button>
                  </div>
                </label>
              </.form>

              <div :if={@sources != []} class="codex-account-list">
                <div
                  :for={source <- @sources}
                  id={"account-#{source.id}"}
                  class="codex-account-row"
                >
                  <div class="codex-account-meta">
                    <div class="codex-account-title">
                      <strong class="mono">{source.id}</strong>
                      <span class={[
                        "badge",
                        source.state == "available" && "badge-ok",
                        source.state in ["reauth_required", "not_signed_in"] && "badge-warn"
                      ]}>
                        {String.replace(source.state, "_", " ")}
                      </span>
                      <span :if={source.active} class="badge">stock active</span>
                    </div>
                    <span :if={source[:status_note]} class="badge mono codex-pool-note">
                      {source.status_note}
                    </span>
                  </div>
                  <div class="codex-account-actions">
                    <button
                      type="button"
                      class="btn btn-sm"
                      phx-click="login"
                      phx-value-source={source.id}
                    >
                      Sign in
                    </button>
                    <button
                      :if={not source.active}
                      type="button"
                      class="btn btn-sm"
                      phx-click="activate"
                      phx-value-source={source.id}
                    >
                      Use in stock mode
                    </button>
                    <button
                      type="button"
                      class="btn btn-sm btn-danger"
                      phx-click="remove"
                      phx-value-source={source.id}
                    >
                      Remove
                    </button>
                  </div>
                </div>
              </div>

              <div :if={@sources == [] and is_nil(@login_note)} class="codex-empty-cta">
                <p class="muted">No Codex device aliases configured yet.</p>
                <button
                  type="button"
                  class="btn btn-primary"
                  phx-click="login"
                  phx-value-source="default"
                >
                  Set up device login
                </button>
              </div>

              <section :if={@flow} id="device-flow" class="codex-device-flow">
                <div class="codex-device-flow-row">
                  <strong>Login for <code>{@flow.source}</code></strong>
                  <span class="badge">{@flow.state}</span>
                </div>
                <p :if={Map.has_key?(@flow, :user_code)}>
                  Open
                  <a
                    href="https://auth.openai.com/codex/device"
                    target="_blank"
                    rel="noopener noreferrer"
                  >
                    OpenAI device verification
                  </a>
                  and enter <code class="codex-user-code">{Map.get(@flow, :user_code)}</code>.
                  Approve only the login you initiated.
                </p>
                <button
                  :if={@flow.state in ["starting", "pending"]}
                  type="button"
                  class="btn btn-sm"
                  phx-click="cancel"
                >
                  Cancel login
                </button>
              </section>
            </div>
          </section>
        </div>
      </div>
    </div>
    """
  end

  attr :embedded?, :boolean, default: false
  attr :return_to, :string, default: nil
  attr :catalog, :map, default: nil
  attr :running, :list, default: []
  attr :selected, :string, default: nil
  attr :key_profile, :map, default: nil
  attr :missing?, :boolean, default: false
  attr :editor, :any, default: nil

  def provider_edit_body(assigns) do
    ~H"""
    <div id="provider-edit-page" class={["settings-page", @embedded? && "is-embedded"]}>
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
          <button
            :if={@embedded?}
            id="provider-edit-back-btn"
            type="button"
            phx-click="close_provider_edit"
            class="btn btn-sm"
          >
            Back to Settings
          </button>
          <.link :if={not @embedded?} navigate={~p"/settings"} class="btn btn-sm">
            Back to Settings
          </.link>
        </div>

        <p
          :if={is_nil(@catalog)}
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
          :if={not is_nil(@catalog) and @catalog.pending?}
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
          :if={@editor}
          for={@editor}
          id="provider-config-form"
          action={~p"/settings/providers"}
        >
          <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
          <input
            type="hidden"
            id={@editor[:revision].id}
            name={@editor[:revision].name}
            value={@editor[:revision].value}
          />
          <div class="provider-fields">
            <label class="field-group">
              <span class="field-label">Provider ID</span>
              <input
                id={@editor[:id].id}
                class="input mono"
                name={@editor[:id].name}
                value={@editor[:id].value}
                required
                maxlength="32"
                pattern="[a-z][a-z0-9_\-]{0,31}"
                readonly={@editor[:id].value != ""}
              />
            </label>
            <label class="field-group">
              <span class="field-label">Display name</span>
              <input
                id={@editor[:name].id}
                class="input"
                name={@editor[:name].name}
                value={@editor[:name].value}
                required
                maxlength="120"
              />
            </label>
          </div>
          <label class="field-group">
            <span class="field-label">HTTPS base URL</span>
            <input
              id={@editor[:base_url].id}
              class="input mono"
              type="url"
              name={@editor[:base_url].name}
              value={@editor[:base_url].value}
              placeholder="https://router.example.invalid/v1"
              required
              maxlength="512"
              readonly={@editor[:id].value != ""}
            />
          </label>
          <label class="field-group">
            <span class="field-label">
              Models (JSON object keyed by exact model ID)
            </span>
            <textarea
              class="textarea mono"
              id="provider-models"
              name={@editor[:models].name}
              rows="14"
              required
              spellcheck="false"
            >{@editor[:models].value}</textarea>
          </label>
          <p class="muted">
            Include token limits, image and reasoning support, and USD rates per million tokens.
            Use a new provider ID for a different endpoint. Never paste credentials here.
          </p>
          <div class="provider-edit-actions">
            <button type="submit" class="btn btn-primary">Save for next restart</button>
            <button
              :if={@embedded?}
              type="button"
              phx-click="close_provider_edit"
              class="btn"
            >
              Cancel
            </button>
            <.link :if={not @embedded?} navigate={~p"/settings"} class="btn">Cancel</.link>
          </div>
        </.form>

        <div :if={not is_nil(@selected) and not is_nil(@catalog)} class="provider-edit-danger">
          <div>
            <strong>Remove custom provider</strong>
            <p class="muted">
              Removes <code>{@selected}</code>
              from the staged catalog for the next daemon restart. Stored API key aliases remain untouched.
            </p>
          </div>
          <form action={~p"/settings/providers/remove"} method="post">
            <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
            <input :if={@return_to} type="hidden" name="return_to" value={@return_to} />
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
    """
  end

  attr :profile, :map, required: true
  attr :meta, :map, required: true

  def key_provider_header(assigns) do
    ~H"""
    <header class="api-key-provider-header">
      <div class="api-key-provider-ident">
        <span class="provider-mark provider-mark-sm" aria-hidden="true">
          <img :if={@meta.icon} src={@meta.icon} alt="" />
          <span :if={is_nil(@meta.icon)}>{@meta.mark}</span>
        </span>
        <div>
          <h3>{@meta.name}</h3>
          <code class="muted">{@profile.provider}</code>
        </div>
      </div>
      <span class={["badge", @profile.active && "badge-ok"]}>
        {if @profile.active, do: "active: #{@profile.active}", else: "no stored key"}
      </span>
    </header>
    """
  end
end
