defmodule HWeb.PaneLive do
  @moduledoc """
  Exclusive full-viewport browser-tab LiveView for a single workspace pane
  (`/sessions/:session_id/panes/:pane_id` and
  `/sessions/:session_id/conversations/:conversation_id/panes/:pane_id`).

  Subscribes to the session catalog and active conversation stream via
  `HWeb.Backend` (`InVM` or `HTTP` `SSEBridge`) so multi-window, multi-monitor,
  and mobile views stay synchronized in real time. Supports both panes open in
  the session's `"workspace"` document and virtual/direct pane IDs (`"chat"`,
  `"sidebar"`, `"files"`, `"preview"`, `"ext:<ext_id>:<slug>"`,
  `"artifact:<id>"`).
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

  alias HWeb.{
    Activity,
    AgentSettings,
    Backend,
    BranchTriage,
    CatalogState,
    ComposerAttachment,
    DynamicWorkbench,
    Extensions,
    InboxFilter,
    Layouts,
    PageTitle,
    PathCompletion,
    ReviewPath,
    SessionRename,
    SlashCommands,
    Transcript
  }

  alias HWeb.SessionLive.{
    AgentModal,
    Commands,
    Composer,
    DirectoryPicker,
    FolderNav,
    State,
    TreeState
  }

  @doc "Resolves a pane descriptor from `workspace`, `pane_id`, and URL `query` parameters."
  @spec resolve_pane(map(), String.t(), map()) :: map() | nil
  def resolve_pane(workspace, pane_id, query \\ %{})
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
  def mount(%{"session_id" => session_id, "pane_id" => pane_id} = params, _session, socket) do
    url_cid = url_conversation_id(socket, params)
    cid = url_cid || "1"
    models = if connected?(socket), do: Backend.list_models(), else: []

    socket =
      socket
      |> assign(
        session_id: session_id,
        conversation_id: cid,
        url_conversation_id: url_cid,
        pane_id: pane_id,
        pane_query: extract_pane_query(params),
        resolved_pane: nil,
        pane_title: pane_id,
        from_inbox?: params["from"] == "inbox",
        review_file: nil,
        inbox_filter: InboxFilter.from_params(params),
        subscribed_cid: nil,
        catalog: CatalogState.new(),
        catalog_subscribed?: false,
        sidebar_items: State.ordered_sidebar_items(),
        folder_nav: %FolderNav{},
        agent_modal: %AgentModal{},
        picker: %DirectoryPicker{},
        tree: TreeState.new(cid),
        fork_edit: nil,
        harnesses: Backend.list_harnesses(),
        session_tags: [],
        tag_error: nil,
        open_reply_by_default?: false,
        session: nil,
        session_parent: nil,
        conversations: [],
        tasks: [],
        profile: nil,
        thinking_levels: AgentSettings.thinking_levels(),
        transcript: Transcript.new(session_id: session_id, conversation_id: cid),
        cursor_seq: nil,
        ephemeral_live: %{},
        tail_activity: nil,
        tool_inspection: nil,
        inbox: [],
        agent: %{},
        usage: %{},
        usage_summary: nil,
        usage_details: HWeb.SessionLive.UsageDisplay.details(nil),
        running_context: %{},
        workspace: H.WorkspaceLayout.default(),
        artifacts: %{},
        running_context_md: nil,
        show_running_context_pane?: false,
        has_visible_message?: false,
        show_running_context_override: nil,
        turn_metrics: [],
        before_entry_id: nil,
        has_more: false,
        run_active?: false,
        extension_status: nil,
        extension_status_loaded?: false,
        extension_status_summary: "",
        composer_text: "",
        composer_destination: Composer.composer_destination(session_id, cid, nil),
        attachment_error: nil,
        cwd_missing?: false,
        error_banner: nil,
        info_banner: nil
      )
      |> State.assign_model_groups(models)
      |> State.sync_derived_assigns()
      |> allow_upload(:attachment, ComposerAttachment.upload_options())
      |> stream_configure(:entries, dom_id: &"entry-#{&1["id"]}")
      |> State.load_catalog()
      |> State.load_initial(session_id, url_cid)
      |> sync_pane_assigns()

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"session_id" => sid, "pane_id" => pane_id} = params, _uri, socket) do
    url_cid = url_conversation_id(socket, params)
    previous_url_cid = socket.assigns.url_conversation_id

    socket =
      assign(socket,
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

  @impl true
  def terminate(_reason, socket) do
    State.unsubscribe_current(socket)

    if socket.assigns[:catalog_subscribed?] do
      Backend.unsubscribe_sessions()
    end

    :ok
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
    query =
      %{"path" => path}
      |> State.maybe_put("source", Map.get(payload, :source))

    destination =
      ~p"/sessions/#{socket.assigns.session_id}/conversations/#{socket.assigns.conversation_id}/panes/preview?#{query}"

    {:noreply, push_patch(socket, to: destination)}
  end

  @impl true
  def handle_info({:workbench_open_file, _payload}, socket), do: {:noreply, socket}

  @impl true
  def handle_event("dismiss_error", _params, socket),
    do: {:noreply, assign(socket, :error_banner, nil)}

  @impl true
  def handle_event("dismiss_info", _params, socket),
    do: {:noreply, assign(socket, :info_banner, nil)}

  @impl true
  def handle_event("toggle_running_context", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_running_context_override, not socket.assigns.show_running_context_pane?)
     |> State.sync_derived_assigns()}
  end

  @impl true
  def handle_event("new_session", _params, socket), do: Commands.new_session(socket, :keep_draft)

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
  def handle_event("toggle_folder_subsessions", _params, socket) do
    %FolderNav{} = folder_nav = socket.assigns.folder_nav
    next_nav = %FolderNav{folder_nav | show_subsessions?: not folder_nav.show_subsessions?}

    {:noreply,
     socket
     |> assign(:folder_nav, next_nav)
     |> State.recompute_catalog_assigns()}
  end

  @impl true
  def handle_event("add_session_tags", %{"tags" => raw_tags}, socket) when is_binary(raw_tags) do
    new_tags =
      raw_tags |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    tags = Enum.uniq(socket.assigns.session_tags ++ new_tags)

    socket =
      case State.save_session_tags(socket, tags) do
        {:ok, socket} -> push_event(socket, "session_tags_added", %{value: raw_tags})
        {:error, socket} -> socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("remove_session_tag", %{"tag" => tag}, socket) when is_binary(tag) do
    {_result, socket} =
      State.save_session_tags(socket, List.delete(socket.assigns.session_tags, tag))

    {:noreply, socket}
  end

  @impl true
  def handle_event("rename_session", %{"sid" => sid, "title" => title}, socket) do
    case socket.assigns.catalog.by_id[sid] do
      %{status: "ok", archived: false, root_conversation_id: cid} ->
        case SessionRename.rename(sid, cid, title) do
          {:ok, %{session: session}} ->
            normalized = CatalogState.normalize_session(session)

            {:noreply,
             socket
             |> assign(session: normalized, error_banner: nil)
             |> State.apply_session_to_catalog(normalized)
             |> sync_pane_assigns()}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("triage_branch", %{"cid" => cid} = params, socket) do
    case Backend.triage_branch(socket.assigns.session_id, cid, BranchTriage.params(params)) do
      {:ok, %{session: updated}} ->
        normalized = CatalogState.normalize_session(updated)

        {:noreply,
         socket
         |> assign(session: normalized, error_banner: nil)
         |> State.apply_session_to_catalog(normalized)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  @impl true
  def handle_event("composer_change", %{"content" => content} = params, socket)
      when is_binary(content) do
    socket = assign(socket, :composer_text, content)

    socket =
      if params["_target"] == ["attachment"],
        do: assign(socket, :attachment_error, nil),
        else: socket

    {:noreply, socket}
  end

  @impl true
  def handle_event("remove_attachment", %{"ref" => ref}, socket) do
    {:noreply, socket |> Composer.remove_attachment(ref) |> assign(:attachment_error, nil)}
  end

  @impl true
  def handle_event("cancel_fork_edit", _params, socket),
    do: {:noreply, Composer.cancel_fork_edit(socket)}

  @impl true
  def handle_event("select_empty_harness", %{"harness_id" => id}, socket) do
    if Composer.empty_root_session?(socket) and
         Enum.any?(socket.assigns.harnesses, &(&1.id == id)) do
      case Backend.change_session_harness(socket.assigns.session_id, id) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(:error_banner, nil)
           |> State.refresh_detail()
           |> State.sync_derived_assigns()}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("submit", params, socket) do
    raw_text = if is_binary(params["content"]), do: params["content"], else: ""
    text = State.non_empty(raw_text) || ""
    submit_mode = if params["mode"] == "steer", do: :steer, else: :follow_up

    cond do
      params["destination"] != socket.assigns.composer_destination ->
        {:noreply, socket}

      fork_edit = socket.assigns.fork_edit ->
        if String.trim(raw_text) == "/fork cancel" do
          {:noreply, Composer.cancel_fork_edit(socket)}
        else
          Composer.submit_fork_edit(socket, fork_edit, text, params["request_id"])
        end

      true ->
        dispatch_composer_submit(socket, raw_text, text, submit_mode, params["request_id"])
    end
  end

  @impl true
  def handle_event("continue_run", params, socket) do
    {tag, next_socket} =
      Composer.send_submit(socket, %{"type" => "continue"}, params["request_id"],
        clear_composer?: false
      )

    {tag, State.sync_derived_assigns(next_socket)}
  end

  @impl true
  def handle_event("abort", params, socket) do
    execute_conversation_command(socket, "abort", %{}, params["request_id"])
  end

  @impl true
  def handle_event("abort_task", params, socket) do
    task_id = params["task-id"] || params["task_id"]
    Commands.abort_specific_task(socket, task_id, params["request_id"], clear_composer?: false)
  end

  @impl true
  def handle_event("approve_tool", params, socket) do
    task_id_raw = params["task-id"] || params["task_id"]
    decision = params["decision"]
    reason = State.non_empty(params["reason"])

    case {Commands.parse_pos_int(task_id_raw), decision} do
      {{:ok, task_id}, d} when d in ["allow", "deny"] ->
        args = State.maybe_put(%{"task_id" => task_id, "decision" => d}, "reason", reason)
        execute_conversation_command(socket, "approve_tool", args, params["request_id"])

      _ ->
        {:noreply, assign(socket, :error_banner, "Invalid tool approval parameters.")}
    end
  end

  @impl true
  def handle_event("workspace_wait", params, socket) do
    args = Map.take(params, ["action", "task_id", "lease_id"])
    execute_conversation_command(socket, "workspace_wait", args, params["request_id"])
  end

  @impl true
  def handle_event("open_agent_settings", _params, socket) do
    {:noreply,
     socket
     |> State.hydrate_agent_modal(tab: "agent")
     |> push_event("open_panel", %{id: "agent-options"})}
  end

  @impl true
  def handle_event("select_agent_settings_tab", %{"tab" => tab}, socket)
      when tab in ["agent", "policy", "budget"] do
    %AgentModal{} = modal = socket.assigns.agent_modal
    {:noreply, assign(socket, :agent_modal, %AgentModal{modal | tab: tab})}
  end

  @impl true
  def handle_event("select_provider", %{"provider" => provider}, socket)
      when is_binary(provider) do
    if is_map_key(socket.assigns.model_groups, provider) do
      %AgentModal{} = current_modal = socket.assigns.agent_modal
      modal = %AgentModal{current_modal | provider_filter: provider}
      {:noreply, socket |> assign(:agent_modal, modal) |> State.sync_derived_assigns()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("configure", params, socket) do
    args = Map.take(params, ["model", "thinking"])

    if map_size(args) == 0 do
      {:noreply, socket}
    else
      execute_conversation_command(socket, "configure", args, params["request_id"])
    end
  end

  @impl true
  def handle_event("complete_path", params, socket) do
    kind = params["kind"] || "path"
    prefix = if is_binary(params["prefix"]), do: params["prefix"], else: ""
    session = socket.assigns.session
    env_id = if(session, do: session.env_id) || "host"
    cwd = if(session && is_binary(session.cwd), do: session.cwd, else: "/")

    result =
      case kind do
        "workspace_file" ->
          PathCompletion.complete_session_files(socket.assigns.session_id, prefix)

        _ ->
          PathCompletion.complete_paths(env_id, cwd, prefix, shell?: params["shell"] == true)
      end

    items =
      case result do
        {:ok, list} -> list
        _ -> []
      end

    {:noreply,
     push_event(socket, "completion_results", %{
       lookup_id: params["lookup_id"],
       target_id: params["target_id"] || "prompt-input",
       kind: kind,
       prefix: prefix,
       items: items
     })}
  end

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
  def handle_event("load_earlier", _params, socket), do: {:noreply, State.load_earlier(socket)}

  @impl true
  def handle_event("edit_entry", %{"entry_id" => entry_id}, socket) when is_binary(entry_id) do
    {:noreply, Composer.begin_fork_edit(socket, entry_id, socket.assigns.conversation_id)}
  end

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp sync_pane_assigns(socket) do
    a = socket.assigns
    pane = resolve_pane(a.workspace, a.pane_id, a.pane_query)
    pane_title = if pane, do: DynamicWorkbench.pane_title(pane), else: "Pane"
    session_label = PageTitle.session(a.session, a.session_id)

    assign(socket,
      resolved_pane: pane,
      pane_title: pane_title,
      session_label: session_label,
      page_title: "#{pane_title} · #{session_label}",
      session_back_path: ~p"/sessions/#{a.session_id}/conversations/#{a.conversation_id}"
    )
  end

  defp dispatch_composer_submit(socket, raw_text, text, submit_mode, request_id) do
    case SlashCommands.parse_input(raw_text) do
      {:command, cmd, arg} when submit_mode != :steer ->
        {tag, next_socket} = Commands.execute_slash_command(socket, cmd, arg, request_id)
        {tag, State.sync_derived_assigns(next_socket)}

      {:user_shell, shell_cmd, context_mode} when submit_mode != :steer ->
        Commands.execute_user_shell(socket, shell_cmd, context_mode, request_id)

      {:message, clean_text} ->
        {tag, next_socket} = Composer.submit_message(socket, clean_text, submit_mode, request_id)
        {tag, State.sync_derived_assigns(next_socket)}

      _ ->
        {tag, next_socket} = Composer.submit_message(socket, text, submit_mode, request_id)
        {tag, State.sync_derived_assigns(next_socket)}
    end
  end

  defp execute_conversation_command(socket, command, args, request_id) do
    envelope = Commands.build_envelope(socket, command, args, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} -> {:noreply, assign(socket, :error_banner, nil)}
      {:error, reason} -> {:noreply, assign(socket, :error_banner, State.format_error(reason))}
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
