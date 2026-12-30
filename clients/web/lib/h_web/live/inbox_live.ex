defmodule HWeb.InboxLive do
  @moduledoc """
  Dedicated multi-session inbox LiveView (`/inbox`), grouped by working directory
  root and backed by live `H.Catalog` PubSub frames without waking unloaded
  sessions.
  """
  use HWeb, :live_view

  alias HWeb.{
    AgentSettings,
    AgentSettingsComponents,
    Backend,
    CatalogActions,
    CatalogState,
    InboxComponents,
    InboxFilter,
    Layouts
  }

  alias HWeb.AgentSettings.SessionDraft

  @empty_catalog_message "No sessions yet. Open Workspaces to start one in any folder."
  @empty_filter_message "No sessions match the current filter."

  @impl true
  def mount(_params, _session, socket) do
    default_filter = %InboxFilter{}

    socket =
      socket
      |> assign(
        page_title: "Inbox",
        catalog: CatalogState.new(),
        catalog_subscribed?: false,
        harnesses: Backend.list_harnesses(),
        models: Backend.list_models(),
        inbox_filter: default_filter,
        filter_workspace_exists?: false,
        scope_filtered?: false,
        show_subsessions?: false,
        counts: CatalogState.counts([]),
        groups: [],
        filter_options: InboxFilter.options(default_filter, []),
        catalog_empty?: true,
        empty_message: @empty_catalog_message,
        next_attention_path: nil,
        new_session: nil,
        error_banner: nil
      )
      |> load_catalog()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filter = InboxFilter.from_params(params)

    workspace_exists? =
      if filter.workspace == socket.assigns.inbox_filter.workspace do
        socket.assigns.filter_workspace_exists?
      else
        resolve_workspace_exists?(filter.workspace, socket.assigns.catalog.sessions)
      end

    {:noreply,
     socket
     |> assign(
       inbox_filter: filter,
       filter_workspace_exists?: workspace_exists?,
       scope_filtered?: InboxFilter.scoped?(filter)
     )
     |> recompute_view()}
  end

  @impl true
  def terminate(_reason, socket) do
    if socket.assigns[:catalog_subscribed?] == true do
      Backend.unsubscribe_sessions()
    end

    :ok
  end

  @impl true
  def handle_info({:catalog_frame, seq, json_bin}, socket) do
    case CatalogState.apply_frame(socket.assigns.catalog, seq, json_bin) do
      {:ok, next_catalog} ->
        {:noreply,
         socket
         |> assign(:catalog, next_catalog)
         |> recompute_view()}

      :stale ->
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply,
         socket
         |> load_catalog()
         |> recompute_view()}
    end
  end

  @impl true
  def handle_event("set_filter", %{"mode" => mode}, socket) do
    %InboxFilter{} = current = socket.assigns.inbox_filter
    filter = %InboxFilter{current | mode: mode}
    {:noreply, push_patch(socket, to: InboxFilter.inbox_path(filter), replace: true)}
  end

  @impl true
  def handle_event("toggle_subsessions", _params, socket) do
    %InboxFilter{} = current = socket.assigns.inbox_filter
    filter = %InboxFilter{current | subsessions: not current.subsessions}
    {:noreply, push_patch(socket, to: InboxFilter.inbox_path(filter), replace: true)}
  end

  @impl true
  def handle_event("filter_inbox", params, socket) do
    filter = InboxFilter.from_form(socket.assigns.inbox_filter, params)
    {:noreply, push_patch(socket, to: InboxFilter.inbox_path(filter), replace: true)}
  end

  @impl true
  def handle_event("dismiss_error", _params, socket) do
    {:noreply, assign(socket, :error_banner, nil)}
  end

  @impl true
  def handle_event("toggle_attention", params, socket) do
    {:noreply, run_catalog_action(socket, &CatalogActions.toggle_attention(&1, params))}
  end

  @impl true
  def handle_event("rename_session", params, socket) do
    {:noreply, run_catalog_action(socket, &CatalogActions.rename_session(&1, params))}
  end

  @impl true
  def handle_event("triage_branch", params, socket) do
    {:noreply, run_catalog_action(socket, &CatalogActions.triage_branch(&1, params))}
  end

  @impl true
  def handle_event("stop_session", params, socket) do
    {:noreply, run_catalog_action(socket, &CatalogActions.stop_session(&1, params))}
  end

  @impl true
  def handle_event("archive_session", params, socket) do
    {:noreply, run_catalog_action(socket, &CatalogActions.archive_session(&1, params))}
  end

  @impl true
  def handle_event("unarchive_session", params, socket) do
    {:noreply, run_catalog_action(socket, &CatalogActions.unarchive_session(&1, params))}
  end

  @impl true
  def handle_event("new_session", %{"cwd" => cwd} = params, socket)
      when is_binary(cwd) and cwd != "" do
    env_id =
      if is_binary(params["env_id"]) and params["env_id"] != "" do
        params["env_id"]
      else
        "host"
      end

    models = Backend.list_models()

    draft =
      AgentSettings.new_session_draft(
        env_id,
        cwd,
        socket.assigns.harnesses,
        models,
        load_io?: true
      )

    {:noreply,
     socket
     |> assign(new_session: draft, models: models)
     |> push_event("open_panel", %{id: "inbox-new-session"})}
  end

  @impl true
  def handle_event("new_session", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event(
        "edit_session_draft",
        params,
        %{assigns: %{new_session: %SessionDraft{} = draft}} = socket
      ) do
    {:noreply,
     assign(
       socket,
       :new_session,
       AgentSettings.update_draft(draft, params, socket.assigns.models)
     )}
  end

  @impl true
  def handle_event(
        "select_session_settings_tab",
        %{"tab" => tab},
        %{assigns: %{new_session: %SessionDraft{} = draft}} = socket
      )
      when tab in ["agent", "agents"] do
    if tab == "agent" or not is_nil(draft.agents) do
      {:noreply, assign(socket, :new_session, AgentSettings.select_draft_tab(draft, tab))}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event(
        "edit_session_agents",
        %{"text" => text},
        %{assigns: %{new_session: %SessionDraft{} = draft}} = socket
      )
      when is_binary(text) do
    {:noreply, assign(socket, :new_session, AgentSettings.edit_draft_agents(draft, text))}
  end

  @impl true
  def handle_event(
        "toggle_session_codex_credits",
        %{"allow_credits" => raw},
        %{assigns: %{new_session: %SessionDraft{} = draft}} = socket
      )
      when raw in ["true", "false"] do
    {next_draft, refreshed_models} =
      AgentSettings.toggle_draft_codex_credits(draft, raw == "true")

    models = refreshed_models || socket.assigns.models
    {:noreply, assign(socket, new_session: next_draft, models: models)}
  end

  @impl true
  def handle_event(
        "save_session_agents",
        %{"text" => text},
        %{assigns: %{new_session: %SessionDraft{} = draft}} = socket
      )
      when is_binary(text) do
    {:noreply, assign(socket, :new_session, AgentSettings.save_draft_agents(draft, text))}
  end

  @impl true
  def handle_event(
        "start_session",
        params,
        %{assigns: %{new_session: %SessionDraft{} = draft}} = socket
      ) do
    draft = AgentSettings.update_draft(draft, params, socket.assigns.models)
    filter = socket.assigns.inbox_filter

    case Backend.create_session(AgentSettings.create_params(draft)) do
      {:ok, %{session: session}} ->
        {:noreply,
         push_navigate(socket, to: InboxFilter.session_path(session.session_id, filter))}

      {:error, reason} ->
        {:noreply,
         assign(
           socket,
           :new_session,
           AgentSettings.put_draft_error(draft, format_error(reason))
         )}
    end
  end

  @impl true
  def handle_event(event, _params, socket)
      when event in [
             "edit_session_draft",
             "select_session_settings_tab",
             "edit_session_agents",
             "toggle_session_codex_credits",
             "save_session_agents",
             "start_session"
           ],
      do: {:noreply, socket}

  defp run_catalog_action(socket, action) do
    case action.(socket.assigns.catalog) do
      {:ok, next_catalog} ->
        socket
        |> assign(catalog: next_catalog, error_banner: nil)
        |> recompute_view()

      {:error, reason} ->
        assign(socket, :error_banner, format_error(reason))

      :noop ->
        socket
    end
  end

  defp load_catalog(socket) do
    if connected?(socket) do
      case Backend.subscribe_sessions(self()) do
        {:ok, {:snapshot, seq, json_bin}} ->
          case CatalogState.apply_snapshot(CatalogState.new(), seq, json_bin) do
            {:ok, catalog} ->
              assign(socket, catalog: catalog, catalog_subscribed?: true, error_banner: nil)

            {:error, reason} ->
              assign(socket,
                catalog_subscribed?: true,
                error_banner: format_error(reason)
              )
          end

        {:error, reason} ->
          assign(socket, :error_banner, format_error(reason))
      end
    else
      case Backend.list_sessions(%{}) do
        {:ok, sessions} ->
          assign(socket, catalog: CatalogState.from_list(sessions), error_banner: nil)

        {:error, reason} ->
          assign(socket, :error_banner, format_error(reason))
      end
    end
  end

  defp recompute_view(socket) do
    all_sessions = socket.assigns.catalog.sessions
    filter = socket.assigns.inbox_filter
    show_subsessions? = filter.subsessions == true
    scoped = InboxFilter.scope(filter, all_sessions)

    filtered =
      CatalogState.filter_sessions(scoped, filter.mode, "",
        include_subsessions: show_subsessions?
      )

    groups = CatalogState.group_by_workspace(filtered, include_subsessions: show_subsessions?)

    groups =
      case {groups, filter.workspace} do
        {[], {env_id, cwd}} ->
          if session_has_existing_cwd?(all_sessions, env_id, cwd) or
               socket.assigns.filter_workspace_exists? do
            [empty_workspace_group(env_id, cwd)]
          else
            []
          end

        _ ->
          groups
      end

    next_attention_path =
      case CatalogState.next_attention_session(filtered) do
        nil ->
          nil

        session ->
          branch_id =
            case CatalogState.attention_branch(session) do
              %{id: id} -> id
              nil -> nil
            end

          InboxFilter.session_path(session.session_id, filter, true, branch_id)
      end

    catalog_empty? = all_sessions == []

    assign(socket,
      show_subsessions?: show_subsessions?,
      counts: CatalogState.counts(scoped),
      groups: groups,
      filter_options: InboxFilter.options(filter, all_sessions),
      catalog_empty?: catalog_empty?,
      empty_message: if(catalog_empty?, do: @empty_catalog_message, else: @empty_filter_message),
      next_attention_path: next_attention_path
    )
  end

  defp empty_workspace_group(env_id, cwd) do
    %{
      key: "#{env_id}:#{cwd}",
      env_id: env_id,
      cwd: cwd,
      label: CatalogState.format_workspace_label(env_id, cwd, System.user_home()),
      sessions: [],
      counts: CatalogState.counts([]),
      top_rank: 99,
      latest_updated: 0
    }
  end

  defp resolve_workspace_exists?(nil, _sessions), do: false

  defp resolve_workspace_exists?({env_id, cwd}, sessions) do
    session_has_existing_cwd?(sessions, env_id, cwd) or
      match?({:ok, _}, Backend.browse_workspace(%{"env_id" => env_id, "path" => cwd}))
  end

  defp session_has_existing_cwd?(sessions, env_id, cwd) do
    Enum.any?(sessions, fn s ->
      s.env_id == env_id and s.cwd == cwd and Map.get(s, :cwd_exists, true)
    end)
  end

  defp format_error({:bad_request, msg}), do: msg
  defp format_error({:conflict, msg}), do: msg
  defp format_error(:not_found), do: "Session not found."
  defp format_error(:catalog_unavailable), do: "Session catalog is unavailable."
  defp format_error(:workspace_unavailable), do: "Workspace environment is unavailable."
  defp format_error(other), do: inspect(other)
end
