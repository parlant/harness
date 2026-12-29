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
    CatalogState,
    InboxComponents,
    InboxFilter,
    Layouts
  }

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(
        page_title: "Inbox",
        catalog: CatalogState.new(),
        catalog_subscribed?: false,
        harnesses: Backend.list_harnesses(),
        models: Backend.list_models(),
        new_session: nil,
        error_banner: nil
      )
      |> load_catalog()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket |> assign(:inbox_filter, InboxFilter.from_params(params)) |> recompute_view()}
  end

  @impl true
  def terminate(_reason, socket) do
    if socket.assigns[:catalog_subscribed?] do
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
    filter = %{socket.assigns.inbox_filter | mode: mode}
    {:noreply, push_patch(socket, to: InboxFilter.inbox_path(filter), replace: true)}
  end

  def handle_event("toggle_subsessions", _params, socket) do
    filter = %{
      socket.assigns.inbox_filter
      | subsessions: not socket.assigns.inbox_filter.subsessions
    }

    {:noreply, push_patch(socket, to: InboxFilter.inbox_path(filter), replace: true)}
  end

  def handle_event("filter_inbox", params, socket) do
    filter = InboxFilter.from_form(socket.assigns.inbox_filter, params)
    {:noreply, push_patch(socket, to: InboxFilter.inbox_path(filter), replace: true)}
  end

  def handle_event("dismiss_error", _params, socket) do
    {:noreply, assign(socket, :error_banner, nil)}
  end

  def handle_event(
        "toggle_attention",
        %{"sid" => sid, "needs-attention" => raw_val},
        socket
      )
      when is_binary(sid) do
    needs_attention = raw_val == "true"

    case Backend.triage_session(sid, %{"needs_attention" => needs_attention}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, format_error(reason))}
    end
  end

  def handle_event("rename_session", %{"sid" => sid, "title" => title}, socket) do
    case socket.assigns.catalog.by_id[sid] do
      %{status: "ok", archived: false, root_conversation_id: cid} ->
        case HWeb.SessionRename.rename(sid, cid, title) do
          {:ok, %{session: session}} ->
            {:noreply, apply_session_upsert(socket, session)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, format_error(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("rename_session", _params, socket), do: {:noreply, socket}

  def handle_event("triage_branch", %{"sid" => sid, "cid" => cid} = params, socket) do
    attrs = HWeb.BranchTriage.params(params)

    case Backend.triage_branch(sid, cid, attrs) do
      {:ok, %{session: session}} -> {:noreply, apply_session_upsert(socket, session)}
      {:error, reason} -> {:noreply, assign(socket, :error_banner, format_error(reason))}
    end
  end

  def handle_event("toggle_attention", _params, socket), do: {:noreply, socket}

  def handle_event("stop_session", %{"sid" => sid}, socket) when is_binary(sid) do
    case Backend.stop_session(sid, %{}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, format_error(reason))}
    end
  end

  def handle_event("stop_session", _params, socket), do: {:noreply, socket}

  def handle_event("archive_session", %{"sid" => sid} = params, socket) when is_binary(sid) do
    stop? = params["stop"] == "true"

    case Backend.archive_session(sid, %{"archived" => true, "stop" => stop?}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, format_error(reason))}
    end
  end

  def handle_event("archive_session", _params, socket), do: {:noreply, socket}

  def handle_event("unarchive_session", %{"sid" => sid}, socket) when is_binary(sid) do
    case Backend.archive_session(sid, %{"archived" => false}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, format_error(reason))}
    end
  end

  def handle_event("unarchive_session", _params, socket), do: {:noreply, socket}

  def handle_event("new_session", %{"cwd" => cwd} = params, socket)
      when is_binary(cwd) and cwd != "" do
    env_id =
      if(is_binary(params["env_id"]) and params["env_id"] != "",
        do: params["env_id"],
        else: "host"
      )

    models = Backend.list_models()

    draft =
      env_id
      |> AgentSettings.new_session_draft(cwd, socket.assigns.harnesses, models)
      |> Map.put(:agents, AgentSettings.load_agents(env_id, cwd))
      |> Map.put(:codex_credits, AgentSettings.load_codex_credits())

    {:noreply,
     socket
     |> assign(new_session: draft, models: models)
     |> push_event("open_panel", %{id: "inbox-new-session"})}
  end

  def handle_event("new_session", _params, socket), do: {:noreply, socket}

  def handle_event("edit_session_draft", params, %{assigns: %{new_session: draft}} = socket)
      when not is_nil(draft) do
    {:noreply,
     assign(
       socket,
       :new_session,
       AgentSettings.update_draft(draft, params, socket.assigns.models)
     )}
  end

  def handle_event("select_session_settings_tab", %{"tab" => tab}, socket)
      when tab in ["agent", "agents"] do
    draft = socket.assigns.new_session

    if draft && (tab == "agent" || draft.agents) do
      {:noreply, assign(socket, :new_session, %{draft | tab: tab})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_session_agents", %{"text" => text}, socket) when is_binary(text) do
    draft = socket.assigns.new_session

    if draft && draft.agents do
      {:noreply, assign(socket, :new_session, %{draft | agents: %{draft.agents | text: text}})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_session_codex_credits", %{"allow_credits" => raw}, socket)
      when raw in ["true", "false"] do
    case socket.assigns.new_session do
      nil ->
        {:noreply, socket}

      draft ->
        case AgentSettings.toggle_codex_credits(draft[:codex_credits], raw == "true") do
          {:ok, next} ->
            {:noreply,
             assign(socket,
               new_session: Map.put(draft, :codex_credits, next),
               models: Backend.list_models()
             )}

          {:error, next} ->
            {:noreply, assign(socket, :new_session, Map.put(draft, :codex_credits, next))}
        end
    end
  end

  def handle_event("save_session_agents", %{"text" => text}, socket) when is_binary(text) do
    case socket.assigns.new_session do
      %{agents: agents} = draft when not is_nil(agents) ->
        {_, updated_agents} =
          AgentSettings.save_agents(agents, draft.env_id, draft.cwd, text)

        {:noreply, assign(socket, :new_session, %{draft | agents: updated_agents})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("start_session", params, %{assigns: %{new_session: draft}} = socket)
      when not is_nil(draft) do
    draft = AgentSettings.update_draft(draft, params, socket.assigns.models)
    filter = socket.assigns.inbox_filter

    case Backend.create_session(AgentSettings.create_params(draft)) do
      {:ok, %{session: session}} ->
        {:noreply,
         push_navigate(socket, to: InboxFilter.session_path(session.session_id, filter))}

      {:error, reason} ->
        {:noreply, assign(socket, :new_session, %{draft | error: format_error(reason)})}
    end
  end

  def handle_event(event, _params, socket)
      when event in [
             "edit_session_draft",
             "edit_session_agents",
             "save_session_agents",
             "start_session"
           ],
      do: {:noreply, socket}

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
          if existing_workspace_cwd?(all_sessions, env_id, cwd) do
            [empty_workspace_group(env_id, cwd)]
          else
            []
          end

        _ ->
          groups
      end

    next_attention_path =
      if session = CatalogState.next_attention_session(filtered) do
        branch = CatalogState.attention_branch(session)
        InboxFilter.session_path(session.session_id, filter, true, branch && branch.id)
      end

    assign(socket,
      show_subsessions?: show_subsessions?,
      counts: CatalogState.counts(scoped),
      groups: groups,
      filter_options: InboxFilter.options(filter, all_sessions),
      catalog_empty?: all_sessions == [],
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

  defp existing_workspace_cwd?(all_sessions, env_id, cwd) do
    Enum.any?(all_sessions, fn s ->
      s.env_id == env_id and s.cwd == cwd and Map.get(s, :cwd_exists, true)
    end) or workspace_dir_exists?(env_id, cwd)
  end

  defp workspace_dir_exists?(env_id, cwd) do
    match?({:ok, _}, Backend.browse_workspace(%{"env_id" => env_id, "path" => cwd}))
  end

  defp apply_session_upsert(socket, raw_session) do
    session = CatalogState.normalize_session(raw_session)
    catalog = socket.assigns.catalog
    by_id = Map.put(catalog.by_id, session.session_id, session)

    next_catalog = %{
      catalog
      | by_id: by_id,
        sessions: Enum.sort_by(Map.values(by_id), &{&1.updated_at || 0, &1.session_id}, :desc)
    }

    socket
    |> assign(catalog: next_catalog, error_banner: nil)
    |> recompute_view()
  end

  defp format_error({:bad_request, msg}), do: msg
  defp format_error({:conflict, msg}), do: msg
  defp format_error(:not_found), do: "Session not found."
  defp format_error(:catalog_unavailable), do: "Session catalog is unavailable."
  defp format_error(:workspace_unavailable), do: "Workspace environment is unavailable."
  defp format_error(other), do: inspect(other)
end
