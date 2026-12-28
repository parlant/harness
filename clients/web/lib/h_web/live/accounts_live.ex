defmodule HWeb.AccountsLive do
  use HWeb, :live_view

  alias HWeb.{AgentSettingsComponents, Backend, Layouts, ModelCatalog}

  @tabs ~w(catalogue keys codex)

  @impl true
  def mount(params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Settings",
       active_tab: normalize_tab(params),
       flow: nil,
       poll_timer_ref: nil,
       selected_key_provider: params["provider"],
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
       provider_running: []
     )
     |> refresh()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab =
      cond do
        params["tab"] in @tabs -> params["tab"]
        is_binary(params["provider"]) and params["provider"] != "" -> "keys"
        true -> socket.assigns.active_tab
      end

    selected_key_provider =
      if tab == "keys",
        do: params["provider"] || socket.assigns.selected_key_provider,
        else: socket.assigns.selected_key_provider

    {:noreply,
     assign(socket,
       active_tab: tab,
       selected_key_provider: selected_key_provider
     )}
  end

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply, assign(socket, active_tab: tab, codex_credits_error: nil)}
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
  def terminate(_reason, socket) do
    if timer = socket.assigns[:poll_timer_ref], do: Process.cancel_timer(timer)
    :ok
  end

  @impl true
  def handle_info({:poll, ref}, %{assigns: %{flow: %{operation: ref, state: state}}} = socket)
      when state in ["starting", "pending"] do
    socket = assign(socket, :poll_timer_ref, nil)
    operation(socket, Backend.login_operation(:status, %{"operation" => ref}))
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp normalize_tab(%{"tab" => tab}) when tab in @tabs, do: tab

  defp normalize_tab(%{"provider" => provider})
       when is_binary(provider) and provider != "",
       do: "keys"

  defp normalize_tab(_), do: "catalogue"

  defp result(socket, {:ok, _}), do: {:noreply, refresh(socket)}
  defp result(socket, {:error, reason}), do: {:noreply, put_flash(socket, :error, error(reason))}

  defp operation(socket, {:ok, %{operation: ref, state: state} = flow}) do
    socket = cancel_poll_timer(socket)

    socket =
      if state in ["starting", "pending"] do
        delay =
          case Map.get(flow, :poll_after_ms) do
            ms when is_integer(ms) and ms > 0 -> ms
            _ -> 1_000
          end

        assign(socket, :poll_timer_ref, Process.send_after(self(), {:poll, ref}, delay))
      else
        socket
      end

    {:noreply, socket |> assign(:flow, flow) |> refresh()}
  end

  defp operation(socket, {:error, reason})
       when reason in [:login_not_found, :accounts_unavailable],
       do: result(socket |> cancel_poll_timer() |> assign(:flow, nil), {:error, reason})

  defp operation(socket, {:error, reason}), do: result(socket, {:error, reason})

  defp cancel_poll_timer(socket) do
    if timer = socket.assigns[:poll_timer_ref] do
      Process.cancel_timer(timer)
      assign(socket, :poll_timer_ref, nil)
    else
      socket
    end
  end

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

    {provider_catalog, provider_running} =
      case safe_provider_catalog() do
        {:ok, catalog} -> {catalog, Map.get(catalog, :running, [])}
        {:error, _} -> {nil, []}
      end

    staged_custom = if provider_catalog, do: provider_catalog.providers, else: %{}

    staged_models =
      Enum.flat_map(staged_custom, fn {id, raw} ->
        staged_provider_models(id, raw)
      end)

    groups =
      (current_models ++ stock_models ++ staged_models)
      |> Enum.uniq_by(& &1.id)
      |> Enum.group_by(& &1.provider)

    ids =
      (Map.keys(groups) ++
         Map.keys(staged_custom) ++
         provider_running ++
         Enum.map(keys, & &1.provider) ++
         if(is_nil(login_note), do: ["openai_codex"], else: []))
      |> Enum.uniq()
      |> Enum.sort()

    providers =
      Enum.map(ids, fn id ->
        models = Map.get(groups, id, []) |> Enum.sort_by(&(&1.name || &1.id))
        staged = Map.get(staged_custom, id)
        running? = id in provider_running
        custom? = not is_nil(staged) or running?

        meta =
          case staged do
            %{"name" => name} when is_binary(name) and name != "" ->
              ModelCatalog.provider(id, [%{provider_name: name} | models])

            _ ->
              ModelCatalog.provider(id, models)
          end

        Map.merge(meta, %{
          models: models,
          current_ids: current_ids,
          profile: Enum.find(keys, &(&1.provider == id)),
          custom?: custom?,
          staged?: not is_nil(staged),
          running?: running?,
          pending_removal?: running? and is_nil(staged)
        })
      end)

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
      provider_running: provider_running
    )
  end

  defp staged_provider_models(provider_id, %{"name" => provider_name, "models" => models})
       when is_map(models) do
    Enum.map(models, fn {model_id, spec} ->
      %{
        id: "#{provider_id}:#{model_id}",
        provider: provider_id,
        provider_name: provider_name,
        name: spec["name"] || model_id,
        context_window: spec["context_window"],
        max_output_tokens: spec["max_output_tokens"],
        supports_tools: true,
        supports_reasoning: spec["supports_reasoning"] == true,
        supports_images: spec["supports_images"] == true,
        price_per_million_tokens: spec["price_per_million_tokens"]
      }
    end)
  end

  defp staged_provider_models(_, _), do: []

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
                  <.link
                    :if={@provider_catalog}
                    id="add-custom-provider-link"
                    navigate={~p"/settings/providers/new"}
                    class="btn btn-sm btn-primary"
                  >
                    <.icon name={:plus} class="icon-xs" /> Add custom provider
                  </.link>
                </div>
                <p
                  :if={@provider_catalog && @provider_catalog.pending?}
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
                        <span :if={!provider.icon}>{provider.mark}</span>
                      </span>
                      <div class="account-provider-title">
                        <div class="account-provider-title-row">
                          <h3>{provider.name}</h3>
                          <span :if={provider.custom?} class="badge">Custom</span>
                          <span
                            :if={provider.custom? && !provider.running?}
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
                    <div :if={provider.staged? && @provider_catalog} class="account-provider-actions">
                      <.link
                        id={"edit-provider-#{provider.id}"}
                        navigate={~p"/settings/providers/#{provider.id}/edit"}
                        class="btn btn-sm"
                      >
                        Edit
                      </.link>
                      <form action={~p"/settings/providers/remove"} method="post">
                        <input
                          type="hidden"
                          name="_csrf_token"
                          value={Plug.CSRFProtection.get_csrf_token()}
                        />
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
                      <select class="select" name="provider" required>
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
            </div>
          </div>
        </div>
      </main>
    </div>
    """
  end
end
