defmodule HWeb.AccountsLive do
  use HWeb, :live_view

  alias HWeb.{Backend, Layouts, ModelCatalog}

  @impl true
  def mount(params, _session, socket) do
    {:ok,
     socket
     |> assign(
       flow: nil,
       selected_key_provider: params["provider"],
       sources: [],
       provider_status_note: nil,
       login_note: nil,
       keys: [],
       providers: [],
       catalogue_note: nil,
       keys_note: nil
     )
     |> refresh()}
  end

  @impl true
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
    {sources, provider_status_note, login_note} =
      case Backend.discover_logins() do
        {:ok, %{providers: providers}} ->
          case Enum.find(providers, &(&1.id == "openai_codex")) do
            nil -> {[], nil, "Codex device login is not available from this daemon."}
            provider -> {provider.sources, provider[:status_note], nil}
          end

        _ ->
          {[], nil, "Codex account status is unavailable. Check the daemon before signing in."}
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

    assign(socket,
      sources: sources,
      provider_status_note: provider_status_note,
      login_note: login_note,
      keys: keys,
      providers: providers,
      catalogue_note: catalogue_note,
      keys_note: keys_note
    )
  end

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
      <Layouts.app_bar title="Keys & accounts" section={:accounts} />
      <main class="screen-scroll" aria-label="Keys and accounts">
        <div id="account-settings" class="settings-page">
          <header class="account-intro">
            <h1>Providers, models &amp; credentials</h1>
            <p class="muted">
              Explore the running catalogue and manage credentials shared by the daemon's clients.
            </p>
          </header>
          <section class="settings-card" aria-labelledby="catalog-heading">
            <h2 id="catalog-heading">Provider &amp; model catalogue</h2>
            <p class="muted">
              The daemon's bounded stock catalogue and current model list are shown. Being in the picker does not guarantee availability. Metadata is not a benchmark or a price quote. Verify current prices and terms with the provider.
            </p>
            <p class="muted">
              Choose from currently available models when
              <.link navigate={~p"/workspaces"}>starting a session</.link>
              or in an existing session's Agent settings. Catalogue entries do not change your selection.
            </p>
            <p class="muted">
              The local icons are illustrative marks, not official logos; initials are used for other providers.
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
                  <div>
                    <h3>{provider.name}</h3><code>{provider.id}</code>
                  </div>
                </div>
                <p>{provider.description}</p>
                <p class="muted"><strong>Consider:</strong> {provider.evaluation}</p>
                <p :if={provider.profile} class="account-credential-status">
                  {if provider.profile.active,
                    do: "Stored key alias: #{provider.profile.active}",
                    else: "No stored API key"} ·
                  <.link href={~p"/settings/accounts?#{[provider: provider.id]}" <> "#save-api-key"}>Manage key</.link>
                </p>
                <p :if={provider.id == "openai_codex"} class="account-credential-status">
                  <a href="#codex-accounts">Manage device accounts</a>
                </p>
                <details :if={provider.models != []} class="account-models">
                  <summary>{length(provider.models)} models</summary>
                  <ul>
                    <li :for={model <- provider.models} class="account-model" id={"model-#{model.id}"}>
                      <div class="account-model-title">
                        <span class="model-mark" aria-hidden="true">
                          <img
                            :if={ModelCatalog.model_icon(model)}
                            src={ModelCatalog.model_icon(model)}
                            alt=""
                          />
                          <span :if={!ModelCatalog.model_icon(model)}>{ModelCatalog.model_mark(model)}</span>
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
              Manage custom endpoints in <.link navigate={~p"/settings/providers"}>Providers</.link>. Saved changes may require a restart.
            </p>
          </section>
          <section class="settings-card">
            <h2>API-key profiles</h2>
            <p>Keys are write-only. Saving the first alias selects it for this provider.</p>
            <p :if={@keys_note} role="alert">{@keys_note}</p>
            <form
              :if={@keys != []}
              id="save-api-key"
              action={~p"/settings/accounts/keys"}
              method="post"
              autocomplete="off"
            >
              <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
              <label class="field-group">
                <span class="field-label">Provider</span>
                <select class="input" name="provider" required>
                  <option
                    :for={profile <- @keys}
                    value={profile.provider}
                    selected={profile.provider == @selected_key_provider}
                  >
                    {profile.provider}
                  </option>
                </select>
              </label>
              <label class="field-group"><span class="field-label">Alias</span>
              <input
                class="input"
                name="source"
                value="default"
                required
                maxlength="32"
                pattern="[a-z][a-z0-9_-]{0,31}"
              /></label>
              <label class="field-group"><span class="field-label">API key</span>
              <input
                class="input"
                type="password"
                name="api_key"
                required
                maxlength="2048"
                autocomplete="new-password"
              /></label>
              <button class="btn btn-primary" type="submit">Save key</button>
            </form>
            <ul>
              <li :for={profile <- @keys}>
                <span>{profile.provider}</span>
                <span :if={profile.sources == []}> · no stored key</span>
                <div :for={source <- profile.sources} id={"key-#{profile.provider}-#{source}"}>
                  <form action={~p"/settings/accounts/keys/use"} method="post">
                    <input
                      type="hidden"
                      name="_csrf_token"
                      value={Plug.CSRFProtection.get_csrf_token()}
                    />
                    <input type="hidden" name="provider" value={profile.provider} />
                    <input type="hidden" name="source" value={source} />
                    <span>{source}</span>
                    <span :if={source == profile.active}> · active</span>
                    <button :if={source != profile.active} type="submit" class="btn btn-sm">Use alias</button>
                  </form>
                  <form action={~p"/settings/accounts/keys/remove"} method="post">
                    <input
                      type="hidden"
                      name="_csrf_token"
                      value={Plug.CSRFProtection.get_csrf_token()}
                    />
                    <input type="hidden" name="provider" value={profile.provider} />
                    <input type="hidden" name="source" value={source} />
                    <button type="submit" class="btn btn-sm">Remove</button>
                  </form>
                </div>
              </li>
            </ul>
          </section>
          <section class="settings-card" id="codex-accounts">
            <h2>Codex device accounts</h2>
            <p>These settings are shared by this daemon's terminal and web clients.</p>
            <p :if={@provider_status_note} id="provider-status-note" class="muted">
              {@provider_status_note}
            </p>
            <p :if={@login_note} role="alert">{@login_note}</p>
            <form :if={!@login_note} id="add-account" phx-submit="add">
              <label class="field-label" for="account-alias">Account alias</label>
              <input
                id="account-alias"
                class="input"
                name="source"
                type="text"
                value="default"
                maxlength="32"
                pattern="[a-z][a-z0-9_-]{0,31}"
                required
              />
              <button class="btn" type="submit">Add alias</button>
            </form>
            <ul>
              <li :for={source <- @sources} id={"account-#{source.id}"}>
                {source.id} · {String.replace(source.state, "_", " ")}
                <span :if={source[:status_note]} class="badge mono">
                  {source.status_note}
                </span>
                <span :if={source.active}> · stock active</span>
                <button class="btn btn-sm" phx-click="login" phx-value-source={source.id}>Sign in</button>
                <button
                  :if={!source.active}
                  class="btn btn-sm"
                  phx-click="activate"
                  phx-value-source={source.id}
                >Use in stock mode</button>
                <button
                  class="btn btn-sm"
                  phx-click="remove"
                  phx-value-source={source.id}
                >Remove</button>
              </li>
            </ul>
            <button
              :if={@sources == [] && !@login_note}
              class="btn"
              phx-click="login"
              phx-value-source="default"
            >Set up device login</button>
            <section :if={@flow} id="device-flow">
              <p>Login for {@flow.source}: {@flow.state}</p>
              <p :if={Map.has_key?(@flow, :user_code)}>
                Open
                <a
                  href="https://auth.openai.com/codex/device"
                  target="_blank"
                  rel="noopener noreferrer"
                >OpenAI device verification</a>
                and enter <code>{Map.get(@flow, :user_code)}</code>. Approve only the login you initiated.
              </p>
              <button
                :if={@flow.state in ["starting", "pending"]}
                class="btn btn-sm"
                phx-click="cancel"
              >Cancel login</button>
            </section>
          </section>
        </div>
      </main>
    </div>
    """
  end
end
