defmodule HWeb.SessionLive do
  @moduledoc """
  LiveView orchestrator for a running or resumed `H` session and conversation branch.

  Owns LiveView socket lifecycle and UI event routing (`mount/3`, `handle_params/3`,
  `terminate/2`, `handle_info/2`, `handle_event/3`), delegating stream/catalog
  state management to `HWeb.SessionLive.State`, slash/shell command dispatch to
  `HWeb.SessionLive.Commands`, composer uploads and fork-edit flows to
  `HWeb.SessionLive.Composer`, directory recovery to
  `HWeb.SessionLive.DirectoryPicker`, and stateless view rendering to cohesive
  `HWeb.SessionLive.*Components` modules.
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
    PageTitle,
    PathCompletion,
    ReviewPath,
    SessionRename,
    SessionTree,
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

  alias HWeb.SessionLive.Workbench, as: SessionWorkbench

  @doc false
  def mount_embedded(%{"session_id" => session_id} = session, socket) do
    cid = Commands.normalize_cid(session["conversation_id"])
    pane_id = State.non_empty(session["pane_id"]) || "chat:" <> session_id
    dom_prefix = "emb-" <> dom_safe_id(pane_id) <> "-"

    socket =
      init_session_socket(socket, %{
        session_id: session_id,
        url_cid: cid,
        cid: cid,
        params: %{},
        embedded_pane?: true,
        embedded_pane_id: pane_id,
        dom_prefix: dom_prefix
      })

    {:ok, socket}
  end

  @impl true
  def mount(%{"session_id" => session_id} = params, _session, socket) do
    url_cid = url_conversation_id(socket, params)
    cid = url_cid || "1"

    socket =
      init_session_socket(socket, %{
        session_id: session_id,
        url_cid: url_cid,
        cid: cid,
        params: params,
        embedded_pane?: false,
        embedded_pane_id: nil,
        dom_prefix: ""
      })

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"session_id" => sid} = params, _uri, socket) do
    url_cid = url_conversation_id(socket, params)
    previous_sid = socket.assigns.session_id
    previous_url_cid = socket.assigns.url_conversation_id
    previous_review_file = socket.assigns.review_file
    previous_inbox_ctx = {socket.assigns.from_inbox?, socket.assigns.inbox_filter}
    from_inbox? = params["from"] == "inbox"
    inbox_filter = InboxFilter.from_params(params)
    next_review_file = if(ReviewPath.valid?(params["file"]), do: params["file"])

    socket =
      assign(socket,
        from_inbox?: from_inbox?,
        inbox_filter: inbox_filter,
        url_conversation_id: url_cid,
        review_file: next_review_file
      )

    socket =
      cond do
        sid != previous_sid ->
          State.reset_for_session_switch(socket, sid, url_cid)

        url_cid == previous_url_cid ->
          # Query-only patches and catalog updates must not retarget an open transcript.
          socket = State.recompute_catalog_assigns(socket)

          if {from_inbox?, inbox_filter} != previous_inbox_ctx do
            State.restream_entries(socket)
          else
            socket
          end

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

    prev_for_sync = if sid != previous_sid, do: nil, else: previous_review_file

    {:noreply, SessionWorkbench.sync_url_review_file(socket, prev_for_sync, next_review_file)}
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

  @impl true
  def handle_info({:commit_frame, _seq, json}, socket) do
    {:noreply, State.apply_commit_frame(socket, json)}
  end

  @impl true
  def handle_info({:ephemeral_frame, json}, socket) do
    {:noreply, State.apply_ephemeral_frame(socket, json)}
  end

  @impl true
  def handle_info({:workbench_open_file, payload}, socket) do
    SessionWorkbench.open_file_from_browser(socket, payload)
  end

  @impl true
  def handle_info({:workbench_open_session_pane, payload}, socket) do
    SessionWorkbench.open_session_pane(socket, payload)
  end

  @impl true
  def handle_info({:workbench_update_chat_pane, pane_id, sid, cid}, socket) do
    SessionWorkbench.update_chat_pane_branch(socket, pane_id, sid, cid)
  end

  @impl true
  def handle_info({:workbench_close_pane, pane_id}, socket) when is_binary(pane_id) do
    SessionWorkbench.handle_event("wb_close_pane", %{"pane_id" => pane_id}, socket)
  end

  @impl true
  def handle_info({:workspace_persist_error, reason}, socket) do
    {:noreply, assign(socket, :error_banner, State.format_error(reason))}
  end

  @impl true
  def handle_event("toggle_running_context", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_running_context_override, not socket.assigns.show_running_context_pane?)
     |> State.sync_derived_assigns()}
  end

  @impl true
  def handle_event("toggle_folder_subsessions", _params, socket) do
    %FolderNav{} = folder_nav = socket.assigns.folder_nav

    next_nav = %FolderNav{
      folder_nav
      | show_subsessions?: not folder_nav.show_subsessions?
    }

    {:noreply,
     socket
     |> assign(:folder_nav, next_nav)
     |> State.recompute_catalog_assigns()}
  end

  @impl true
  def handle_event("new_session", _params, socket), do: Commands.new_session(socket, :keep_draft)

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
  def handle_event(event, _params, socket)
      when event in ["add_session_tags", "remove_session_tag"],
      do: {:noreply, socket}

  @impl true
  def handle_event("dismiss_error", _params, socket),
    do: {:noreply, assign(socket, :error_banner, nil)}

  @impl true
  def handle_event("dismiss_info", _params, socket),
    do: {:noreply, assign(socket, :info_banner, nil)}

  @impl true
  def handle_event("cancel_fork_edit", _params, socket),
    do: {:noreply, Composer.cancel_fork_edit(socket)}

  @impl true
  def handle_event("close_embedded_panel", _params, socket),
    do: {:noreply, assign(socket, :embedded_panel, nil)}

  @impl true
  def handle_event("open_session_tree", params, socket) do
    %TreeState{} = tree = socket.assigns.tree

    filter =
      case params["filter"] do
        f when is_binary(f) and f != "" -> SessionTree.normalize_filter(f)
        _ -> tree.filter
      end

    socket =
      socket
      |> assign(:tree, %TreeState{tree | filter: filter, error: nil})
      |> State.load_session_tree()
      |> open_utility_pane("session_tree", "tab")

    {:noreply, socket}
  end

  @impl true
  def handle_event("tree_filter", %{"filter" => filter}, socket) when is_binary(filter) do
    %TreeState{} = tree = socket.assigns.tree

    {:noreply,
     socket
     |> assign(:tree, %TreeState{tree | filter: SessionTree.normalize_filter(filter)})
     |> State.recompute_tree_view()}
  end

  @impl true
  def handle_event("tree_search", %{"query" => query}, socket) when is_binary(query) do
    %TreeState{} = tree = socket.assigns.tree

    {:noreply,
     socket
     |> assign(:tree, %TreeState{tree | query: query})
     |> State.recompute_tree_view()}
  end

  @impl true
  def handle_event("tree_toggle_fold", %{"entry_id" => entry_id}, socket)
      when is_binary(entry_id) do
    %TreeState{} = tree = socket.assigns.tree
    folded = tree.folded_ids

    next_folded =
      if MapSet.member?(folded, entry_id),
        do: MapSet.delete(folded, entry_id),
        else: MapSet.put(folded, entry_id)

    {:noreply,
     socket
     |> assign(:tree, %TreeState{tree | folded_ids: next_folded})
     |> State.recompute_tree_view()}
  end

  @impl true
  def handle_event("tree_refresh", _params, socket),
    do: {:noreply, State.load_session_tree(socket)}

  @impl true
  def handle_event("tree_branch_at", %{"entry_id" => entry_id_str} = params, socket) do
    source_cid = Commands.normalize_cid(params["source_cid"] || socket.assigns.conversation_id)

    fork_at_entry(socket, source_cid, entry_id_str, params["request_id"],
      error_target: :tree,
      invalid_message: "Invalid entry ID for fork.",
      close_tree?: true
    )
  end

  @impl true
  def handle_event("tree_edit_user_step", %{"entry_id" => entry_id_str} = params, socket) do
    source_cid = Commands.normalize_cid(params["source_cid"] || socket.assigns.conversation_id)
    socket = Composer.begin_fork_edit(socket, to_string(entry_id_str), source_cid)

    socket =
      if socket.assigns.fork_edit,
        do: return_to_chat_from_tree(socket),
        else: socket

    {:noreply, socket}
  end

  @impl true
  def handle_event("complete_path", params, socket) do
    kind = params["kind"] || "path"
    prefix = if is_binary(params["prefix"]), do: params["prefix"], else: ""
    session = socket.assigns.session
    picker = socket.assigns.picker
    env_id = if(session, do: session.env_id) || picker.env_id || "host"
    fallback_cwd = completion_fallback_cwd(kind, session, picker.path)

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
       target_id: params["target_id"] || socket.assigns.dom_prefix <> "prompt-input",
       kind: kind,
       prefix: prefix,
       items: items
     })}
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
             |> assign(
               session: normalized,
               page_title: PageTitle.session(normalized, socket.assigns.session_id),
               error_banner: nil
             )
             |> State.apply_session_to_catalog(normalized)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("rename_session", _params, socket), do: {:noreply, socket}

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
  def handle_event("toggle_session_attention", _params, socket) do
    session = socket.assigns.session

    if is_nil(session) or session.status == "archived" do
      {:noreply, socket}
    else
      target = not CatalogState.marked_for_attention?(session)

      case Backend.triage_session(socket.assigns.session_id, %{"needs_attention" => target}) do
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
  end

  @impl true
  def handle_event("archive_current_session", _params, socket) do
    case Backend.archive_session(socket.assigns.session_id, %{
           "archived" => true,
           "stop" => socket.assigns.run_active?
         }) do
      {:ok, _} ->
        if socket.assigns.embedded_pane? do
          if is_pid(socket.parent_pid) do
            send(socket.parent_pid, {:workbench_close_pane, socket.assigns.embedded_pane_id})
          end

          {:noreply, State.unsubscribe_current(socket)}
        else
          {:noreply,
           socket
           |> State.unsubscribe_current()
           |> push_navigate(to: InboxFilter.inbox_path(socket.assigns.inbox_filter))}
        end

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  @impl true
  def handle_event("unarchive_current_session", _params, socket) do
    case Backend.archive_session(socket.assigns.session_id, %{"archived" => false}) do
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
  def handle_event("open_fork_picker", _params, socket) do
    {:noreply, DirectoryPicker.open_fork_picker(socket)}
  end

  @impl true
  def handle_event("close_fork_picker", _params, socket) do
    {:noreply, DirectoryPicker.close_fork_picker(socket)}
  end

  @impl true
  def handle_event("picker_browse", %{"path" => path}, socket) when is_binary(path) do
    {:noreply, DirectoryPicker.browse_picker(socket, socket.assigns.picker.env_id, path)}
  end

  @impl true
  def handle_event("picker_parent", _params, socket) do
    case socket.assigns.picker.parent_path do
      nil ->
        {:noreply, socket}

      parent ->
        {:noreply, DirectoryPicker.browse_picker(socket, socket.assigns.picker.env_id, parent)}
    end
  end

  @impl true
  def handle_event("picker_go", %{"path" => path}, socket) when is_binary(path) do
    {:noreply,
     DirectoryPicker.browse_picker(socket, socket.assigns.picker.env_id, String.trim(path))}
  end

  @impl true
  def handle_event("picker_go", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("fork_to_directory", params, socket),
    do: DirectoryPicker.fork_to_directory(socket, params)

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
      {:noreply,
       assign(
         socket,
         :error_banner,
         "Harness can only be changed before the first message in a new session."
       )}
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
  def handle_event("abort_task", %{"task-id" => task_id_raw} = params, socket) do
    Commands.abort_specific_task(socket, task_id_raw, params["request_id"],
      clear_composer?: false
    )
  end

  @impl true
  def handle_event("abort_task", %{"task_id" => task_id_raw} = params, socket) do
    Commands.abort_specific_task(socket, task_id_raw, params["request_id"],
      clear_composer?: false
    )
  end

  @impl true
  def handle_event("approve_tool", params, socket) do
    task_id_raw = params["task-id"] || params["task_id"]
    decision = params["decision"]
    reason = State.non_empty(params["reason"])

    case {Commands.parse_pos_int(task_id_raw), decision} do
      {{:ok, task_id}, d} when d in ["allow", "deny"] ->
        args =
          State.maybe_put(%{"task_id" => task_id, "decision" => d}, "reason", reason)

        execute_conversation_command(socket, "approve_tool", args, params["request_id"])

      _ ->
        {:noreply, assign(socket, :error_banner, "Invalid tool approval parameters.")}
    end
  end

  @impl true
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

  @impl true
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

  @impl true
  def handle_event("workspace_wait", params, socket) do
    args = Map.take(params, ["action", "task_id", "lease_id"])
    execute_conversation_command(socket, "workspace_wait", args, params["request_id"])
  end

  @impl true
  def handle_event("open_agent_settings", _params, socket) do
    socket =
      socket
      |> State.hydrate_agent_modal(tab: "agent")
      |> open_utility_pane("agent_settings", "tab")

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_codex_credits", %{"allow_credits" => raw}, socket)
      when raw in ["true", "false"] do
    case socket.assigns.session do
      %{status: "archived"} ->
        {:noreply, socket}

      _ ->
        %AgentModal{} = modal = socket.assigns.agent_modal

        case AgentSettings.toggle_codex_credits(modal.codex_credits, raw == "true") do
          {:ok, next} ->
            {:noreply,
             socket
             |> assign(:agent_modal, %AgentModal{modal | codex_credits: next})
             |> State.assign_model_groups(Backend.list_models())
             |> State.sync_derived_assigns()}

          {:error, next} ->
            {:noreply, assign(socket, :agent_modal, %AgentModal{modal | codex_credits: next})}
        end
    end
  end

  @impl true
  def handle_event("select_agent_settings_tab", %{"tab" => tab}, socket)
      when tab in ["agent", "policy", "budget", "agents"] do
    %AgentModal{} = modal = socket.assigns.agent_modal

    if tab != "agents" or not is_nil(modal.agents_file) do
      {:noreply, assign(socket, :agent_modal, %AgentModal{modal | tab: tab})}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("edit_agent_instructions", %{"text" => text}, socket) when is_binary(text) do
    %AgentModal{} = modal = socket.assigns.agent_modal

    case modal.agents_file do
      nil ->
        {:noreply, socket}

      file ->
        {:noreply,
         assign(socket, :agent_modal, %AgentModal{modal | agents_file: %{file | text: text}})}
    end
  end

  @impl true
  def handle_event("save_agent_instructions", %{"text" => text}, socket) when is_binary(text) do
    %AgentModal{} = modal = socket.assigns.agent_modal

    case {modal.agents_file, socket.assigns.session} do
      {agents_file, %{status: status} = session}
      when not is_nil(agents_file) and status != "archived" ->
        {_, file} =
          AgentSettings.save_agents(agents_file, session.env_id || "host", session.cwd, text)

        {:noreply, assign(socket, :agent_modal, %AgentModal{modal | agents_file: file})}

      _ ->
        {:noreply, socket}
    end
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
    groups = socket.assigns.model_groups
    current = socket.assigns.agent["model"]

    provider =
      socket.assigns.agent_modal.provider_filter || AgentSettings.model_provider(groups, current)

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

  @impl true
  def handle_event("edit_entry", %{"entry_id" => entry_id}, socket) when is_binary(entry_id) do
    {:noreply, Composer.begin_fork_edit(socket, entry_id, socket.assigns.conversation_id)}
  end

  @impl true
  def handle_event("fork_entry", %{"entry_id" => entry_id_str} = params, socket) do
    fork_at_entry(socket, socket.assigns.conversation_id, entry_id_str, params["request_id"],
      error_target: :banner,
      invalid_message: "Invalid entry ID for fork",
      close_tree?: false
    )
  end

  @impl true
  def handle_event("inspect_tool", params, socket) do
    %{session_id: sid, conversation_id: cid, ephemeral_live: live} = socket.assigns
    inspection = Activity.inspect_tool(params, live, &State.fetch_transcript_entry(sid, cid, &1))
    title = if inspection, do: inspection.name, else: "Tool call"

    socket =
      socket
      |> assign(:tool_inspection, inspection)
      |> open_utility_pane("tool_inspection", "right", title)

    {:noreply, socket}
  end

  @impl true
  def handle_event("load_earlier", _params, socket), do: {:noreply, State.load_earlier(socket)}

  @impl true
  def handle_event("wb_" <> _ = event, params, socket) do
    SessionWorkbench.handle_event(event, params, socket)
  end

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

  defp execute_conversation_command(socket, command, args, request_id) do
    envelope = Commands.build_envelope(socket, command, args, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} -> {:noreply, assign(socket, :error_banner, nil)}
      {:error, reason} -> {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp fork_at_entry(socket, source_cid, entry_id_str, request_id, opts) do
    error_target = Keyword.fetch!(opts, :error_target)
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
                do: return_to_chat_from_tree(socket),
                else: socket

            if new_cid != "" do
              {:noreply, Commands.navigate_or_switch_conversation(socket, new_cid)}
            else
              {:noreply, socket}
            end

          {:error, reason} ->
            {:noreply, assign_fork_error(socket, error_target, State.format_error(reason))}
        end

      _ ->
        {:noreply, assign_fork_error(socket, error_target, invalid_message)}
    end
  end

  defp assign_fork_error(socket, :tree, message) do
    %TreeState{} = tree = socket.assigns.tree
    assign(socket, :tree, %TreeState{tree | error: message})
  end

  defp assign_fork_error(socket, :banner, message) do
    assign(socket, :error_banner, message)
  end

  defp completion_fallback_cwd(kind, session, picker_path) do
    cond do
      kind == "picker_directory" and is_binary(picker_path) and
          String.starts_with?(picker_path, "/") ->
        picker_path

      not is_nil(session) and session.cwd_exists and is_binary(session.cwd) and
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

  defp init_session_socket(socket, cfg) do
    %{
      session_id: session_id,
      url_cid: url_cid,
      cid: cid,
      params: params,
      embedded_pane?: embedded_pane?,
      embedded_pane_id: embedded_pane_id,
      dom_prefix: dom_prefix
    } = cfg

    models = if connected?(socket), do: Backend.list_models(), else: []

    presets =
      if embedded_pane?,
        do: %{default_preset_id: "default", presets: []},
        else: SessionWorkbench.load_presets()

    ext_panes = if embedded_pane?, do: [], else: Extensions.panes()

    socket
    |> assign(
      embedded_pane?: embedded_pane?,
      embedded_pane_id: embedded_pane_id,
      embedded_panel: nil,
      dom_prefix: dom_prefix,
      session_id: session_id,
      conversation_id: cid,
      url_conversation_id: url_cid,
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
      pane_titles: %{},
      artifacts: %{},
      workspace_presets: presets,
      extension_panes: ext_panes,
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
    |> stream_configure(:entries, dom_id: &"#{dom_prefix}entry-#{&1["id"]}")
    |> State.load_catalog()
    |> State.load_initial(session_id, url_cid)
  end

  defp open_utility_pane(socket, kind, position, title \\ nil)

  defp open_utility_pane(%{assigns: %{embedded_pane?: true}} = socket, kind, _position, _title) do
    assign(socket, :embedded_panel, kind)
  end

  defp open_utility_pane(socket, kind, position, title) do
    args =
      %{"kind" => kind, "position" => position}
      |> State.maybe_put("title", State.non_empty(title))

    SessionWorkbench.open_or_activate_pane(socket, args)
  end

  defp return_to_chat_from_tree(%{assigns: %{embedded_pane?: true}} = socket) do
    assign(socket, :embedded_panel, nil)
  end

  defp return_to_chat_from_tree(socket) do
    SessionWorkbench.focus_primary_chat(socket)
  end

  defp dom_safe_id(id) when is_binary(id) do
    String.replace(id, ~r/[^a-zA-Z0-9_-]/, "-")
  end
end
