defmodule HWeb.PaneLive do
  @moduledoc """
  Exclusive full-viewport browser-tab LiveView for a single workspace pane
  (`/panes/:pane_id`, `/workbench/:workbench_id/panes/:pane_id`,
  `/sessions/:session_id/panes/:pane_id`, and
  `/sessions/:session_id/conversations/:conversation_id/panes/:pane_id`).

  Subscribes to the standalone workbench instance, session catalog, and (when a
  session is active or explicitly bound) active conversation stream via
  `HWeb.Backend` (`InVM` or `HTTP` `SSEBridge`) so multi-window, multi-monitor,
  and mobile views stay synchronized in real time.
  """

  use HWeb, :live_view

  import HWeb.SessionLive.{
    ChromeComponents,
    ComposerComponents,
    DialogComponents,
    PaneComponents,
    SidebarComponents,
    TranscriptComponents
  }

  alias H.Schema

  alias HWeb.{
    Activity,
    Backend,
    CatalogState,
    DynamicWorkbench,
    Extensions,
    InboxFilter,
    Layouts,
    PageTitle,
    ReviewPath
  }

  alias HWeb.SessionLive.{
    Commands,
    Events,
    State
  }

  alias HWeb.SessionLive.Workbench, as: SessionWorkbench

  @doc "Resolves a pane descriptor from `workspace`, `pane_id`, and URL `query` parameters."
  @spec resolve_pane(map(), String.t(), map()) :: map() | nil
  def resolve_pane(workspace, pane_id, query \\ %{})

  def resolve_pane(workspace, pane_id, query)
      when is_map(workspace) and is_binary(pane_id) and is_map(query) do
    panes = Map.get(workspace, "panes") || %{}

    case Map.get(panes, pane_id) do
      %{} = existing ->
        apply_query_overrides(existing, query)

      nil ->
        virtual_pane(pane_id, query)
    end
  end

  @impl true
  def mount(%{"pane_id" => pane_id} = params, _session, socket) do
    wb_id = SessionWorkbench.resolve_mount_workbench_id(socket, params)
    {socket, wire} = SessionWorkbench.load_workbench(socket, wb_id)
    initial_ws = if is_map(wire), do: wire["layout"]

    {session_id, url_cid, route_mode} =
      resolve_pane_session_target(socket, params, wire, initial_ws, pane_id)

    cid = url_cid || "1"

    socket =
      socket
      |> assign(
        pane_id: pane_id,
        pane_query: extract_pane_query(params),
        resolved_pane: nil,
        pane_title: pane_id,
        back_label: "← Workbench"
      )
      |> State.init_socket(%{
        session_id: session_id,
        url_cid: url_cid,
        cid: cid,
        params: params,
        workbench_id: wb_id,
        initial_workspace: initial_ws,
        route_mode: route_mode,
        load_workbench_chrome?: false
      })
      |> sync_pane_assigns()

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"session_id" => sid, "pane_id" => pane_id} = params, _uri, socket) do
    wb_id = SessionWorkbench.resolve_params_workbench_id(socket, params)
    {socket, _wire} = SessionWorkbench.load_workbench(socket, wb_id)
    url_cid = url_conversation_id(socket, params)
    previous_url_cid = socket.assigns.url_conversation_id

    socket =
      assign(socket,
        route_mode: :session,
        pane_id: pane_id,
        pane_query: extract_pane_query(params),
        url_conversation_id: url_cid,
        from_inbox?: params["from"] == "inbox",
        inbox_filter: InboxFilter.from_params(params)
      )

    socket =
      cond do
        sid != socket.assigns.session_id ->
          State.reset_for_session_switch(socket, sid, url_cid)

        url_cid == previous_url_cid ->
          State.recompute_catalog_assigns(socket)

        is_nil(url_cid) ->
          case Backend.get_session_detail(sid) do
            {:ok, detail} ->
              cid = CatalogState.resume_conversation_id(detail.session)

              socket
              |> State.assign_session_detail(detail)
              |> State.reset_for_conversation_switch(cid)

            {:error, reason} ->
              assign(socket, :error_banner, State.format_error(reason))
          end

        true ->
          State.reset_for_conversation_switch(socket, url_cid)
      end

    {:noreply, sync_pane_assigns(socket)}
  end

  def handle_params(%{"pane_id" => pane_id} = params, _uri, socket) do
    wb_id = SessionWorkbench.resolve_params_workbench_id(socket, params)
    wb_changed? = wb_id != socket.assigns.workbench_id
    {socket, wire} = SessionWorkbench.load_workbench(socket, wb_id)

    socket =
      assign(socket,
        route_mode: :workbench,
        pane_id: pane_id,
        pane_query: extract_pane_query(params),
        url_conversation_id: nil,
        from_inbox?: params["from"] == "inbox",
        inbox_filter: InboxFilter.from_params(params)
      )

    socket =
      if wb_changed? and is_map(wire) do
        {target_sid, target_cid} =
          resolve_workbench_pane_session(wire, wire["layout"], pane_id)

        case State.switch_to_workbench_session(socket, target_sid, target_cid) do
          {:ok, next_socket} -> next_socket
          {:missing_session, cleared} -> cleared
        end
      else
        State.recompute_catalog_assigns(socket)
      end

    {:noreply, sync_pane_assigns(socket)}
  end

  @impl true
  def terminate(_reason, socket) do
    State.unsubscribe_current(socket)
    SessionWorkbench.unsubscribe_workbench(socket)

    if socket.assigns[:catalog_subscribed?] do
      Backend.unsubscribe_sessions()
    end

    :ok
  end

  @impl true
  def handle_info({:workbench_frame, wb_id, seq, json_bin}, socket) do
    next_socket =
      if socket.assigns.route_mode == :workbench do
        SessionWorkbench.apply_workbench_frame(socket, wb_id, seq, json_bin)
      else
        apply_pinned_session_workbench_frame(socket, wb_id, seq, json_bin)
      end

    {:noreply, sync_pane_assigns(next_socket)}
  end

  @impl true
  def handle_info({:catalog_frame, seq, json_bin}, socket) do
    {:noreply, socket |> State.apply_catalog_frame(seq, json_bin) |> sync_pane_assigns()}
  end

  @impl true
  def handle_info({:commit_frame, _seq, json}, socket) do
    {:noreply, socket |> State.apply_commit_frame(json) |> sync_pane_assigns()}
  end

  @impl true
  def handle_info({:ephemeral_frame, json}, socket) do
    {:noreply, State.apply_ephemeral_frame(socket, json)}
  end

  @impl true
  def handle_info({:workbench_open_file, %{path: path} = payload}, socket) when is_binary(path) do
    query = State.maybe_put(%{"path" => path}, "source", Map.get(payload, :source))

    destination =
      if is_binary(socket.assigns.session_id) do
        ~p"/sessions/#{socket.assigns.session_id}/conversations/#{socket.assigns.conversation_id}/panes/preview?#{query}"
      else
        ~p"/panes/preview?#{query}"
      end

    {:noreply, push_patch(socket, to: destination)}
  end

  @impl true
  def handle_info({:workbench_open_file, _payload}, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:workbench_open_session_pane, payload}, socket) when is_map(payload) do
    sid = State.non_empty(Schema.get_field(payload, :session_id))
    cid = Commands.normalize_cid(Schema.get_field(payload, :conversation_id))

    if is_binary(sid) do
      {:noreply, push_navigate(socket, to: ~p"/sessions/#{sid}/conversations/#{cid}")}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("wb_inbox_pane_param", params, socket) when is_map(params) do
    next_query =
      socket.assigns.pane_query
      |> maybe_merge_query("scope", params["scope"], ~w(folder all))
      |> maybe_merge_query("mode", params["mode"], ~w(all inbox attention running archived))
      |> maybe_merge_query("subsessions", params["subsessions"], ~w(true false))

    {:noreply, socket |> assign(:pane_query, next_query) |> sync_pane_assigns()}
  end

  @impl true
  def handle_event("open_agent_settings", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  @impl true
  def handle_event("open_agent_settings", _params, socket) do
    {:noreply,
     socket
     |> State.hydrate_agent_modal(tab: "agent")
     |> push_event("open_panel", %{id: "agent-options"})}
  end

  @impl true
  def handle_event("inspect_tool", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  @impl true
  def handle_event("inspect_tool", params, socket) do
    %{session_id: sid, conversation_id: cid, ephemeral_live: live} = socket.assigns
    inspection = Activity.inspect_tool(params, live, &State.fetch_transcript_entry(sid, cid, &1))

    {:noreply,
     socket
     |> assign(:tool_inspection, inspection)
     |> push_event("open_panel", %{id: "tool-inspection"})}
  end

  @impl true
  def handle_event("rename_session" = event, params, socket) do
    {tag, next_socket} = Events.handle_event(event, params, socket)
    {tag, sync_pane_assigns(next_socket)}
  end

  @impl true
  def handle_event(event, params, socket) do
    Events.handle_event(event, params, socket)
  end

  # Private helpers

  defp resolve_pane_session_target(socket, %{"session_id" => sid} = params, _wire, _ws, _pane_id)
       when is_binary(sid) and sid != "" do
    {sid, url_conversation_id(socket, params), :session}
  end

  defp resolve_pane_session_target(_socket, _params, wire, ws, pane_id) do
    {sid, cid} = resolve_workbench_pane_session(wire, ws, pane_id)
    {sid, cid, :workbench}
  end

  defp resolve_workbench_pane_session(wire, ws, pane_id) do
    pane = if is_map(ws), do: get_in(ws, ["panes", pane_id])

    {candidate_sid, candidate_cid} =
      case pane do
        %{"kind" => "chat", "params" => p} when is_map(p) ->
          sid =
            State.non_empty(p["session_id"]) ||
              (is_map(wire) && State.non_empty(wire["active_session_id"]))

          cid =
            State.non_empty(p["conversation_id"]) ||
              (is_map(wire) && State.non_empty(wire["active_conversation_id"]))

          {sid, cid}

        _ ->
          if is_map(wire) do
            {State.non_empty(wire["active_session_id"]),
             State.non_empty(wire["active_conversation_id"])}
          else
            {nil, nil}
          end
      end

    if is_binary(candidate_sid) do
      case Backend.get_session_detail(candidate_sid) do
        {:ok, _detail} -> {candidate_sid, candidate_cid}
        {:error, _} -> {nil, nil}
      end
    else
      {nil, nil}
    end
  end

  defp apply_pinned_session_workbench_frame(socket, wb_id, seq, json_bin) do
    if wb_id != socket.assigns.workbench_id or seq <= socket.assigns.workbench_seq do
      socket
    else
      case JSON.decode(json_bin) do
        {:ok, %{"layout" => %{} = next_ws}} ->
          socket
          |> assign(workspace: next_ws, workbench_seq: seq)
          |> State.sync_derived_assigns()

        _ ->
          socket
      end
    end
  end

  defp sync_pane_assigns(socket) do
    a = socket.assigns
    has_session? = is_binary(a.session_id) and a.session_id != ""
    pane = resolve_pane(a.workspace, a.pane_id, a.pane_query, has_session?)
    pane_title = if pane, do: DynamicWorkbench.pane_title(pane), else: "Pane"

    {session_label, back_path, back_label} =
      if has_session? do
        label = PageTitle.session(a.session, a.session_id)
        {label, ~p"/sessions/#{a.session_id}/conversations/#{a.conversation_id}", "← Session"}
      else
        {"Workbench", SessionWorkbench.workbench_path(a.workbench_id), "← Workbench"}
      end

    assign(socket,
      resolved_pane: pane,
      pane_title: pane_title,
      session_label: session_label,
      page_title: "#{pane_title} · #{session_label}",
      session_back_path: back_path,
      back_label: back_label
    )
  end

  defp resolve_pane(workspace, pane_id, query, false) do
    case resolve_pane(workspace, pane_id, query) do
      %{"kind" => "inbox", "params" => params} = pane ->
        if Map.has_key?(query, "scope") or Map.has_key?(workspace["panes"] || %{}, pane_id) do
          pane
        else
          put_in(pane, ["params"], Map.put(params, "scope", "all"))
        end

      other ->
        other
    end
  end

  defp resolve_pane(workspace, pane_id, query, true) do
    case resolve_pane(workspace, pane_id, query) do
      %{"kind" => "inbox", "params" => params} = pane ->
        if not Map.has_key?(query, "scope") and workspace["preset_id"] == "empty-workbench" do
          put_in(pane, ["params"], Map.put(params, "scope", "folder"))
        else
          pane
        end

      other ->
        other
    end
  end

  defp extract_pane_query(params) when is_map(params) do
    Map.take(params, ~w(path source tab commit readonly scope mode subsessions env_id provider))
  end

  defp maybe_merge_query(query, key, val, allowed) when is_binary(val) do
    if val in allowed, do: Map.put(query, key, val), else: query
  end

  defp maybe_merge_query(query, _key, _val, _allowed), do: query

  defp apply_query_overrides(%{"kind" => "file_preview"} = pane, query) do
    overrides = build_preview_params(query)

    if map_size(overrides) == 0 do
      pane
    else
      merged = Map.merge(pane["params"] || %{}, overrides)
      title = if is_binary(merged["path"]), do: Path.basename(merged["path"]), else: pane["title"]
      pane |> Map.put("params", merged) |> Map.put("title", title)
    end
  end

  defp apply_query_overrides(%{"kind" => "file_browser"} = pane, query),
    do: merge_pane_overrides(pane, build_browser_params(query))

  defp apply_query_overrides(%{"kind" => "inbox"} = pane, query),
    do: merge_pane_overrides(pane, build_inbox_params(query))

  defp apply_query_overrides(%{"kind" => "settings"} = pane, query),
    do: merge_pane_overrides(pane, build_settings_params(query))

  defp apply_query_overrides(pane, _query), do: pane

  defp merge_pane_overrides(pane, overrides) when map_size(overrides) == 0, do: pane

  defp merge_pane_overrides(pane, overrides),
    do: Map.put(pane, "params", Map.merge(pane["params"] || %{}, overrides))

  defp virtual_pane("chat", _query),
    do: %{"id" => "chat", "kind" => "chat", "title" => "Chat", "params" => %{}}

  defp virtual_pane("chat:" <> _ = id, _query),
    do: %{"id" => id, "kind" => "chat", "title" => "Chat", "params" => %{}}

  defp virtual_pane("sidebar", _query),
    do: %{"id" => "sidebar", "kind" => "sidebar", "title" => "Session details", "params" => %{}}

  defp virtual_pane(id, _query)
       when id == "conversations" or
              binary_part(id, 0, min(byte_size(id), 14)) == "conversations:",
       do: %{"id" => id, "kind" => "conversations", "title" => "Conversations", "params" => %{}}

  defp virtual_pane(id, query)
       when id == "inbox" or binary_part(id, 0, min(byte_size(id), 6)) == "inbox:" do
    %{
      "id" => id,
      "kind" => "inbox",
      "title" => "Sessions",
      "params" => Map.merge(%{"scope" => "folder", "mode" => "all"}, build_inbox_params(query))
    }
  end

  defp virtual_pane(id, query)
       when id == "workspaces" or binary_part(id, 0, min(byte_size(id), 11)) == "workspaces:" do
    %{
      "id" => id,
      "kind" => "workspaces",
      "title" => "Workspaces",
      "params" => build_workspaces_params(query)
    }
  end

  defp virtual_pane(id, query) when id in ["files", "file_browser"] do
    %{
      "id" => id,
      "kind" => "file_browser",
      "title" => "Files",
      "params" => build_browser_params(query)
    }
  end

  defp virtual_pane("preview", query), do: build_virtual_preview("preview", query)
  defp virtual_pane("preview:" <> _ = id, query), do: build_virtual_preview(id, query)
  defp virtual_pane("file_preview", query), do: build_virtual_preview("preview", query)

  defp virtual_pane("ext:" <> rest = id, _query) do
    case String.split(rest, ":", parts: 2) do
      [ext_id, slug] when ext_id != "" and slug != "" ->
        title =
          case Extensions.find_pane(ext_id, slug) do
            {:ok, spec} -> spec.title
            :error -> slug
          end

        %{
          "id" => id,
          "kind" => "extension",
          "title" => title,
          "params" => %{"ext_id" => ext_id, "pane_slug" => slug}
        }

      _ ->
        nil
    end
  end

  defp virtual_pane("artifact:" <> artifact_id = id, _query) when artifact_id != "" do
    %{
      "id" => id,
      "kind" => "artifact",
      "title" => "Artifact",
      "params" => %{"artifact_id" => artifact_id}
    }
  end

  defp virtual_pane(id, query)
       when id == "settings" or binary_part(id, 0, min(byte_size(id), 9)) == "settings:" do
    %{
      "id" => id,
      "kind" => "settings",
      "title" => "Settings",
      "params" => build_settings_params(query)
    }
  end

  defp virtual_pane(id, _query)
       when id in ["agent-options", "agent_settings"] or
              binary_part(id, 0, min(byte_size(id), 14)) == "agent-options:",
       do: %{"id" => id, "kind" => "agent_settings", "title" => "Agent settings", "params" => %{}}

  defp virtual_pane(id, _query) when id in ["tool-inspection", "tool_inspection"],
    do: %{"id" => id, "kind" => "tool_inspection", "title" => "Tool call", "params" => %{}}

  defp virtual_pane(id, _query) when id in ["session-tree", "session_tree"],
    do: %{"id" => id, "kind" => "session_tree", "title" => "Session tree", "params" => %{}}

  defp virtual_pane(id, _query) when id in ["slash-help", "slash_help"],
    do: %{"id" => id, "kind" => "slash_help", "title" => "Slash commands", "params" => %{}}

  defp virtual_pane(_other, _query), do: nil

  defp build_settings_params(query) do
    tab = if query["tab"] in ["catalogue", "keys", "codex"], do: query["tab"]

    %{}
    |> State.maybe_put("tab", tab)
    |> State.maybe_put("provider", State.non_empty(query["provider"]))
  end

  defp build_virtual_preview(id, query) do
    params = build_preview_params(query)

    title =
      case params["path"] do
        path when is_binary(path) and path != "" -> Path.basename(path)
        _ -> "Preview"
      end

    %{"id" => id, "kind" => "file_preview", "title" => title, "params" => params}
  end

  defp build_preview_params(query) do
    path =
      case query["path"] do
        p when is_binary(p) -> if ReviewPath.valid?(p), do: p
        _ -> nil
      end

    source = State.non_empty(query["source"])
    readonly = if query["readonly"] == "true", do: true

    %{}
    |> State.maybe_put("path", path)
    |> State.maybe_put("source", source)
    |> State.maybe_put("readonly", readonly)
  end

  defp build_browser_params(query) do
    tab = if query["tab"] in ["files", "changes", "history"], do: query["tab"]
    commit = State.non_empty(query["commit"])

    %{}
    |> State.maybe_put("tab", tab)
    |> State.maybe_put("commit", commit)
  end

  defp build_inbox_params(query) do
    scope = if query["scope"] in ["folder", "all"], do: query["scope"]

    mode =
      if query["mode"] in ["all", "inbox", "attention", "running", "archived"], do: query["mode"]

    subsessions =
      case query["subsessions"] do
        "true" -> true
        "false" -> false
        _ -> nil
      end

    %{}
    |> State.maybe_put("scope", scope)
    |> State.maybe_put("mode", mode)
    |> State.maybe_put("subsessions", subsessions)
  end

  defp build_workspaces_params(query) do
    %{}
    |> State.maybe_put("env_id", State.non_empty(query["env_id"]))
    |> State.maybe_put("path", State.non_empty(query["path"]))
  end

  defp url_conversation_id(%{assigns: %{live_action: :conversation}}, params),
    do: Commands.normalize_cid(params["conversation_id"])

  defp url_conversation_id(_socket, _params), do: nil
end
