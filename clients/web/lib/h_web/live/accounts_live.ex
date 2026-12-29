defmodule HWeb.AccountsLive do
  @moduledoc """
  Unified Settings LiveView for browsing the provider/model catalogue, managing
  API-key aliases, and running Codex device-account login flows.
  """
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

    {stock_models, catalogue_note} =
      case Backend.list_all_stock_models() do
        {:ok, []} ->
          {[], "The daemon returned no stock models. Showing the current model list instead."}

        {:ok, models} when is_list(models) ->
          {models, nil}

        _ ->
          {[], "The full stock catalogue is unavailable. Showing the current model list instead."}
      end

    {provider_catalog, provider_running} =
      case safe_provider_catalog() do
        {:ok, catalog} -> {catalog, Map.get(catalog, :running, [])}
        {:error, _} -> {nil, []}
      end

    providers =
      ModelCatalog.merge_providers(
        current_models: current_models,
        stock_models: stock_models,
        provider_catalog: provider_catalog,
        provider_running: provider_running,
        keys: keys,
        codex_available?: is_nil(login_note)
      )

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

  defp safe_provider_catalog do
    impl = Backend.impl()

    if function_exported?(impl, :provider_catalog, 1) do
      Backend.provider_catalog()
    else
      {:error, :unavailable}
    end
  end

  attr :profile, :map, required: true
  attr :meta, :map, required: true

  defp key_provider_header(assigns) do
    ~H"""
    <header class="api-key-provider-header">
      <div class="api-key-provider-ident">
        <span class="provider-mark provider-mark-sm" aria-hidden="true">
          <img :if={@meta.icon} src={@meta.icon} alt="" />
          <span :if={!@meta.icon}>{@meta.mark}</span>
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

  defp configured_key_count(keys), do: Enum.count(keys, &(&1.sources != []))
  defp signed_in_codex_count(sources), do: Enum.count(sources, &(&1.state == "available"))

  defp error(:credential_unavailable), do: "Sign into that alias before selecting it."
  defp error(:login_busy), do: "A login or credential refresh is already running."
  defp error(:too_many_account_sources), do: "At most eight aliases can be configured."
  defp error(:invalid_login_request), do: "Enter a valid account alias."
  defp error(:unknown_account_source), do: "Account alias not found."
  defp error(_), do: "The daemon could not complete the account operation."
end
