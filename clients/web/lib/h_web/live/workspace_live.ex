defmodule HWeb.WorkspaceLive do
  @moduledoc """
  Workspace, environment, and session browser LiveView.
  """
  use HWeb, :live_view

  alias HWeb.{
    AgentSettingsComponents,
    Backend,
    CatalogState,
    InboxComponents,
    Layouts,
    PathCompletion
  }

  # Short initial budget during HTTP mount so fast local folders render on
  # first paint without ever blocking page load on a stalled mount or prompt.
  @initial_browse_budget_ms 150
  # Coalesce rapid scan frames in the async task to avoid multi-render thrash.
  @frame_coalesce_ms 16

  @doc false
  def run_initial_browse(query, parent, ref) do
    result =
      Backend.stream_workspace(query, fn frame ->
        send(parent, {ref, :frame, frame})
        :ok
      end)

    send(parent, {ref, :done, result})
  end

  @impl true
  def mount(params, _session, socket) do
    environments = Backend.list_environments()
    harnesses = Backend.list_harnesses()
    models = Backend.list_models()

    initial_env =
      case params["env_id"] do
        id when is_binary(id) and id != "" -> id
        _ -> first_env_id(environments)
      end

    initial_path = params["path"] || ""

    socket =
      socket
      |> assign(
        page_title: "Workspaces",
        environments: environments,
        harnesses: harnesses,
        models: models,
        env_id: initial_env,
        path: "",
        parent_path: nil,
        directories: [],
        catalog: CatalogState.new(),
        catalog_subscribed?: false,
        sessions_by_dir: %{},
        session_groups: [],
        session_counts: CatalogState.counts([]),
        selected_dir: nil,
        workspace_pane: "folders",
        folder_session_filter: "inbox",
        filter: "",
        new_session: nil,
        browse_error: nil,
        browse_ref: nil,
        browse_status: nil
      )
      |> load_sessions()
      |> initial_browse(initial_env, initial_path)

    {:ok, socket}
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
        {:noreply, apply_catalog_assigns(socket, next_catalog)}

      :stale ->
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, load_sessions(socket)}
    end
  end

  def handle_info({:workspace_frames, ref, task, frames}, socket) do
    send(task, {ref, :received})

    if socket.assigns.browse_ref == ref do
      {:noreply, apply_browse_frames(socket, frames)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:workspace_frame, ref, task, frame}, socket) do
    send(task, {ref, :received})

    if socket.assigns.browse_ref == ref do
      {:noreply, apply_browse_frame(socket, frame)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:workspace, ref}, result, socket) do
    if socket.assigns.browse_ref == ref do
      socket = assign(socket, :browse_ref, nil)

      case result do
        {:ok, :ok} -> {:noreply, socket}
        {:ok, {:error, reason}} -> {:noreply, browse_failed(socket, reason)}
        _ -> {:noreply, browse_failed(socket, :workspace_unavailable)}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("select_env", %{"env_id" => env_id}, socket) do
    {:noreply, browse(socket, env_id, "")}
  end

  def handle_event("browse_dir", %{"path" => path}, socket) do
    {:noreply, browse(socket, socket.assigns.env_id, path)}
  end

  def handle_event("browse_parent", _params, socket) do
    case socket.assigns.parent_path do
      nil -> {:noreply, socket}
      parent -> {:noreply, browse(socket, socket.assigns.env_id, parent)}
    end
  end

  def handle_event("browse_path", %{"path" => path}, socket) do
    {:noreply, browse(socket, socket.assigns.env_id, String.trim(path))}
  end

  def handle_event("filter_dirs", %{"filter" => filter}, socket) do
    {:noreply, assign(socket, :filter, filter)}
  end

  def handle_event("select_dir", %{"path" => path}, socket) do
    cond do
      path == socket.assigns.selected_dir ->
        {:noreply, assign(socket, :selected_dir, nil)}

      Enum.any?(socket.assigns.directories, &(&1.path == path)) ->
        {:noreply, assign(socket, selected_dir: path, workspace_pane: "sessions")}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_dir_selection", _params, socket) do
    {:noreply, assign(socket, :selected_dir, nil)}
  end

  def handle_event("show_pane", %{"pane" => pane}, socket) when pane in ["folders", "sessions"] do
    {:noreply, assign(socket, :workspace_pane, pane)}
  end

  def handle_event("complete_directory", params, socket) do
    lookup_id = params["lookup_id"]
    prefix = if is_binary(params["prefix"]), do: params["prefix"], else: ""
    target_id = params["target_id"] || "workspace-path-input"
    env_id = socket.assigns.env_id || "host"

    fallback_cwd =
      if is_binary(socket.assigns.path) and String.starts_with?(socket.assigns.path, "/"),
        do: socket.assigns.path,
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

  def handle_event("prepare_session", %{"cwd" => cwd} = params, socket) do
    env_id = params["env_id"] || socket.assigns.env_id

    if is_binary(cwd) and cwd != "" do
      models = Backend.list_models()

      draft =
        env_id
        |> HWeb.AgentSettings.new_session_draft(
          cwd,
          socket.assigns.harnesses,
          models
        )
        |> Map.put(:agents, HWeb.AgentSettings.load_agents(env_id, cwd))
        |> Map.put(:codex_credits, HWeb.AgentSettings.load_codex_credits())

      {:noreply,
       socket
       |> assign(new_session: draft, models: models)
       |> push_event("open_panel", %{id: "workspace-new-session"})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_session_draft", params, %{assigns: %{new_session: draft}} = socket)
      when not is_nil(draft) do
    {:noreply,
     assign(
       socket,
       :new_session,
       HWeb.AgentSettings.update_draft(draft, params, socket.assigns.models)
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
        case HWeb.AgentSettings.toggle_codex_credits(draft[:codex_credits], raw == "true") do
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
          HWeb.AgentSettings.save_agents(agents, draft.env_id, draft.cwd, text)

        {:noreply, assign(socket, :new_session, %{draft | agents: updated_agents})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("start_session", params, %{assigns: %{new_session: draft}} = socket)
      when not is_nil(draft) do
    draft = HWeb.AgentSettings.update_draft(draft, params, socket.assigns.models)
    create_params = HWeb.AgentSettings.create_params(draft)

    case Backend.create_session(create_params) do
      {:ok, %{session: session}} ->
        {:noreply, push_navigate(socket, to: ~p"/sessions/#{session.session_id}")}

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
        {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("toggle_attention", _params, socket), do: {:noreply, socket}

  def handle_event("rename_session", %{"sid" => sid, "title" => title}, socket) do
    case socket.assigns.catalog.by_id[sid] do
      %{status: "ok", archived: false, root_conversation_id: cid} ->
        case HWeb.SessionRename.rename(sid, cid, title) do
          {:ok, %{session: session}} ->
            {:noreply, apply_session_upsert(socket, session)}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, format_error(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("rename_session", _params, socket), do: {:noreply, socket}

  def handle_event("triage_branch", %{"sid" => sid, "cid" => cid} = params, socket) do
    case Backend.triage_branch(sid, cid, HWeb.BranchTriage.params(params)) do
      {:ok, %{session: session}} -> {:noreply, apply_session_upsert(socket, session)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("stop_session", %{"sid" => sid}, socket) when is_binary(sid) do
    case Backend.stop_session(sid, %{}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("stop_session", _params, socket), do: {:noreply, socket}

  def handle_event("archive_session", %{"sid" => sid} = params, socket) when is_binary(sid) do
    stop? = params["stop"] == "true"

    case Backend.archive_session(sid, %{"archived" => true, "stop" => stop?}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("archive_session", _params, socket), do: {:noreply, socket}

  def handle_event("unarchive_session", %{"sid" => sid}, socket) when is_binary(sid) do
    case Backend.archive_session(sid, %{"archived" => false}) do
      {:ok, %{session: session}} ->
        {:noreply, apply_session_upsert(socket, session)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("unarchive_session", _params, socket), do: {:noreply, socket}

  def handle_event("set_folder_session_filter", %{"mode" => mode}, socket)
      when mode in ["inbox", "running", "archived", "all"] do
    {:noreply, assign(socket, :folder_session_filter, mode)}
  end

  def handle_event("set_folder_session_filter", _params, socket), do: {:noreply, socket}

  def handle_event("review_workspace", params, socket) do
    with {:ok, %{session: session}} <-
           Backend.open_workspace_review(%{
             "env_id" => params["env_id"] || socket.assigns.env_id,
             "cwd" => non_empty(params["cwd"]) || socket.assigns.path
           }) do
      {:noreply, push_navigate(socket, to: ~p"/sessions/#{session.session_id}/review")}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, format_error(reason))}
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

    assign(socket,
      catalog: catalog,
      sessions_by_dir: Enum.group_by(root_sessions, &{&1.env_id, &1.cwd}),
      session_groups: CatalogState.group_by_workspace(catalog.sessions),
      session_counts: CatalogState.counts(catalog.sessions)
    )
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

    apply_catalog_assigns(socket, next_catalog)
  end

  defp folder_session_groups(sessions, filter_mode) do
    sessions
    |> CatalogState.filter_sessions(filter_mode)
    |> CatalogState.group_by_workspace()
  end

  defp folder_sessions_empty_message([], _filter_mode), do: "No sessions in this folder."
  defp folder_sessions_empty_message(_sessions, "inbox"), do: "No active sessions in this folder."

  defp folder_sessions_empty_message(_sessions, "running"),
    do: "No running sessions in this folder."

  defp folder_sessions_empty_message(_sessions, "archived"),
    do: "No archived sessions in this folder."

  defp folder_sessions_empty_message(_sessions, _filter_mode), do: "No sessions in this folder."

  defp initial_browse(socket, env_id, path) do
    if connected?(socket) do
      browse(socket, env_id, path)
    else
      browse_disconnected(socket, env_id, path)
    end
  end

  defp browse_disconnected(socket, env_id, path) do
    query = %{"env_id" => env_id} |> maybe_put("path", non_empty(path))
    parent = self()
    ref = make_ref()
    {pid, mon} = start_initial_browse_worker(query, parent, ref)

    deadline = System.monotonic_time(:millisecond) + @initial_browse_budget_ms

    try do
      case collect_initial_frames(ref, mon, [], deadline) do
        {:complete, frames, :ok} ->
          apply_browse_frames(socket, frames)

        {:complete, frames, {:error, reason}} ->
          socket
          |> apply_browse_frames(frames)
          |> browse_failed(reason)

        {:partial, frames} ->
          socket
          |> apply_browse_frames(frames)
          |> assign(:browse_status, if(frames == [], do: :opening, else: :loading))
      end
    after
      Process.exit(pid, :kill)
      Process.demonitor(mon, [:flush])
      flush_initial_frames(ref)
    end
  end

  defp start_initial_browse_worker(query, parent, ref) do
    args = [query, parent, ref]

    try do
      if Process.whereis(HWeb.TaskSupervisor) != nil do
        case Task.Supervisor.start_child(
               HWeb.TaskSupervisor,
               __MODULE__,
               :run_initial_browse,
               args
             ) do
          {:ok, pid} -> {pid, Process.monitor(pid)}
          _ -> :erlang.spawn_opt(__MODULE__, :run_initial_browse, args, [:monitor])
        end
      else
        :erlang.spawn_opt(__MODULE__, :run_initial_browse, args, [:monitor])
      end
    catch
      :exit, _ -> :erlang.spawn_opt(__MODULE__, :run_initial_browse, args, [:monitor])
    end
  end

  defp collect_initial_frames(ref, mon, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:partial, Enum.reverse(acc)}
    else
      receive do
        {^ref, :frame, frame} ->
          collect_initial_frames(ref, mon, [frame | acc], deadline)

        {^ref, :done, result} ->
          {:complete, Enum.reverse(acc), result}

        {:DOWN, ^mon, :process, _pid, _reason} ->
          {:partial, Enum.reverse(acc)}
      after
        remaining ->
          {:partial, Enum.reverse(acc)}
      end
    end
  end

  defp flush_initial_frames(ref) do
    receive do
      {^ref, _, _} -> flush_initial_frames(ref)
    after
      0 -> :ok
    end
  end

  defp browse(socket, env_id, path) do
    query = %{"env_id" => env_id} |> maybe_put("path", non_empty(path))

    socket =
      if ref = socket.assigns.browse_ref do
        cancel_async(socket, {:workspace, ref})
      else
        socket
      end

    if connected?(socket) do
      view = self()
      ref = make_ref()

      socket
      |> assign(browse_ref: ref, browse_status: :opening, browse_error: nil)
      |> start_async({:workspace, ref}, fn ->
        stream_coalesced(query, view, ref)
      end)
    else
      assign(socket, browse_status: :opening)
    end
  end

  defp stream_coalesced(query, view, ref) do
    Process.put({__MODULE__, :pending_frames}, [])
    Process.put({__MODULE__, :last_flush_ms}, System.monotonic_time(:millisecond))

    try do
      result =
        Backend.stream_workspace(query, fn frame ->
          pending = [frame | Process.get({__MODULE__, :pending_frames}, [])]
          now = System.monotonic_time(:millisecond)
          last = Process.get({__MODULE__, :last_flush_ms}, now)

          terminal? = frame.type in ["done", "error", "waiting"]

          if terminal? or now - last >= @frame_coalesce_ms do
            Process.put({__MODULE__, :pending_frames}, [])
            Process.put({__MODULE__, :last_flush_ms}, now)
            deliver_frames(view, ref, Enum.reverse(pending))
          else
            Process.put({__MODULE__, :pending_frames}, pending)
            :ok
          end
        end)

      case Process.get({__MODULE__, :pending_frames}) do
        [_ | _] = remaining ->
          _ = deliver_frames(view, ref, Enum.reverse(remaining))

        _ ->
          :ok
      end

      result
    after
      Process.delete({__MODULE__, :pending_frames})
      Process.delete({__MODULE__, :last_flush_ms})
    end
  end

  defp deliver_frames(view, ref, frames) do
    send(view, {:workspace_frames, ref, self(), frames})

    receive do
      {^ref, :received} -> :ok
    after
      5_000 -> :halt
    end
  end

  defp apply_browse_frames(socket, frames) do
    {socket, dir_updates} =
      Enum.reduce(frames, {socket, nil}, fn
        %{type: "opened"} = frame, {sock, _updates} ->
          {apply_browse_frame(sock, frame), %{}}

        %{type: "directories", directories: rows}, {sock, updates} ->
          base = updates || Map.new(sock.assigns.directories, &{&1.path, &1})
          next = Enum.reduce(rows, base, &Map.put(&2, &1.path, &1))
          {assign(sock, :browse_status, :loading), next}

        frame, {sock, updates} ->
          sock = flush_dir_updates(sock, updates)
          {apply_browse_frame(sock, frame), nil}
      end)

    flush_dir_updates(socket, dir_updates)
  end

  defp flush_dir_updates(socket, nil), do: socket

  defp flush_dir_updates(socket, dirs_map) do
    assign(socket, :directories, Enum.sort_by(Map.values(dirs_map), & &1.name))
  end

  defp apply_browse_frame(socket, %{type: "opened"} = frame) do
    same_folder? = frame.env_id == socket.assigns.env_id and frame.path == socket.assigns.path

    assign(socket,
      env_id: frame.env_id,
      path: frame.path,
      parent_path: frame.parent_path,
      directories: [],
      selected_dir: if(same_folder?, do: socket.assigns.selected_dir),
      workspace_pane: if(same_folder?, do: socket.assigns.workspace_pane, else: "folders"),
      filter: if(same_folder?, do: socket.assigns.filter, else: ""),
      browse_status: :loading
    )
  end

  defp apply_browse_frame(socket, %{type: "directories", directories: rows}) do
    existing = Map.new(socket.assigns.directories, &{&1.path, &1})
    directories = Enum.reduce(rows, existing, &Map.put(&2, &1.path, &1))

    assign(socket,
      directories: Enum.sort_by(Map.values(directories), & &1.name),
      browse_status: :loading
    )
  end

  defp apply_browse_frame(socket, %{type: "waiting"}),
    do: assign(socket, :browse_status, :waiting)

  defp apply_browse_frame(socket, %{type: "done", partial: partial?}) do
    selected = socket.assigns.selected_dir

    if (not partial? and selected) &&
         not Enum.any?(socket.assigns.directories, &(&1.path == selected)) do
      assign(socket, selected_dir: nil, browse_status: nil)
    else
      assign(socket, :browse_status, if(partial?, do: :partial))
    end
  end

  defp apply_browse_frame(socket, %{type: "error", code: code}), do: browse_failed(socket, code)

  defp browse_failed(socket, reason) do
    assign(socket, browse_status: :failed, browse_error: format_error(reason))
  end

  defp filter_directories(dirs, filter) when filter in [nil, ""], do: dirs

  defp filter_directories(dirs, filter) do
    q = String.downcase(String.trim(filter))
    Enum.filter(dirs, fn d -> String.contains?(String.downcase(d.name), q) end)
  end

  defp first_env_id([%{id: id} | _]), do: id
  defp first_env_id(_), do: "host"

  defp non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp format_error({:bad_request, msg}), do: msg
  defp format_error({:conflict, msg}), do: msg
  defp format_error(:unknown_environment), do: "Unknown execution environment"
  defp format_error(code) when code in ["not_found", :not_found], do: "Directory not found"
  defp format_error("not_directory"), do: "This path is not a directory."
  defp format_error("invalid_path"), do: "Invalid directory path."
  defp format_error("unknown_environment"), do: "Unknown execution environment."
  defp format_error(code) when code in ["eacces", "eperm"], do: "Folder access denied."

  defp format_error("timeout"),
    do: "Folder access timed out. Check for a permission prompt or unavailable drive, then retry."

  defp format_error("busy"), do: "Folder scans are busy. Please retry shortly."

  defp format_error(code) when code in ["workspace_unavailable", :workspace_unavailable],
    do: "Workspace listing unavailable."

  defp format_error(other), do: inspect(other)
end
