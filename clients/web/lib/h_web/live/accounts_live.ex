defmodule HWeb.AccountsLive do
  use HWeb, :live_view

  alias HWeb.{AgentSettingsComponents, Backend, Layouts, ModelCatalog}

  @tabs ~w(catalogue keys codex providers)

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
  def mount(params, _session, socket) do
    action = socket.assigns.live_action

    {:ok,
     socket
     |> assign(
       active_tab: normalize_tab(params, action),
       flow: nil,
       selected_key_provider: if(action != :providers, do: params["provider"]),
       selected_custom_provider: if(action == :providers, do: params["provider"]),
       sources: [],
       allow_credits: false,
       codex_credits_error: nil,
       provider_status_note: nil,
       login_note: nil,
       keys: [],
       providers: [],
       catalogue_note: nil,
       keys_note: nil,
       provider_catalog: nil,
       provider_editor: nil,
       provider_running: [],
       model_groups: %{}
     )
     |> refresh()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    action = socket.assigns.live_action

    tab =
      cond do
        params["tab"] in @tabs -> params["tab"]
        action == :providers -> "providers"
        is_binary(params["provider"]) and params["provider"] != "" -> "keys"
        true -> socket.assigns.active_tab
      end

    selected_key_provider =
      if tab == "keys",
        do: params["provider"] || socket.assigns.selected_key_provider,
        else: socket.assigns.selected_key_provider

    selected_custom_provider =
      if tab == "providers",
        do: params["provider"],
        else: socket.assigns.selected_custom_provider

    editor =
      if tab == "providers" do
        build_provider_editor(socket.assigns.provider_catalog, selected_custom_provider)
      else
        socket.assigns.provider_editor
      end

    {:noreply,
     assign(socket,
       active_tab: tab,
       selected_key_provider: selected_key_provider,
       selected_custom_provider: selected_custom_provider,
       provider_editor: editor
     )}
  end

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply, assign(socket, active_tab: tab, codex_credits_error: nil)}
  end

  def handle_event("select_custom_provider", %{"provider" => provider}, socket)
      when is_binary(provider) do
    selected = if provider == "", do: nil, else: provider

    {:noreply,
     assign(socket,
       active_tab: "providers",
       selected_custom_provider: selected,
       provider_editor: build_provider_editor(socket.assigns.provider_catalog, selected)
     )}
  end

  def handle_event("select_key_provider", %{"provider" => provider}, socket)
      when is_binary(provider) do
    {:noreply, assign(socket, active_tab: "keys", selected_key_provider: provider)}
  end

  def handle_event("toggle_codex_credits", %{"allow_credits" => raw}, socket)
      when raw in ["true", "false"] do
    allow = raw == "true"

    case Backend.set_codex_credits(%{"allow_credits" => allow}) do
      {:ok, %{allow_credits: saved}} ->
        {:noreply,
         socket
         |> assign(allow_credits: saved, codex_credits_error: nil)
         |> refresh()}

      {:error, reason} ->
        {:noreply, assign(socket, :codex_credits_error, error(reason))}
    end
  end

  def handle_event("add", %{"source" => source}, socket) do
    result(socket, Backend.add_account(%{"source" => source}))
  end

  def handle_event("activate", %{"source" => source}, socket) do
    result(socket, Backend.activate_account(%{"source" => source}))
  end

  def handle_event("remove", %{"source" => source}, socket) do
    result(socket, Backend.remove_account(%{"source" => source}))
  end

  def handle_event("login", %{"source" => source}, socket) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    params = %{"provider" => "openai_codex", "request_id" => id, "source" => source}
    operation(socket, Backend.start_login(params))
  end

  def handle_event("cancel", _params, %{assigns: %{flow: %{operation: ref}}} = socket) do
    operation(socket, Backend.login_operation(:cancel, %{"operation" => ref}))
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:poll, ref}, %{assigns: %{flow: %{operation: ref, state: state}}} = socket)
      when state in ["starting", "pending"] do
    operation(socket, Backend.login_operation(:status, %{"operation" => ref}))
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp normalize_tab(%{"tab" => tab}, _action) when tab in @tabs, do: tab
  defp normalize_tab(_params, :providers), do: "providers"

  defp normalize_tab(%{"provider" => provider}, _action)
       when is_binary(provider) and provider != "",
       do: "keys"

  defp normalize_tab(_, _), do: "catalogue"

  defp result(socket, {:ok, _}), do: {:noreply, refresh(socket)}
  defp result(socket, {:error, reason}), do: {:noreply, put_flash(socket, :error, error(reason))}

  defp operation(socket, {:ok, %{operation: ref, state: state} = flow}) do
    if state in ["starting", "pending"], do: Process.send_after(self(), {:poll, ref}, 1000)
    {:noreply, socket |> assign(:flow, flow) |> refresh()}
  end

  defp operation(socket, {:error, reason})
       when reason in [:login_not_found, :accounts_unavailable],
       do: result(assign(socket, :flow, nil), {:error, reason})

  defp operation(socket, {:error, reason}), do: result(socket, {:error, reason})

  defp refresh(socket) do
    {sources, allow_credits, provider_status_note, login_note} =
      case Backend.discover_logins() do
        {:ok, %{providers: providers}} ->
          case Enum.find(providers, &(&1.id == "openai_codex")) do
            nil ->
              {[], false, nil, "Codex device login is not available from this daemon."}

            provider ->
              {provider.sources, Map.get(provider, :allow_credits, false) == true,
               provider[:status_note], nil}
          end

        _ ->
          {[], false, nil,
           "Codex account status is unavailable. Check the daemon before signing in."}
      end

    {keys, keys_note} =
      case Backend.api_keys() do
        {:ok, %{providers: providers}} -> {providers, nil}
        _ -> {[], "API-key profiles are unavailable. Check the daemon before managing keys."}
      end

    current_models = Backend.list_models()
    current_ids = MapSet.new(current_models, & &1.id)

    {stock_models, catalogue_note} =
      case Backend.list_all_stock_models() do
        {:ok, []} ->
          {[], "The daemon returned no stock models. Showing the current model list instead."}

        {:ok, models} when is_list(models) ->
          {models, nil}

        _ ->
          {[], "The full stock catalogue is unavailable. Showing the current model list instead."}
      end

    stock_by_id = Map.new(stock_models, &{&1.id, &1})

    # Preserve live availability and prefer its rates, but retain stock rates
    # when the picker projection omits them or supplies no rate map.
    current_models =
      Enum.map(current_models, fn model ->
        stock = Map.get(stock_by_id, model.id, %{})
        merged = Map.merge(stock, model)

        if is_nil(model[:price_per_million_tokens]) and is_map(stock[:price_per_million_tokens]),
          do: Map.put(merged, :price_per_million_tokens, stock.price_per_million_tokens),
          else: merged
      end)

    groups =
      (current_models ++ stock_models)
      |> Enum.uniq_by(& &1.id)
      |> Enum.group_by(& &1.provider)

    ids =
      (Map.keys(groups) ++
         Enum.map(keys, & &1.provider) ++
         if(is_nil(login_note), do: ["openai_codex"], else: []))
      |> Enum.uniq()
      |> Enum.sort()

    providers =
      Enum.map(ids, fn id ->
        models = Map.get(groups, id, []) |> Enum.sort_by(&(&1.name || &1.id))

        Map.merge(ModelCatalog.provider(id, models), %{
          models: models,
          current_ids: current_ids,
          profile: Enum.find(keys, &(&1.provider == id))
        })
      end)

    {provider_catalog, provider_running} =
      case safe_provider_catalog() do
        {:ok, catalog} -> {catalog, Map.get(catalog, :running, [])}
        {:error, _} -> {nil, []}
      end

    provider_editor =
      build_provider_editor(provider_catalog, socket.assigns.selected_custom_provider)

    assign(socket,
      sources: sources,
      allow_credits: allow_credits,
      provider_status_note: provider_status_note,
      login_note: login_note,
      keys: keys,
      providers: providers,
      catalogue_note: catalogue_note,
      keys_note: keys_note,
      provider_catalog: provider_catalog,
      provider_editor: provider_editor,
      provider_running: provider_running,
      model_groups: Enum.group_by(current_models, & &1.provider)
    )
  end

  defp build_provider_editor(nil, _selected), do: nil

  defp build_provider_editor(catalog, selected) do
    selected =
      if is_binary(selected) and is_map_key(catalog.providers, selected), do: selected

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

  defp custom_provider_count(nil), do: 0
  defp custom_provider_count(%{providers: providers}), do: map_size(providers)

  defp safe_provider_catalog do
    impl = Application.get_env(:harness_web, :backend, HWeb.Backend.InVM)

    if function_exported?(impl, :provider_catalog, 1) do
      Backend.provider_catalog()
    else
      {:error, :unavailable}
    end
  end

  defp provider_meta(providers, id) do
    Enum.find(providers, &(&1.id == id)) || ModelCatalog.provider(id, [])
  end

  defp configured_key_count(keys), do: Enum.count(keys, &(&1.sources != []))
  defp signed_in_codex_count(sources), do: Enum.count(sources, &(&1.state == "available"))

  defp error(:credential_unavailable), do: "Sign into that alias before selecting it."
  defp error(:login_busy), do: "A login or credential refresh is already running."
  defp error(:too_many_account_sources), do: "At most eight aliases can be configured."
  defp error(:invalid_login_request), do: "Enter a valid account alias."
  defp error(:unknown_account_source), do: "Account alias not found."
  defp error(_), do: "The daemon could not complete the account operation."

  @impl true
  def render(assigns) do
    ~H"""
    <div class="screen">
      <Layouts.app_bar title="Settings" section={:settings} />
      <main class="screen-scroll" aria-label="Settings">
        <div id="account-settings" class="settings-page settings-page-wide">
          <header class="account-intro">
            <h1>Settings</h1>
            <p class="muted">
              Manage provider credentials, Codex device accounts, custom endpoints, and browse the running model catalogue.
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
                <span class="settings-nav-title">Model catalogue</span>
                <span class="settings-nav-meta">{length(@providers)} providers</span>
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
                  {configured_key_count(@keys)}/{length(@keys)} configured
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
                  {signed_in_codex_count(@sources)}/{length(@sources)} ready
                </span>
              </button>
              <button
                id="accounts-tab-providers"
                type="button"
                role="tab"
                class={["settings-nav-item", @active_tab == "providers" && "is-active"]}
                aria-selected={to_string(@active_tab == "providers")}
                aria-controls="accounts-pane-providers"
                phx-click="select_tab"
                phx-value-tab="providers"
              >
                <span class="settings-nav-title">Providers</span>
                <span class="settings-nav-meta">
                  {custom_provider_count(@provider_catalog)} custom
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
                    <h2 id="catalog-heading">Provider &amp; model catalogue</h2>
                    <p class="muted">
                      Running stock catalogue and current model list. Choose active models when
                      <.link navigate={~p"/workspaces"}>starting a session</.link>
                      or inside a session's Agent settings.
                    </p>
                  </div>
                </div>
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
                        <span :if={!provider.icon}>{provider.mark}</span>
                      </span>
                      <div class="account-provider-title">
                        <h3>{provider.name}</h3>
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
                      <span class={["badge", @sources != [] && "badge-ok"]}>
                        {if @sources != [],
                          do: "#{length(@sources)} Codex alias(es)",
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
                    <details :if={provider.models != []} class="account-models">
                      <summary>
                        {length(provider.models)} {if length(provider.models) == 1,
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
                              <img
                                :if={ModelCatalog.model_icon(model)}
                                src={ModelCatalog.model_icon(model)}
                                alt=""
                              />
                              <span :if={!ModelCatalog.model_icon(model)}>
                                {ModelCatalog.model_mark(model)}
                              </span>
                            </span>
                            <strong>{model.name || model.id}</strong>
                          </div>
                          <code>{model.id}</code>
                          <p :if={!MapSet.member?(provider.current_ids, model.id)} class="muted">
                            Not in the current picker; check provider configuration and model availability.
                          </p>
                          <p>{ModelCatalog.description(model)}</p>
                          <p :if={!ModelCatalog.auto?(model)} class="muted">
                            Context: {model[:context_window] || "unknown"} tokens · output limit: {model[
                              :max_output_tokens
                            ] || "unknown"} tokens
                            <span :if={model[:supports_tools]}> · tools advertised</span>
                            <span :if={model[:supports_reasoning]}> · reasoning advertised</span>
                            <span :if={model[:supports_images]}> · images advertised</span>
                          </p>
                          <p class="account-model-price">{ModelCatalog.price(model)}</p>
                          <p :if={model[:unavailable_reason]} class="badge badge-warn">
                            {model[:unavailable_reason]}
                          </p>
                        </li>
                      </ul>
                    </details>
                    <p :if={provider.models == []} class="muted">
                      No models shown for this provider.
                    </p>
                  </article>
                </div>
                <p class="muted">
                  Manage custom endpoints under <button
                    type="button"
                    class="btn btn-sm"
                    phx-click="select_tab"
                    phx-value-tab="providers"
                  >
                    Providers
                  </button>. Saved changes may require a restart.
                </p>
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
                  :if={@keys != []}
                  id="save-api-key"
                  class="api-key-form"
                  action={~p"/settings/accounts/keys"}
                  method="post"
                  autocomplete="off"
                >
                  <input
                    type="hidden"
                    name="_csrf_token"
                    value={Plug.CSRFProtection.get_csrf_token()}
                  />
                  <div class="api-key-form-grid">
                    <label class="field-group">
                      <span class="field-label">Provider</span>
                      <select class="input" name="provider" required>
                        <option
                          :for={profile <- @keys}
                          value={profile.provider}
                          selected={profile.provider == @selected_key_provider}
                        >
                          {provider_meta(@providers, profile.provider).name} ({profile.provider})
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

                <div :if={@keys != []} class="api-key-provider-list">
                  <article
                    :for={profile <- @keys}
                    class={[
                      "api-key-provider-card",
                      profile.provider == @selected_key_provider && "is-selected"
                    ]}
                    id={"key-provider-#{profile.provider}"}
                  >
                    <% meta = provider_meta(@providers, profile.provider) %>
                    <header class="api-key-provider-header">
                      <div class="api-key-provider-ident">
                        <span class="provider-mark provider-mark-sm" aria-hidden="true">
                          <img :if={meta.icon} src={meta.icon} alt="" />
                          <span :if={!meta.icon}>{meta.mark}</span>
                        </span>
                        <div>
                          <h3>{meta.name}</h3>
                          <code class="muted">{profile.provider}</code>
                        </div>
                      </div>
                      <span class={["badge", profile.active && "badge-ok"]}>
                        {if profile.active, do: "active: #{profile.active}", else: "no stored key"}
                      </span>
                    </header>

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
                            <input
                              type="hidden"
                              name="_csrf_token"
                              value={Plug.CSRFProtection.get_csrf_token()}
                            />
                            <input type="hidden" name="provider" value={profile.provider} />
                            <input type="hidden" name="source" value={source} />
                            <button type="submit" class="btn btn-sm">Use alias</button>
                          </form>
                          <form action={~p"/settings/accounts/keys/remove"} method="post">
                            <input
                              type="hidden"
                              name="_csrf_token"
                              value={Plug.CSRFProtection.get_csrf_token()}
                            />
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
                    :if={!@login_note}
                    id="accounts-codex-credits"
                    allow_credits={@allow_credits}
                    status_note={@provider_status_note}
                    error={@codex_credits_error}
                    event="toggle_codex_credits"
                  />

                  <p :if={@provider_status_note} id="provider-status-note" class="muted sr-only">
                    {@provider_status_note}
                  </p>

                  <form
                    :if={!@login_note}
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
                          name="source"
                          type="text"
                          value="default"
                          maxlength="32"
                          pattern="[a-z][a-z0-9_-]{0,31}"
                          required
                        />
                        <button class="btn" type="submit">Add alias</button>
                      </div>
                    </label>
                  </form>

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
                          :if={!source.active}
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

                  <div :if={@sources == [] && !@login_note} class="codex-empty-cta">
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
                      >OpenAI device verification</a>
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

              <section
                id="accounts-pane-providers"
                role="tabpanel"
                aria-labelledby="accounts-tab-providers"
                class="settings-card"
                hidden={@active_tab != "providers"}
              >
                <div id="provider-settings" class="settings-providers-pane">
                  <div class="settings-pane-header">
                    <div>
                      <h2 id="named-providers-heading">Named Chat Completions providers</h2>
                      <p class="muted">
                        Manage custom OpenAI-compatible endpoints shared with the terminal client.
                      </p>
                    </div>
                    <button
                      :if={@provider_catalog}
                      type="button"
                      class="btn btn-sm"
                      phx-click="select_custom_provider"
                      phx-value-provider=""
                    >
                      Add provider
                    </button>
                  </div>

                  <p :if={!@provider_catalog} id="provider-catalog-unavailable" role="alert">
                    The catalog is unavailable or invalid. Check the daemon and its openai-compatible.json file.
                  </p>
                  <p
                    :if={@provider_catalog && @provider_catalog.pending?}
                    id="provider-restart-required"
                    class="badge badge-warn"
                  >
                    Saved catalog differs from the running catalog. Restart the daemon when idle to apply it.
                  </p>
                  <ul
                    :if={@provider_catalog && map_size(@provider_catalog.providers) > 0}
                    class="provider-list"
                  >
                    <li :for={{id, provider} <- Enum.sort(@provider_catalog.providers)}>
                      <.link patch={~p"/settings/providers?#{[provider: id]}"}>
                        <strong>{provider["name"]}</strong> <code>{id}</code>
                      </.link>
                      <span class="muted">{map_size(provider["models"])} models</span>
                      <span :if={id not in @provider_running} class="badge badge-warn">
                        Pending restart
                      </span>
                      <span :if={id in @provider_running} class="badge">Registered</span>
                      <% profile = Enum.find(@keys, &(&1.provider == id)) %>
                      <span :if={profile} class="muted">
                        {if profile.active,
                          do: "Active key alias: #{profile.active}",
                          else: "No stored key"}
                      </span>
                    </li>
                  </ul>
                  <p
                    :if={@provider_catalog && map_size(@provider_catalog.providers) == 0}
                    class="muted"
                  >
                    No named providers configured yet.
                  </p>

                  <div :if={@provider_editor} class="settings-subsection">
                    <h3 id="provider-editor-heading">
                      {if @provider_editor[:id].value == "",
                        do: "Add a named provider",
                        else: "Edit #{@provider_editor[:id].value}"}
                    </h3>
                    <p class="muted">
                      Changes apply on the next daemon boot. Use a new provider ID for a different endpoint.
                      Manage API keys under the API key profiles tab.
                    </p>
                    <.form
                      :let={f}
                      for={@provider_editor}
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
                          class="input mono"
                          id="provider-models"
                          name={f[:models].name}
                          rows="14"
                          required
                          spellcheck="false"
                        >{f[:models].value}</textarea>
                      </label>
                      <p class="muted">
                        Include token limits, image and reasoning support, and USD rates per million tokens. Never paste credentials here.
                      </p>
                      <button type="submit" class="btn btn-primary">Save for next restart</button>
                    </.form>
                  </div>

                  <div class="settings-subsection">
                    <h3 id="stock-providers-heading">Stock providers in the active catalog</h3>
                    <ul class="provider-list">
                      <li :for={{id, models} <- Enum.sort(Map.drop(@model_groups, @provider_running))}>
                        <code>{id}</code>
                        <span class="muted">{length(models)} models · built-in</span>
                      </li>
                    </ul>
                    <p class="muted">
                      Stock endpoints and extension settings are not editable here.
                    </p>
                  </div>
                </div>
              </section>
            </div>
          </div>
        </div>
      </main>
    </div>
    """
  end
end
