defmodule HWeb.AccountsLive do
  @moduledoc """
  Unified Settings LiveView for browsing the provider/model catalogue, managing
  API-key aliases, and running Codex device-account login flows.
  """
  use HWeb, :live_view

  alias HWeb.AccountsLive.Components
  alias HWeb.{Backend, Layouts, ModelCatalog}

  @tabs ~w(catalogue keys codex)
  @in_progress_login_states ~w(starting pending)

  @doc "Initializes Accounts/Settings assigns on `socket` and loads backend state."
  @spec init_socket(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def init_socket(socket, params \\ %{}) when is_map(params) do
    socket
    |> assign(
      page_title: "Settings",
      active_tab: normalize_tab(params),
      flow: nil,
      poll_timer_ref: nil,
      selected_key_provider: params["provider"],
      add_account_form: to_form(%{"source" => "default"}),
      sources: [],
      source_count: 0,
      signed_in_codex_count: 0,
      allow_credits: false,
      codex_credits_error: nil,
      provider_status_note: nil,
      login_note: nil,
      keys: [],
      key_rows: [],
      key_count: 0,
      configured_key_count: 0,
      providers: [],
      provider_count: 0,
      catalogue_note: nil,
      keys_note: nil,
      provider_catalog: nil,
      provider_running: []
    )
    |> refresh()
  end

  @doc "Refreshes provider catalogue, API-key profiles, and Codex device accounts."
  @spec refresh(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh(socket) do
    {sources, allow_credits, provider_status_note, login_note} = load_codex_discovery()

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
      case Backend.provider_catalog() do
        {:ok, catalog} -> {catalog, Map.get(catalog, :running, [])}
        {:error, _} -> {nil, []}
      end

    merged_providers =
      ModelCatalog.merge_providers(
        current_models: current_models,
        stock_models: stock_models,
        provider_catalog: provider_catalog,
        provider_running: provider_running,
        keys: keys,
        codex_available?: is_nil(login_note)
      )

    providers = Enum.map(merged_providers, &enrich_provider/1)
    key_rows = Enum.map(keys, &enrich_key_profile(&1, providers))

    assign(socket,
      sources: sources,
      source_count: length(sources),
      signed_in_codex_count: Enum.count(sources, &(&1.state == "available")),
      allow_credits: allow_credits,
      provider_status_note: provider_status_note,
      login_note: login_note,
      keys: keys,
      key_rows: key_rows,
      key_count: length(keys),
      configured_key_count: Enum.count(keys, &(&1.sources != [])),
      providers: providers,
      provider_count: length(providers),
      catalogue_note: catalogue_note,
      keys_note: keys_note,
      provider_catalog: provider_catalog,
      provider_running: provider_running
    )
  end

  @doc "Cancels any active device-login poll timer stored on `socket`."
  @spec cancel_poll_timer(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def cancel_poll_timer(socket) do
    if timer = socket.assigns[:poll_timer_ref] do
      Process.cancel_timer(timer)
      assign(socket, :poll_timer_ref, nil)
    else
      socket
    end
  end

  @impl true
  def mount(params, _session, socket) do
    {:ok, init_socket(socket, params)}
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
      if tab == "keys" do
        params["provider"] || socket.assigns.selected_key_provider
      else
        socket.assigns.selected_key_provider
      end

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
      when state in @in_progress_login_states do
    socket = assign(socket, :poll_timer_ref, nil)
    handle_login_operation(socket, Backend.login_operation(:status, %{"operation" => ref}), :poll)
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("select_tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply, assign(socket, active_tab: tab, codex_credits_error: nil)}
  end

  @impl true
  def handle_event("select_key_provider", %{"provider" => provider}, socket)
      when is_binary(provider) do
    {:noreply, assign(socket, active_tab: "keys", selected_key_provider: provider)}
  end

  @impl true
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

  @impl true
  def handle_event("add", %{"source" => source}, socket) do
    case Backend.add_account(%{"source" => source}) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:add_account_form, to_form(%{"source" => "default"}))
         |> refresh()}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:add_account_form, to_form(%{"source" => source}))
         |> put_flash(:error, error(reason))}
    end
  end

  @impl true
  def handle_event("activate", %{"source" => source}, socket) do
    result(socket, Backend.activate_account(%{"source" => source}))
  end

  @impl true
  def handle_event("remove", %{"source" => source}, socket) do
    result(socket, Backend.remove_account(%{"source" => source}))
  end

  @impl true
  def handle_event("login", %{"source" => source}, socket) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    params = %{"provider" => "openai_codex", "request_id" => id, "source" => source}
    handle_login_operation(socket, Backend.start_login(params), {:start, source})
  end

  @impl true
  def handle_event("cancel", _params, %{assigns: %{flow: %{operation: ref}}} = socket) do
    handle_login_operation(
      socket,
      Backend.login_operation(:cancel, %{"operation" => ref}),
      :cancel
    )
  end

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp normalize_tab(%{"tab" => tab}) when tab in @tabs, do: tab

  defp normalize_tab(%{"provider" => provider})
       when is_binary(provider) and provider != "",
       do: "keys"

  defp normalize_tab(_), do: "catalogue"

  defp result(socket, {:ok, _}), do: {:noreply, refresh(socket)}
  defp result(socket, {:error, reason}), do: {:noreply, put_flash(socket, :error, error(reason))}

  defp handle_login_operation(socket, {:ok, %{operation: ref, state: state} = flow}, trigger) do
    socket =
      socket
      |> cancel_poll_timer()
      |> assign(:flow, flow)

    if state in @in_progress_login_states do
      delay =
        case Map.get(flow, :poll_after_ms) do
          ms when is_integer(ms) and ms > 0 -> ms
          _ -> 1_000
        end

      socket =
        socket
        |> assign(:poll_timer_ref, Process.send_after(self(), {:poll, ref}, delay))
        |> maybe_refresh_started_source(trigger)

      {:noreply, socket}
    else
      {:noreply, refresh(socket)}
    end
  end

  defp handle_login_operation(socket, {:error, reason}, _trigger)
       when reason in [:login_not_found, :accounts_unavailable] do
    result(socket |> cancel_poll_timer() |> assign(:flow, nil), {:error, reason})
  end

  defp handle_login_operation(socket, {:error, reason}, _trigger) do
    result(socket, {:error, reason})
  end

  defp maybe_refresh_started_source(socket, {:start, source}) when is_binary(source) do
    if Enum.any?(socket.assigns.sources, &(&1.id == source)) do
      socket
    else
      refresh_codex_sources(socket)
    end
  end

  defp maybe_refresh_started_source(socket, _trigger), do: socket

  defp refresh_codex_sources(socket) do
    {sources, allow_credits, provider_status_note, login_note} = load_codex_discovery()

    assign(socket,
      sources: sources,
      source_count: length(sources),
      signed_in_codex_count: Enum.count(sources, &(&1.state == "available")),
      allow_credits: allow_credits,
      provider_status_note: provider_status_note,
      login_note: login_note
    )
  end

  defp load_codex_discovery do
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
  end

  defp enrich_provider(provider) do
    enriched_models = Enum.map(provider.models, &enrich_model(&1, provider.current_ids))

    Map.merge(provider, %{
      models: enriched_models,
      model_count: length(enriched_models)
    })
  end

  defp enrich_model(model, current_ids) do
    Map.merge(model, %{
      display_icon: ModelCatalog.model_icon(model),
      display_mark: ModelCatalog.model_mark(model),
      in_picker?: MapSet.member?(current_ids, model.id),
      display_description: ModelCatalog.description(model),
      auto?: ModelCatalog.auto?(model),
      display_price: ModelCatalog.price(model)
    })
  end

  defp enrich_key_profile(profile, providers) do
    Map.put(profile, :meta, ModelCatalog.provider_meta(providers, profile.provider))
  end

  defp error(:credential_unavailable), do: "Sign into that alias before selecting it."
  defp error(:login_busy), do: "A login or credential refresh is already running."
  defp error(:too_many_account_sources), do: "At most eight aliases can be configured."
  defp error(:invalid_login_request), do: "Enter a valid account alias."
  defp error(:unknown_account_source), do: "Account alias not found."
  defp error(_), do: "The daemon could not complete the account operation."
end
