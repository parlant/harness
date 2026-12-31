defmodule HWeb.SessionLive do
  @moduledoc """
  LiveView orchestrator for a running or resumed `H` session and conversation branch.

  Owns LiveView socket lifecycle and UI event routing (`mount/3`, `handle_params/3`,
  `terminate/2`, `handle_info/2`, `handle_event/3`), delegating stream/catalog
  state management to `HWeb.SessionLive.State`, shared session/composer events to
  `HWeb.SessionLive.Events`, slash/shell command dispatch to
  `HWeb.SessionLive.Commands`, composer uploads and fork-edit flows to
  `HWeb.SessionLive.Composer`, directory recovery to
  `HWeb.SessionLive.DirectoryPicker`, dynamic workbench layout mutations to
  `HWeb.SessionLive.Workbench`, and stateless view rendering to cohesive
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
    Backend,
    CatalogState,
    DynamicWorkbench,
    InboxFilter,
    ReviewPath,
    SessionTree
  }

  alias HWeb.SessionLive.{
    Commands,
    Composer,
    DirectoryPicker,
    Events,
    State,
    TreeState
  }

  alias HWeb.SessionLive.Workbench, as: SessionWorkbench

  @doc false
  def mount_embedded(%{"session_id" => session_id} = session, socket) do
    cid = Commands.normalize_cid(session["conversation_id"])
    pane_id = State.non_empty(session["pane_id"]) || "chat:" <> session_id
    dom_prefix = "emb-" <> DynamicWorkbench.dom_safe_id(pane_id) <> "-"

    socket =
      State.init_socket(socket, %{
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
      State.init_socket(socket, %{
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

    initial_entry? = not socket.assigns.params_handled? or sid != previous_sid
    prev_for_sync = if sid != previous_sid, do: nil, else: previous_review_file

    socket =
      socket
      |> assign(:params_handled?, true)
      |> SessionWorkbench.sync_url_review_file(prev_for_sync, next_review_file)
      |> maybe_focus_chat_for_params(initial_entry?, previous_review_file, next_review_file)

    {:noreply, socket}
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
  def handle_event("tree_switch_conversation", %{"cid" => raw_cid}, socket) do
    target_cid = Commands.normalize_cid(raw_cid)

    socket =
      socket
      |> return_to_chat_from_tree()
      |> Commands.navigate_or_switch_conversation(target_cid)

    {:noreply, socket}
  end

  @impl true
  def handle_event("open_embedded_session", %{"sid" => sid} = params, socket)
      when is_binary(sid) and sid != "" do
    cid = Commands.normalize_cid(params["cid"])

    if socket.assigns.embedded_pane? do
      SessionWorkbench.notify_parent_open_session(socket, %{
        session_id: sid,
        conversation_id: cid,
        position: "tab"
      })

      {:noreply, socket}
    else
      SessionWorkbench.open_session_pane(socket, %{
        "session_id" => sid,
        "conversation_id" => cid,
        "position" => "tab"
      })
    end
  end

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
          SessionWorkbench.notify_parent_close_pane(socket, socket.assigns.embedded_pane_id)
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
  def handle_event("open_fork_picker", _params, socket),
    do: {:noreply, DirectoryPicker.open_fork_picker(socket)}

  @impl true
  def handle_event("close_fork_picker", _params, socket),
    do: {:noreply, DirectoryPicker.close_fork_picker(socket)}

  @impl true
  def handle_event("picker_browse", %{"path" => path}, socket) when is_binary(path),
    do: {:noreply, DirectoryPicker.browse_picker(socket, socket.assigns.picker.env_id, path)}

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
  def handle_event("open_agent_settings", _params, socket) do
    socket =
      socket
      |> State.hydrate_agent_modal(tab: "agent")
      |> open_utility_pane("agent_settings", "tab")

    {:noreply, socket}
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
  def handle_event("wb_" <> _ = event, params, socket) do
    SessionWorkbench.handle_event(event, params, socket)
  end

  @impl true
  def handle_event(event, params, socket) do
    Events.handle_event(event, params, socket)
  end

  # Private helpers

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

  defp url_conversation_id(%{assigns: %{live_action: :conversation}}, params),
    do: Commands.normalize_cid(params["conversation_id"])

  defp url_conversation_id(_socket, _params), do: nil

  defp open_utility_pane(socket, kind, position, title \\ nil)

  defp open_utility_pane(%{assigns: %{embedded_pane?: true}} = socket, kind, _position, _title) do
    assign(socket, :embedded_panel, kind)
  end

  defp open_utility_pane(socket, kind, position, title) do
    args =
      State.maybe_put(
        %{"kind" => kind, "position" => position},
        "title",
        State.non_empty(title)
      )

    SessionWorkbench.open_or_activate_pane(socket, args)
  end

  defp return_to_chat_from_tree(%{assigns: %{embedded_pane?: true}} = socket) do
    assign(socket, :embedded_panel, nil)
  end

  defp return_to_chat_from_tree(socket) do
    SessionWorkbench.focus_primary_chat(socket)
  end

  defp maybe_focus_chat_for_params(socket, _initial_entry?, _prev_review, next_review)
       when is_binary(next_review),
       do: socket

  defp maybe_focus_chat_for_params(socket, true, _prev_review, nil),
    do: SessionWorkbench.focus_primary_chat_on_entry(socket)

  defp maybe_focus_chat_for_params(socket, false, prev_review, nil)
       when is_binary(prev_review),
       do: socket

  defp maybe_focus_chat_for_params(socket, false, nil, nil),
    do: SessionWorkbench.focus_primary_chat(socket)
end
