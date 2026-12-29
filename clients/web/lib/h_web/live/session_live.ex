defmodule HWeb.SessionLive do
  @moduledoc """
  LiveView orchestrator for a running or resumed `H` session and conversation branch.

  Owns LiveView socket lifecycle and UI event routing (`mount/3`, `handle_params/3`,
  `terminate/2`, `handle_info/2`, `handle_event/3`), delegating stream/catalog
  state management to `HWeb.SessionLive.State`, slash/shell command dispatch to
  `HWeb.SessionLive.Commands`, composer uploads and fork-edit flows to
  `HWeb.SessionLive.Composer`, and directory recovery to
  `HWeb.SessionLive.DirectoryPicker`.
  """
  use HWeb, :live_view

  import HWeb.AgentSettings, only: [format_approval_policy: 1, format_budget_summary: 1]

  import HWeb.SessionLive.Composer,
    only: [
      completion_metadata_json: 1,
      composer_destination: 1,
      upload_error: 1
    ]

  import HWeb.SessionLive.State,
    only: [
      format_extension_status_summary: 1,
      ordered_sidebar_items: 0,
      sidebar_context: 1,
      tree_kind_label: 1,
      usage_summary: 1
    ]

  alias HWeb.{
    Activity,
    AgentSettings,
    AgentSettingsComponents,
    Backend,
    BranchTriage,
    CatalogState,
    ComposerAttachment,
    ConversationComponents,
    InboxComponents,
    InboxFilter,
    Layouts,
    Markdown,
    PageTitle,
    PathCompletion,
    ReviewPath,
    SessionTree,
    SlashCommands,
    Transcript
  }

  alias HWeb.SessionLive.{Commands, Composer, DirectoryPicker, State}

  @impl true
  def mount(%{"session_id" => session_id} = params, _session, socket) do
    url_cid = url_conversation_id(socket, params)
    cid = url_cid || "1"

    socket =
      socket
      |> assign(
        session_id: session_id,
        conversation_id: cid,
        url_conversation_id: url_cid,
        from_inbox?: params["from"] == "inbox",
        review_file: nil,
        inbox_filter: InboxFilter.from_params(params),
        subscribed_cid: nil,
        catalog: CatalogState.new(),
        catalog_subscribed?: false,
        folder_groups: [],
        folder_filter: %InboxFilter{},
        folder_subsessions_count: 0,
        show_folder_subsessions?: false,
        inbox_neighbors: nil,
        session_tags: [],
        tag_error: nil,
        open_reply_by_default?: false,
        session: nil,
        session_parent: nil,
        conversations: [],
        tasks: [],
        model_groups:
          if(connected?(socket),
            do: Backend.list_models() |> Enum.group_by(& &1.provider),
            else: %{}
          ),
        provider_filter: nil,
        profile: nil,
        agent_settings_tab: "agent",
        agents_file: nil,
        codex_credits: nil,
        thinking_levels: AgentSettings.thinking_levels(),
        transcript: Transcript.new(session_id: session_id, conversation_id: cid),
        cursor_seq: nil,
        committed_docs: %{},
        ephemeral_live: %{},
        tail_activity: nil,
        tool_inspection: nil,
        inbox: [],
        agent: %{},
        usage: %{},
        running_context: %{},
        running_context_md: nil,
        show_running_context_pane?: false,
        has_visible_message?: false,
        show_running_context_override: nil,
        turn_metrics: [],
        before_entry_id: nil,
        has_more: false,
        run_active?: false,
        extension_status: nil,
        composer_text: "",
        attachment_error: nil,
        cwd_missing?: false,
        show_fork_picker?: false,
        picker_env_id: "host",
        picker_path: "",
        picker_parent_path: nil,
        picker_dirs: [],
        picker_error: nil,
        error_banner: nil,
        info_banner: nil,
        fork_edit: nil,
        tree_raw: nil,
        tree_view: SessionTree.project(nil, current_conversation_id: cid),
        tree_filter: "default",
        tree_query: "",
        tree_folded_ids: MapSet.new(),
        tree_error: nil
      )
      |> allow_upload(:attachment, ComposerAttachment.upload_options())
      |> stream_configure(:entries, dom_id: &"entry-#{&1["id"]}")
      |> State.load_catalog()
      |> State.load_initial(session_id, url_cid)

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"session_id" => sid} = params, _uri, socket) do
    url_cid = url_conversation_id(socket, params)
    previous_url_cid = socket.assigns.url_conversation_id

    socket =
      assign(socket,
        from_inbox?: params["from"] == "inbox",
        inbox_filter: InboxFilter.from_params(params),
        url_conversation_id: url_cid,
        review_file: if(ReviewPath.valid?(params["file"]), do: params["file"])
      )

    cond do
      sid != socket.assigns.session_id ->
        {:noreply,
         socket
         |> State.unsubscribe_current()
         |> Composer.reset_composer()
         |> assign(
           session_id: sid,
           show_folder_subsessions?: false,
           tag_error: nil,
           provider_filter: nil,
           agent_settings_tab: "agent",
           agents_file: nil,
           codex_credits: nil,
           running_context: %{},
           has_visible_message?: false,
           show_running_context_override: nil,
           cwd_missing?: false,
           show_fork_picker?: false,
           picker_error: nil,
           info_banner: nil,
           extension_status: nil,
           fork_edit: nil,
           tree_raw: nil,
           tree_filter: "default",
           tree_query: "",
           tree_folded_ids: MapSet.new(),
           tree_error: nil
         )
         |> State.load_initial(sid, url_cid)}

      url_cid == previous_url_cid ->
        # Query-only patches and catalog updates must not retarget an open transcript.
        {:noreply, State.recompute_catalog_assigns(socket)}

      is_nil(url_cid) ->
        case Backend.get_session_detail(sid) do
          {:ok, detail} ->
            cid = CatalogState.resume_conversation_id(detail.session)
            {:noreply, socket |> State.assign_session_detail(detail) |> switch_conversation(cid)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      true ->
        {:noreply, switch_conversation(socket, url_cid)}
    end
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
    {:noreply, State.apply_catalog_frame(socket, seq, json_bin)}
  end

  def handle_info({:commit_frame, _seq, json}, socket) do
    {:noreply, State.apply_commit_frame(socket, json)}
  end

  def handle_info({:ephemeral_frame, json}, socket) do
    {:noreply, State.apply_ephemeral_frame(socket, json)}
  end

  @impl true
  def handle_event("toggle_running_context", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_running_context_override, not socket.assigns.show_running_context_pane?)
     |> State.sync_derived_assigns()}
  end

  def handle_event("toggle_folder_subsessions", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_folder_subsessions?, not socket.assigns.show_folder_subsessions?)
     |> State.recompute_catalog_assigns()}
  end

  def handle_event("new_session", _params, socket), do: Commands.new_session(socket, :keep_draft)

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

  def handle_event("remove_session_tag", %{"tag" => tag}, socket) when is_binary(tag) do
    {_result, socket} =
      State.save_session_tags(socket, List.delete(socket.assigns.session_tags, tag))

    {:noreply, socket}
  end

  def handle_event(event, _params, socket)
      when event in ["add_session_tags", "remove_session_tag"],
      do: {:noreply, socket}

  def handle_event("dismiss_error", _params, socket),
    do: {:noreply, assign(socket, :error_banner, nil)}

  def handle_event("dismiss_info", _params, socket),
    do: {:noreply, assign(socket, :info_banner, nil)}

  def handle_event("cancel_fork_edit", _params, socket),
    do: {:noreply, Composer.cancel_fork_edit(socket)}

  def handle_event("open_session_tree", params, socket) do
    filter =
      case params["filter"] do
        f when is_binary(f) and f != "" -> SessionTree.normalize_filter(f)
        _ -> socket.assigns.tree_filter
      end

    {:noreply,
     socket
     |> assign(tree_filter: filter, tree_error: nil)
     |> State.load_session_tree()
     |> push_event("open_panel", %{id: "session-tree-panel"})}
  end

  def handle_event("tree_filter", %{"filter" => filter}, socket) when is_binary(filter) do
    {:noreply,
     socket
     |> assign(:tree_filter, SessionTree.normalize_filter(filter))
     |> State.recompute_tree_view()}
  end

  def handle_event("tree_search", %{"query" => query}, socket) when is_binary(query) do
    {:noreply, socket |> assign(:tree_query, query) |> State.recompute_tree_view()}
  end

  def handle_event("tree_toggle_fold", %{"entry_id" => entry_id}, socket)
      when is_binary(entry_id) do
    folded = socket.assigns.tree_folded_ids

    next_folded =
      if MapSet.member?(folded, entry_id),
        do: MapSet.delete(folded, entry_id),
        else: MapSet.put(folded, entry_id)

    {:noreply, socket |> assign(:tree_folded_ids, next_folded) |> State.recompute_tree_view()}
  end

  def handle_event("tree_refresh", _params, socket),
    do: {:noreply, State.load_session_tree(socket)}

  def handle_event("tree_branch_at", %{"entry_id" => entry_id_str} = params, socket) do
    source_cid = Commands.normalize_cid(params["source_cid"] || socket.assigns.conversation_id)

    fork_at_entry(socket, source_cid, entry_id_str, params["request_id"],
      error_assign: :tree_error,
      invalid_message: "Invalid entry ID for fork.",
      close_tree?: true
    )
  end

  def handle_event("tree_edit_user_step", %{"entry_id" => entry_id_str} = params, socket) do
    source_cid = Commands.normalize_cid(params["source_cid"] || socket.assigns.conversation_id)
    socket = Composer.begin_fork_edit(socket, to_string(entry_id_str), source_cid)

    socket =
      if socket.assigns.fork_edit,
        do: push_event(socket, "close_panel", %{id: "session-tree-panel"}),
        else: socket

    {:noreply, socket}
  end

  def handle_event("complete_path", params, socket) do
    kind = params["kind"] || "path"
    prefix = if is_binary(params["prefix"]), do: params["prefix"], else: ""
    session = socket.assigns.session
    env_id = (session && Map.get(session, :env_id)) || socket.assigns.picker_env_id || "host"
    fallback_cwd = completion_fallback_cwd(kind, session, socket.assigns.picker_path)

    result =
      case kind do
        k when k in ["directory", "picker_directory"] ->
          PathCompletion.complete_directories(env_id, fallback_cwd, prefix)

        "workspace_file" ->
          PathCompletion.complete_session_files(socket.assigns.session_id, prefix)

        _ ->
          PathCompletion.complete_paths(env_id, fallback_cwd, prefix,
            shell?: params["shell"] == true
          )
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

  def handle_event("rename_session", %{"sid" => sid, "title" => title}, socket) do
    case socket.assigns.catalog.by_id[sid] do
      %{status: "ok", archived: false, root_conversation_id: cid} ->
        case HWeb.SessionRename.rename(sid, cid, title) do
          {:ok, %{session: session}} ->
            {:noreply,
             socket
             |> State.apply_session_to_catalog(session)
             |> assign(
               session: CatalogState.normalize_session(session),
               page_title: HWeb.PageTitle.session(session, socket.assigns.session_id),
               error_banner: nil
             )}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("rename_session", _params, socket), do: {:noreply, socket}

  def handle_event("triage_branch", %{"cid" => cid} = params, socket) do
    case Backend.triage_branch(socket.assigns.session_id, cid, BranchTriage.params(params)) do
      {:ok, %{session: updated}} ->
        {:noreply,
         socket
         |> assign(session: CatalogState.normalize_session(updated), error_banner: nil)
         |> State.apply_session_to_catalog(updated)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event("toggle_session_attention", _params, socket) do
    session = socket.assigns.session

    if is_nil(session) or session.status == "archived" do
      {:noreply, socket}
    else
      target = not CatalogState.marked_for_attention?(session)

      case Backend.triage_session(socket.assigns.session_id, %{"needs_attention" => target}) do
        {:ok, %{session: updated}} ->
          {:noreply,
           socket
           |> assign(session: updated, error_banner: nil)
           |> State.apply_session_to_catalog(updated)}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    end
  end

  def handle_event("archive_current_session", _params, socket) do
    case Backend.archive_session(socket.assigns.session_id, %{
           "archived" => true,
           "stop" => socket.assigns.run_active?
         }) do
      {:ok, _} ->
        {:noreply,
         socket
         |> State.unsubscribe_current()
         |> push_navigate(to: InboxFilter.inbox_path(socket.assigns.inbox_filter))}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event("unarchive_current_session", _params, socket) do
    case Backend.archive_session(socket.assigns.session_id, %{"archived" => false}) do
      {:ok, %{session: updated}} ->
        {:noreply,
         socket
         |> assign(session: updated, error_banner: nil)
         |> State.apply_session_to_catalog(updated)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event("open_fork_picker", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_fork_picker?, true)
     |> DirectoryPicker.init_directory_picker(socket.assigns.session)}
  end

  def handle_event("close_fork_picker", _params, socket),
    do: {:noreply, assign(socket, :show_fork_picker?, false)}

  def handle_event("picker_browse", %{"path" => path}, socket) when is_binary(path) do
    {:noreply, DirectoryPicker.browse_picker(socket, socket.assigns.picker_env_id, path)}
  end

  def handle_event("picker_parent", _params, socket) do
    case socket.assigns.picker_parent_path do
      nil ->
        {:noreply, socket}

      parent ->
        {:noreply, DirectoryPicker.browse_picker(socket, socket.assigns.picker_env_id, parent)}
    end
  end

  def handle_event("picker_go", %{"path" => path}, socket) when is_binary(path) do
    {:noreply,
     DirectoryPicker.browse_picker(socket, socket.assigns.picker_env_id, String.trim(path))}
  end

  def handle_event("picker_go", _params, socket), do: {:noreply, socket}

  def handle_event("fork_to_directory", params, socket),
    do: DirectoryPicker.fork_to_directory(socket, params)

  def handle_event("composer_change", %{"content" => content} = params, socket)
      when is_binary(content) do
    socket = assign(socket, :composer_text, content)

    socket =
      if params["_target"] == ["attachment"],
        do: assign(socket, :attachment_error, nil),
        else: socket

    {:noreply, socket}
  end

  def handle_event("remove_attachment", %{"ref" => ref}, socket) do
    {:noreply, socket |> Composer.remove_attachment(ref) |> assign(:attachment_error, nil)}
  end

  def handle_event("submit", params, socket) do
    raw_text = if is_binary(params["content"]), do: params["content"], else: ""
    text = non_empty(raw_text) || ""
    submit_mode = if params["mode"] == "steer", do: :steer, else: :follow_up

    cond do
      params["destination"] != Composer.composer_destination(socket.assigns) ->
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

  def handle_event("continue_run", params, socket) do
    {tag, next_socket} =
      Composer.send_submit(socket, %{"type" => "continue"}, params["request_id"],
        clear_composer?: false
      )

    {tag, State.sync_derived_assigns(next_socket)}
  end

  def handle_event("abort", params, socket) do
    execute_conversation_command(socket, "abort", %{}, params["request_id"])
  end

  def handle_event("abort_task", %{"task-id" => task_id_raw} = params, socket) do
    Commands.abort_specific_task(socket, task_id_raw, params["request_id"],
      clear_composer?: false
    )
  end

  def handle_event("abort_task", %{"task_id" => task_id_raw} = params, socket) do
    Commands.abort_specific_task(socket, task_id_raw, params["request_id"],
      clear_composer?: false
    )
  end

  def handle_event("approve_tool", params, socket) do
    task_id_raw = params["task-id"] || params["task_id"]
    decision = params["decision"]
    reason = non_empty(params["reason"])

    case {Commands.parse_pos_int(task_id_raw), decision} do
      {{:ok, task_id}, d} when d in ["allow", "deny"] ->
        args =
          %{"task_id" => task_id, "decision" => d}
          |> maybe_put("reason", reason)

        execute_conversation_command(socket, "approve_tool", args, params["request_id"])

      _ ->
        {:noreply, assign(socket, :error_banner, "Invalid tool approval parameters.")}
    end
  end

  def handle_event("configure_approval_policy", params, socket) do
    raw = params["approval_policy"] || params["policy"] || ""

    case AgentSettings.parse_approval_policy(raw) do
      {:ok, policy} ->
        execute_conversation_command(
          socket,
          "configure",
          %{"approval_policy" => policy},
          params["request_id"]
        )

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def handle_event("configure_budget", params, socket) do
    case AgentSettings.parse_or_clear_budget_params(params) do
      {:ok, budget} ->
        execute_conversation_command(
          socket,
          "configure",
          %{"budget" => budget},
          params["request_id"]
        )

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def handle_event("workspace_wait", params, socket) do
    args = Map.take(params, ["action", "task_id", "lease_id"])
    execute_conversation_command(socket, "workspace_wait", args, params["request_id"])
  end

  def handle_event("open_agent_settings", _params, socket) do
    agents =
      case socket.assigns.session do
        %{status: "archived"} -> nil
        %{env_id: env_id, cwd: cwd} -> AgentSettings.load_agents(env_id || "host", cwd)
        _ -> nil
      end

    codex_credits =
      case socket.assigns.session do
        %{status: "archived"} -> nil
        _ -> AgentSettings.load_codex_credits()
      end

    {:noreply,
     socket
     |> assign(
       agent_settings_tab: "agent",
       agents_file: agents,
       codex_credits: codex_credits,
       model_groups: Backend.list_models() |> Enum.group_by(& &1.provider)
     )
     |> State.sync_derived_assigns()
     |> push_event("open_panel", %{id: "agent-options"})}
  end

  def handle_event("toggle_codex_credits", %{"allow_credits" => raw}, socket)
      when raw in ["true", "false"] do
    case socket.assigns.session do
      %{status: "archived"} ->
        {:noreply, socket}

      _ ->
        case AgentSettings.toggle_codex_credits(socket.assigns.codex_credits, raw == "true") do
          {:ok, next} ->
            {:noreply,
             socket
             |> assign(
               codex_credits: next,
               model_groups: Backend.list_models() |> Enum.group_by(& &1.provider)
             )
             |> State.sync_derived_assigns()}

          {:error, next} ->
            {:noreply, assign(socket, :codex_credits, next)}
        end
    end
  end

  def handle_event("select_agent_settings_tab", %{"tab" => tab}, socket)
      when tab in ["agent", "policy", "budget", "agents"] do
    if tab != "agents" || socket.assigns.agents_file do
      {:noreply, assign(socket, :agent_settings_tab, tab)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_agent_instructions", %{"text" => text}, socket) when is_binary(text) do
    case socket.assigns.agents_file do
      nil -> {:noreply, socket}
      file -> {:noreply, assign(socket, :agents_file, %{file | text: text})}
    end
  end

  def handle_event("save_agent_instructions", %{"text" => text}, socket) when is_binary(text) do
    case {socket.assigns.agents_file, socket.assigns.session} do
      {agents_file, %{status: status} = session}
      when not is_nil(agents_file) and status != "archived" ->
        {_, file} =
          AgentSettings.save_agents(agents_file, session.env_id || "host", session.cwd, text)

        {:noreply, assign(socket, :agents_file, file)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("select_provider", %{"provider" => provider}, socket)
      when is_binary(provider) do
    if is_map_key(socket.assigns.model_groups, provider) do
      {:noreply, socket |> assign(:provider_filter, provider) |> State.sync_derived_assigns()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("configure", params, socket) do
    groups = socket.assigns.model_groups
    current = socket.assigns.agent["model"]
    provider = socket.assigns.provider_filter || AgentSettings.model_provider(groups, current)
    models = groups[provider] || []
    thinking_levels = socket.assigns.thinking_levels

    args =
      case params["_target"] do
        ["model"] -> Map.take(params, ["model"])
        ["thinking"] -> Map.take(params, ["thinking"])
        nil -> Map.take(params, ["model", "thinking"])
        _ -> %{}
      end
      |> Map.reject(fn
        {"model", id} ->
          id == current or not Enum.any?(models, &(&1.id == id))

        {"thinking", level} ->
          level == socket.assigns.agent["thinking"] or level not in thinking_levels
      end)

    if map_size(args) == 0 do
      {:noreply, socket}
    else
      execute_conversation_command(socket, "configure", args, params["request_id"])
    end
  end

  def handle_event("edit_entry", %{"entry_id" => entry_id}, socket) when is_binary(entry_id) do
    {:noreply, Composer.begin_fork_edit(socket, entry_id, socket.assigns.conversation_id)}
  end

  def handle_event("fork_entry", %{"entry_id" => entry_id_str} = params, socket) do
    fork_at_entry(socket, socket.assigns.conversation_id, entry_id_str, params["request_id"],
      error_assign: :error_banner,
      invalid_message: "Invalid entry ID for fork",
      close_tree?: false
    )
  end

  def handle_event("inspect_tool", params, socket) do
    %{session_id: sid, conversation_id: cid, ephemeral_live: live} = socket.assigns
    inspection = Activity.inspect_tool(params, live, &State.fetch_transcript_entry(sid, cid, &1))

    {:noreply,
     socket
     |> assign(:tool_inspection, inspection)
     |> push_event("open_panel", %{id: "tool-inspection"})}
  end

  def handle_event("load_earlier", _params, socket), do: {:noreply, State.load_earlier(socket)}

  defp dispatch_composer_submit(socket, raw_text, text, submit_mode, request_id) do
    case SlashCommands.parse_input(raw_text) do
      {:command, cmd, arg} when submit_mode != :steer ->
        {tag, next_socket} = Commands.execute_slash_command(socket, cmd, arg, request_id)
        {tag, State.sync_derived_assigns(next_socket)}

      {:unknown_command, cmd} when submit_mode != :steer ->
        {:noreply,
         assign(socket,
           error_banner: "Unknown command #{cmd} · type / for commands",
           info_banner: nil,
           composer_text: raw_text
         )}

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

  defp switch_conversation(%{assigns: %{conversation_id: cid}} = socket, cid),
    do: State.recompute_catalog_assigns(socket)

  defp switch_conversation(socket, cid) do
    sid = socket.assigns.session_id

    socket
    |> State.unsubscribe_current()
    |> Composer.reset_composer()
    |> assign(
      conversation_id: cid,
      provider_filter: nil,
      info_banner: nil,
      extension_status: nil,
      running_context: %{},
      has_visible_message?: false,
      show_running_context_override: nil,
      fork_edit: nil
    )
    |> State.recompute_tree_view()
    |> State.recompute_catalog_assigns()
    |> State.load_conversation(sid, cid)
  end

  defp execute_conversation_command(socket, command, args, request_id) do
    envelope = Commands.build_envelope(socket, command, args, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} -> {:noreply, assign(socket, :error_banner, nil)}
      {:error, reason} -> {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp fork_at_entry(socket, source_cid, entry_id_str, request_id, opts) do
    error_assign = Keyword.fetch!(opts, :error_assign)
    invalid_message = Keyword.fetch!(opts, :invalid_message)
    close_tree? = Keyword.get(opts, :close_tree?, false)

    case Integer.parse(to_string(entry_id_str)) do
      {entry_id, ""} when entry_id > 0 ->
        envelope =
          Commands.build_envelope_for(
            source_cid,
            "fork",
            %{"at_entry_id" => entry_id},
            request_id
          )

        case Backend.execute_command(socket.assigns.session_id, envelope) do
          {:ok, receipt} ->
            new_cid = to_string(Map.get(receipt, :conversation_id) || "")
            socket = State.refresh_detail(socket)

            socket =
              if close_tree?,
                do: push_event(socket, "close_panel", %{id: "session-tree-panel"}),
                else: socket

            if new_cid != "" do
              {:noreply,
               push_patch(socket,
                 to:
                   InboxFilter.session_path(
                     socket.assigns.session_id,
                     socket.assigns.inbox_filter,
                     socket.assigns.from_inbox?,
                     new_cid
                   )
               )}
            else
              {:noreply, socket}
            end

          {:error, reason} ->
            {:noreply, assign(socket, error_assign, State.format_error(reason))}
        end

      _ ->
        {:noreply, assign(socket, error_assign, invalid_message)}
    end
  end

  defp completion_fallback_cwd(kind, session, picker_path) do
    cond do
      kind == "picker_directory" and is_binary(picker_path) and
          String.starts_with?(picker_path, "/") ->
        picker_path

      (session && Map.get(session, :cwd_exists, true)) and is_binary(session.cwd) and
          String.starts_with?(session.cwd, "/") ->
        session.cwd

      is_binary(picker_path) and String.starts_with?(picker_path, "/") ->
        picker_path

      true ->
        "/"
    end
  end

  defp url_conversation_id(%{assigns: %{live_action: :conversation}}, params),
    do: Commands.normalize_cid(params["conversation_id"])

  defp url_conversation_id(_socket, _params), do: nil

  defp toggle_running_context_js do
    JS.toggle_attribute({"hidden", ""}, to: "#running-context-pane")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#app-bar-title-toggle")
  end

  defp profile(session, cwd_missing?, groups, provider_filter, agent) do
    AgentSettings.profile(
      session,
      AgentSettings.cwd_status(cwd_missing?),
      groups,
      provider_filter,
      agent
    )
  end

  defp running_context_markdown(%{running_context_md: md}), do: md

  defp show_running_context_in_chat?(%{show_running_context_pane?: show?}), do: show?

  defp session_tags(%{session_tags: tags}), do: tags

  defp session_title(session, sid), do: PageTitle.session(session, sid)

  defp conversation_review_path(assigns, file) do
    InboxFilter.session_path(
      assigns.session_id,
      assigns.inbox_filter,
      assigns.from_inbox?,
      assigns.conversation_id,
      file
    )
  end

  defp non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
