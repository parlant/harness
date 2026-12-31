defmodule HWeb.WorkspaceLive do
  @moduledoc """
  Workspace, environment, and session browser LiveView.
  """
  use HWeb, :live_view

  alias HWeb.{
    AgentSettings,
    AgentSettingsComponents,
    Backend,
    CatalogActions,
    CatalogState,
    InboxComponents,
    Layouts,
    PathCompletion
  }

  alias HWeb.AgentSettings.SessionDraft
  alias HWeb.WorkspaceLive.{Browser, Components, Scanner}

  @impl true
  def mount(params, session, socket) do
    raw_params = if is_map(params), do: params, else: %{}
    embedded_pane? = is_map(session) and session["embedded_pane"] == true
    pane_id = if is_map(session), do: non_empty(session["pane_id"]), else: nil
    id_prefix = if embedded_pane?, do: "wb-ws-#{dom_safe_id(pane_id || "workspaces")}-", else: ""

    environments = Backend.list_environments()
    harnesses = Backend.list_harnesses()
    models = Backend.list_models()

    initial_env =
      non_empty(raw_params["env_id"]) ||
        non_empty(if(is_map(session), do: session["env_id"])) ||
        first_env_id(environments)

    initial_path =
      raw_params["path"] || if(is_map(session), do: session["path"]) || ""

    socket =
      socket
      |> assign(
        embedded_pane?: embedded_pane?,
        pane_id: pane_id,
        id_prefix: id_prefix,
        page_title: "Workspaces",
        environments: environments,
        harnesses: harnesses,
        models: models,
        catalog: CatalogState.new(),
        catalog_subscribed?: false,
        sessions_by_dir: %{},
        session_groups: [],
        session_counts: CatalogState.counts([]),
        new_session: nil
      )
      |> assign_browser(Browser.new(initial_env))
      |> load_sessions()
      |> initial_browse(initial_env, initial_path)

    {:ok, socket}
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
        {:noreply, apply_catalog_assigns(socket, next_catalog)}

      :stale ->
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, load_sessions(socket)}
    end
  end

  @impl true
  def handle_info({:workspace_frames, ref, task, frames}, socket) do
    send(task, {ref, :received})

    if socket.assigns.browser.browse_ref == ref do
      {:noreply, assign_browser(socket, Browser.apply_frames(socket.assigns.browser, frames))}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:workspace, ref}, result, socket) do
    if socket.assigns.browser.browse_ref == ref do
      cleared = Browser.clear_browse_ref(socket.assigns.browser)

      next_browser =
        case result do
          {:ok, :ok} -> cleared
          {:ok, {:error, reason}} -> Browser.fail_browse(cleared, reason)
          _ -> Browser.fail_browse(cleared, :workspace_unavailable)
        end

      {:noreply, assign_browser(socket, next_browser)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("select_env", %{"env_id" => env_id}, socket) do
    {:noreply, browse(socket, env_id, "")}
  end

  @impl true
  def handle_event("browse_dir", %{"path" => path}, socket) do
    {:noreply, browse(socket, socket.assigns.browser.env_id, path)}
  end

  @impl true
  def handle_event("browse_parent", _params, socket) do
    case socket.assigns.browser.parent_path do
      nil -> {:noreply, socket}
      parent -> {:noreply, browse(socket, socket.assigns.browser.env_id, parent)}
    end
  end

  @impl true
  def handle_event("browse_path", %{"path" => path}, socket) do
    {:noreply, browse(socket, socket.assigns.browser.env_id, String.trim(path))}
  end

  @impl true
  def handle_event("filter_dirs", %{"filter" => filter}, socket) when is_binary(filter) do
    {:noreply, assign_browser(socket, Browser.set_filter(socket.assigns.browser, filter))}
  end

  @impl true
  def handle_event("select_dir", %{"path" => path}, socket) when is_binary(path) do
    {:noreply, assign_browser(socket, Browser.toggle_selected_dir(socket.assigns.browser, path))}
  end

  @impl true
  def handle_event("clear_dir_selection", _params, socket) do
    {:noreply, assign_browser(socket, Browser.clear_selected_dir(socket.assigns.browser))}
  end

  @impl true
  def handle_event("show_pane", %{"pane" => pane}, socket) when pane in ["folders", "sessions"] do
    {:noreply, assign_browser(socket, Browser.set_pane(socket.assigns.browser, pane))}
  end

  @impl true
  def handle_event("complete_directory", params, socket) do
    lookup_id = params["lookup_id"]
    prefix = if is_binary(params["prefix"]), do: params["prefix"], else: ""
    target_id = params["target_id"] || socket.assigns.id_prefix <> "workspace-path-input"
    env_id = socket.assigns.browser.env_id || "host"
    current_path = socket.assigns.browser.path

    fallback_cwd =
      if is_binary(current_path) and String.starts_with?(current_path, "/"),
        do: current_path,
        else: "/"

    items =
      case PathCompletion.complete_directories(env_id, fallback_cwd, prefix) do
        {:ok, list} -> list
        _ -> []
      end

    {:noreply,
     push_event(socket, "completion_results", %{
       lookup_id: lookup_id,
       target_id: target_id,
       kind: "directory",
       prefix: prefix,
       items: items
     })}
  end

  @impl true
  def handle_event("prepare_session", %{"cwd" => cwd} = params, socket) do
    env_id = non_empty(params["env_id"]) || socket.assigns.browser.env_id

    if is_binary(cwd) and cwd != "" do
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
       |> push_event("open_panel", %{id: socket.assigns.id_prefix <> "workspace-new-session"})}
    else
      {:noreply, socket}
    end
  end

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

    case Backend.create_session(AgentSettings.create_params(draft)) do
      {:ok, %{session: session}} ->
        if socket.assigns.embedded_pane? and is_pid(socket.parent_pid) do
          send(
            socket.parent_pid,
            {:workbench_open_session_pane,
             %{
               session_id: session.session_id,
               conversation_id: "1",
               title: session.title,
               position: "tab"
             }}
          )

          {:noreply,
           socket
           |> assign(:new_session, nil)
           |> push_event("close_panel", %{id: socket.assigns.id_prefix <> "workspace-new-session"})}
        else
          {:noreply, push_navigate(socket, to: ~p"/sessions/#{session.session_id}")}
        end

      {:error, reason} ->
        {:noreply,
         assign(
           socket,
           :new_session,
           AgentSettings.put_draft_error(draft, Browser.format_error(reason))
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
  def handle_event("set_folder_session_filter", %{"mode" => mode}, socket)
      when mode in ["inbox", "running", "archived", "all"] do
    {:noreply,
     assign_browser(socket, Browser.set_folder_session_filter(socket.assigns.browser, mode))}
  end

  @impl true
  def handle_event("set_folder_session_filter", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("wb_open_session_pane", %{"session_id" => sid} = params, socket)
      when is_binary(sid) and sid != "" do
    if socket.assigns.embedded_pane? and is_pid(socket.parent_pid) do
      send(
        socket.parent_pid,
        {:workbench_open_session_pane,
         %{
           session_id: sid,
           conversation_id: non_empty(params["conversation_id"]) || "1",
           position: non_empty(params["position"]) || "tab"
         }}
      )
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("review_workspace", params, socket) do
    browser = socket.assigns.browser

    case Backend.open_workspace_review(%{
           "env_id" => non_empty(params["env_id"]) || browser.env_id,
           "cwd" => non_empty(params["cwd"]) || browser.path
         }) do
      {:ok, %{session: session}} ->
        {:noreply, push_navigate(socket, to: ~p"/sessions/#{session.session_id}/review")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Browser.format_error(reason))}
    end
  end

  defp run_catalog_action(socket, action) do
    case action.(socket.assigns.catalog) do
      {:ok, next_catalog} -> apply_catalog_assigns(socket, next_catalog)
      {:error, reason} -> put_flash(socket, :error, Browser.format_error(reason))
      :noop -> socket
    end
  end

  defp load_sessions(socket) do
    if connected?(socket) do
      case Backend.subscribe_sessions(self()) do
        {:ok, {:snapshot, seq, json_bin}} ->
          case CatalogState.apply_snapshot(CatalogState.new(), seq, json_bin) do
            {:ok, catalog} ->
              socket
              |> assign(:catalog_subscribed?, true)
              |> apply_catalog_assigns(catalog)

            {:error, _} ->
              assign(socket, :catalog_subscribed?, true)
          end

        _ ->
          load_sessions_disconnected(socket)
      end
    else
      load_sessions_disconnected(socket)
    end
  end

  defp load_sessions_disconnected(socket) do
    case Backend.list_sessions(%{}) do
      {:ok, sessions} ->
        apply_catalog_assigns(socket, CatalogState.from_list(sessions))

      _ ->
        apply_catalog_assigns(socket, CatalogState.new())
    end
  end

  defp apply_catalog_assigns(socket, catalog) do
    root_sessions = Enum.filter(catalog.sessions, &CatalogState.root_session?/1)

    socket
    |> assign(
      catalog: catalog,
      sessions_by_dir: Enum.group_by(root_sessions, &{&1.env_id, &1.cwd}),
      session_groups: CatalogState.group_by_workspace(catalog.sessions),
      session_counts: CatalogState.counts(catalog.sessions)
    )
    |> sync_folder_assigns()
  end

  defp assign_browser(socket, %Browser{} = browser) do
    socket
    |> assign(
      browser: browser,
      path_form: to_form(%{"path" => browser.path}),
      filter_form: to_form(%{"filter" => browser.filter}),
      filtered_directories: Browser.filter_directories(browser.directories, browser.filter)
    )
    |> sync_folder_assigns()
  end

  defp sync_folder_assigns(socket) do
    browser = socket.assigns.browser
    session_path = browser.selected_dir || browser.path
    folder_sessions = Map.get(socket.assigns.sessions_by_dir, {browser.env_id, session_path}, [])
    empty? = folder_sessions == []

    assign(socket,
      session_path: session_path,
      folder_sessions_empty?: empty?,
      folder_counts: CatalogState.counts(folder_sessions),
      folder_groups:
        Browser.folder_session_groups(folder_sessions, browser.folder_session_filter),
      folder_empty_message: Browser.folder_empty_message(empty?, browser.folder_session_filter)
    )
  end

  defp initial_browse(socket, env_id, path) do
    if connected?(socket) do
      browse(socket, env_id, path)
    else
      browse_disconnected(socket, env_id, path)
    end
  end

  defp browse_disconnected(socket, env_id, path) do
    query = Scanner.build_query(env_id, path)
    browser = socket.assigns.browser

    next_browser =
      case Scanner.browse_disconnected(query) do
        {:complete, frames, :ok} ->
          Browser.apply_frames(browser, frames)

        {:complete, frames, {:error, reason}} ->
          browser
          |> Browser.apply_frames(frames)
          |> Browser.fail_browse(reason)

        {:complete, frames, :halt} ->
          Browser.apply_frames(browser, frames)

        {:partial, frames} ->
          status = if frames == [], do: :opening, else: :loading

          browser
          |> Browser.apply_frames(frames)
          |> Browser.set_status(status)
      end

    assign_browser(socket, next_browser)
  end

  defp browse(socket, env_id, path) do
    query = Scanner.build_query(env_id, path)
    browser = socket.assigns.browser

    socket =
      if ref = browser.browse_ref do
        cancel_async(socket, {:workspace, ref})
      else
        socket
      end

    if connected?(socket) do
      view = self()
      ref = make_ref()

      socket
      |> assign_browser(Browser.begin_browse(browser, ref))
      |> start_async({:workspace, ref}, fn ->
        Scanner.stream_coalesced(query, view, ref)
      end)
    else
      assign_browser(socket, Browser.begin_browse(browser))
    end
  end

  defp first_env_id([%{id: id} | _]), do: id
  defp first_env_id(_), do: "host"

  defp non_empty(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  defp dom_safe_id(id) when is_binary(id) do
    String.replace(id, ~r/[^a-zA-Z0-9_-]/, "-")
  end
end
