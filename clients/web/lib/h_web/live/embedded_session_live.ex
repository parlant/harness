defmodule HWeb.EmbeddedSessionLive do
  @moduledoc """
  Peer chat pane LiveView (`live_render/3`) hosting a session and conversation
  branch inside any dynamic workbench `"chat"` pane.

  Every chat pane in `HWeb.WorkbenchLive` (`0..N`) is a uniform peer instance of
  `HWeb.EmbeddedSessionLive` with its own isolated process, conversation stream
  subscription, `@streams.entries`, composer draft, and file upload channel —
  eliminating any special `"primary"` vs `"secondary"` chat pane mode or DOM
  swap on focus transitions.
  """

  use HWeb, :live_view

  import HWeb.SessionLive.{
    ChromeComponents,
    ComposerComponents,
    DialogComponents,
    TranscriptComponents
  }

  alias HWeb.{
    Activity,
    Backend,
    CatalogState,
    InboxFilter
  }

  alias HWeb.SessionLive.{
    Commands,
    Composer,
    DirectoryPicker,
    Events,
    State
  }

  alias HWeb.SessionLive.Workbench, as: SessionWorkbench

  @impl true
  def mount(:not_mounted_at_router, %{"session_id" => session_id} = session, socket) do
    cid = Commands.normalize_cid(session["conversation_id"])
    pane_id = State.non_empty(session["pane_id"]) || "chat:" <> session_id
    dom_prefix = SessionWorkbench.chat_dom_prefix(pane_id)

    inbox_params =
      case session["inbox_params"] do
        map when is_map(map) -> map
        _ -> %{}
      end
      |> State.maybe_put("from", if(session["from_inbox"] == true, do: "inbox"))

    SessionWorkbench.subscribe_embedded_chat(socket, pane_id)

    socket =
      State.init_socket(socket, %{
        session_id: session_id,
        url_cid: cid,
        cid: cid,
        params: inbox_params,
        embedded_pane?: true,
        embedded_pane_id: pane_id,
        dom_prefix: dom_prefix,
        host_chat_transcript?: true
      })

    {:ok, socket}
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
  def handle_info(
        {:embedded_chat_target, pane_id, target_sid, target_cid, from_inbox?, inbox_filter},
        socket
      ) do
    {:noreply,
     SessionWorkbench.sync_embedded_chat_target(
       socket,
       pane_id,
       target_sid,
       target_cid,
       from_inbox?,
       inbox_filter
     )}
  end

  @impl true
  def handle_info({:embedded_chat_target, pane_id, target_sid, target_cid}, socket) do
    {:noreply,
     SessionWorkbench.sync_embedded_chat_target(socket, pane_id, target_sid, target_cid)}
  end

  @impl true
  def handle_info({:begin_fork_edit_from_tree, entry_id_str, source_cid}, socket) do
    {:noreply, Composer.begin_fork_edit(socket, entry_id_str, source_cid)}
  end

  @impl true
  def handle_event("close_embedded_panel", _params, socket),
    do: {:noreply, assign(socket, :embedded_panel, nil)}

  @impl true
  def handle_event("open_embedded_session", %{"sid" => sid} = params, socket)
      when is_binary(sid) and sid != "" do
    cid = Commands.normalize_cid(params["cid"])

    SessionWorkbench.notify_parent_open_session(socket, %{
      session_id: sid,
      conversation_id: cid,
      position: "tab"
    })

    {:noreply, socket}
  end

  @impl true
  def handle_event("open_agent_settings", _params, socket) do
    pane_id = socket.assigns.embedded_pane_id
    sid = socket.assigns.session_id
    cid = socket.assigns.conversation_id

    socket =
      if SessionWorkbench.notify_parent_utility_action(
           socket,
           {:workbench_open_utility, pane_id, sid, cid, :agent_settings, %{tab: "agent"}}
         ) do
        socket
      else
        socket
        |> State.hydrate_agent_modal(tab: "agent")
        |> assign(:embedded_panel, "agent_settings")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("inspect_tool", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  @impl true
  def handle_event("inspect_tool", params, socket) do
    %{session_id: sid, conversation_id: cid, ephemeral_live: live} = socket.assigns
    inspection = Activity.inspect_tool(params, live, &State.fetch_transcript_entry(sid, cid, &1))
    title = if inspection, do: inspection.name, else: "Tool call"
    pane_id = socket.assigns.embedded_pane_id

    socket =
      if SessionWorkbench.notify_parent_utility_action(
           socket,
           {:workbench_open_utility, pane_id, sid, cid, :tool_inspection,
            %{inspection: inspection, title: title}}
         ) do
        socket
      else
        socket
        |> assign(:tool_inspection, inspection)
        |> assign(:embedded_panel, "tool_inspection")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("fork_entry", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  @impl true
  def handle_event("fork_entry", %{"entry_id" => entry_id_str} = params, socket) do
    case Integer.parse(to_string(entry_id_str)) do
      {entry_id, ""} when entry_id > 0 ->
        envelope =
          Commands.build_envelope_for(
            socket.assigns.conversation_id,
            "fork",
            %{"at_entry_id" => entry_id},
            params["request_id"]
          )

        case Backend.execute_command(socket.assigns.session_id, envelope) do
          {:ok, receipt} ->
            new_cid = to_string(Map.get(receipt, :conversation_id) || "")
            socket = State.refresh_detail(socket)

            if new_cid != "" do
              {:noreply, Commands.navigate_or_switch_conversation(socket, new_cid)}
            else
              {:noreply, socket}
            end

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      _ ->
        {:noreply, assign(socket, :error_banner, "Invalid entry ID for fork")}
    end
  end

  @impl true
  def handle_event("archive_current_session", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  @impl true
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

  @impl true
  def handle_event("unarchive_current_session", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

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
  def handle_event(event, params, socket) do
    Events.handle_event(event, params, socket)
  end
end
