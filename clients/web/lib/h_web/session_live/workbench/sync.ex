defmodule HWeb.SessionLive.Workbench.Sync do
  @moduledoc """
  Workbench instance resolution, PubSub/SSE subscription lifecycle, active
  session context recomputation, and daemon persistence for `HWeb.SessionLive`.
  """

  use HWeb, :verified_routes

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, get_connect_params: 1, push_patch: 2]

  alias H.Workbench.Store, as: WorkbenchStore
  alias H.WorkspaceLayout
  alias HWeb.Backend
  alias HWeb.InboxFilter
  alias HWeb.SessionLive.{Commands, State, Workbench}

  @preserved_entry_pane_kinds ~w(settings agent_settings)

  @doc """
  Resolves the target `workbench_id` during `mount/3` from URL params,
  LiveSocket `sessionStorage` connect params, or a freshly minted per-tab ID
  when connected (`"default"` during disconnected static render).
  """
  @spec resolve_mount_workbench_id(Phoenix.LiveView.Socket.t(), map()) :: String.t()
  def resolve_mount_workbench_id(socket, params) when is_map(params) do
    url_wb = params["workbench_id"] || params["wb"]

    connect_wb =
      if connected?(socket) do
        case get_connect_params(socket) do
          %{"workbench_id" => id} -> id
          _ -> nil
        end
      end

    cond do
      WorkbenchStore.valid_id?(url_wb) -> url_wb
      WorkbenchStore.valid_id?(connect_wb) -> connect_wb
      connected?(socket) -> mint_tab_workbench_id()
      true -> "default"
    end
  end

  @doc """
  Resolves the target `workbench_id` during `handle_params/3` from URL params
  or the socket's already-mounted `:workbench_id` assign.
  """
  @spec resolve_params_workbench_id(Phoenix.LiveView.Socket.t(), map()) :: String.t()
  def resolve_params_workbench_id(socket, params) when is_map(params) do
    url_wb = params["workbench_id"] || params["wb"]

    cond do
      WorkbenchStore.valid_id?(url_wb) -> url_wb
      WorkbenchStore.valid_id?(socket.assigns[:workbench_id]) -> socket.assigns.workbench_id
      true -> "default"
    end
  end

  @doc "Returns the canonical session-free workbench URL path for `workbench_id`."
  @spec workbench_path(String.t()) :: String.t()
  def workbench_path("default"), do: ~p"/workbench"

  def workbench_path(workbench_id) when is_binary(workbench_id),
    do: ~p"/workbench/#{workbench_id}"

  @doc """
  Loads and (when connected) subscribes to `workbench_id`, returning
  `{updated_socket, wire_workbench_map | nil}`.
  """
  @spec load_workbench(Phoenix.LiveView.Socket.t(), String.t()) ::
          {Phoenix.LiveView.Socket.t(), map() | nil}
  def load_workbench(socket, workbench_id) when is_binary(workbench_id) do
    if connected?(socket) do
      subscribe_workbench_snapshot(socket, workbench_id)
    else
      fetch_workbench_disconnected(socket, workbench_id)
    end
  end

  @doc "Unsubscribes from the socket's current workbench topic when subscribed."
  @spec unsubscribe_workbench(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def unsubscribe_workbench(socket) do
    if socket.assigns[:workbench_subscribed?] == true and is_binary(socket.assigns[:workbench_id]) do
      Backend.unsubscribe_workbench(socket.assigns.workbench_id)
      assign(socket, :workbench_subscribed?, false)
    else
      socket
    end
  end

  @doc """
  Subscribes a connected `HWeb.EmbeddedSessionLive` child to live target updates
  from its parent `HWeb.SessionLive` for `pane_id` and requests an initial sync.
  """
  @spec subscribe_embedded_chat(Phoenix.LiveView.Socket.t(), String.t()) :: :ok
  def subscribe_embedded_chat(socket, pane_id) when is_binary(pane_id) do
    if connected?(socket) and is_pid(socket.parent_pid) do
      _ = Phoenix.PubSub.subscribe(HWeb.PubSub, embedded_chat_topic(socket.parent_pid, pane_id))
      send(socket.parent_pid, {:embedded_chat_mounted, self(), pane_id})
    end

    :ok
  end

  @doc """
  Sends the latest `{session_id, conversation_id}` target for `pane_id` from a
  parent `HWeb.SessionLive` to a newly mounted `HWeb.EmbeddedSessionLive` child.
  """
  @spec reply_embedded_chat_target(Phoenix.LiveView.Socket.t(), pid(), String.t()) :: :ok
  def reply_embedded_chat_target(socket, child_pid, pane_id)
      when is_pid(child_pid) and is_binary(pane_id) do
    pane = get_in(socket.assigns, [:workspace, "panes", pane_id])

    case chat_pane_target(pane, socket.assigns.session_id, socket.assigns.conversation_id) do
      {target_sid, target_cid} when is_binary(target_sid) and is_binary(target_cid) ->
        send(
          child_pid,
          {:embedded_chat_target, pane_id, target_sid, target_cid, socket.assigns.from_inbox?,
           socket.assigns.inbox_filter}
        )

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  Synchronizes a mounted `HWeb.EmbeddedSessionLive` child in-place when its
  workbench `"chat"` pane is retargeted to `{target_sid, target_cid}` or when
  `{from_inbox?, inbox_filter}` URL parameters change.
  """
  @spec sync_embedded_chat_target(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          String.t(),
          String.t(),
          boolean() | nil,
          InboxFilter.t() | nil
        ) :: Phoenix.LiveView.Socket.t()
  def sync_embedded_chat_target(
        socket,
        pane_id,
        target_sid,
        target_cid,
        from_inbox? \\ nil,
        inbox_filter \\ nil
      )

  def sync_embedded_chat_target(
        %{assigns: %{embedded_pane?: true, embedded_pane_id: pane_id}} = socket,
        pane_id,
        target_sid,
        target_cid,
        from_inbox?,
        inbox_filter
      )
      when is_binary(target_sid) and is_binary(target_cid) do
    resolved_cid = Commands.normalize_cid(target_cid)
    prev_inbox_ctx = {socket.assigns.from_inbox?, socket.assigns.inbox_filter}

    next_from_inbox? =
      if is_boolean(from_inbox?), do: from_inbox?, else: socket.assigns.from_inbox?

    next_filter =
      if match?(%InboxFilter{}, inbox_filter),
        do: inbox_filter,
        else: socket.assigns.inbox_filter

    inbox_changed? = {next_from_inbox?, next_filter} != prev_inbox_ctx

    socket =
      if inbox_changed? do
        socket
        |> assign(from_inbox?: next_from_inbox?, inbox_filter: next_filter)
        |> State.recompute_catalog_assigns()
      else
        socket
      end

    cond do
      target_sid == socket.assigns.session_id and resolved_cid == socket.assigns.conversation_id ->
        if inbox_changed?, do: State.restream_entries(socket), else: socket

      target_sid == socket.assigns.session_id ->
        socket
        |> assign(:url_conversation_id, resolved_cid)
        |> State.reset_for_conversation_switch(resolved_cid)

      true ->
        socket
        |> assign(:url_conversation_id, resolved_cid)
        |> State.switch_to_workbench_session(target_sid, resolved_cid)
        |> case do
          {:ok, switched} -> State.sync_derived_assigns(switched)
          {:missing_session, cleared} -> State.sync_derived_assigns(cleared)
        end
    end
  end

  def sync_embedded_chat_target(socket, _pane_id, _sid, _cid, _from_inbox?, _filter),
    do: socket

  @doc """
  Binds `{session_id, conversation_id}` into the socket's open workbench instance
  when entering or patching `/sessions/:session_id(/conversations/:conversation_id)`.
  """
  @spec bind_url_session(Phoenix.LiveView.Socket.t(), String.t(), String.t(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def bind_url_session(socket, session_id, conversation_id, opts \\ [])

  def bind_url_session(%{assigns: %{embedded_pane?: true}} = socket, _sid, _cid, _opts),
    do: socket

  def bind_url_session(socket, session_id, conversation_id, opts)
      when is_binary(session_id) and is_binary(conversation_id) do
    preserve_settings? = Keyword.get(opts, :preserve_settings_focus, true)
    prev_cid = Keyword.get(opts, :previous_conversation_id)

    case bind_or_retarget_workbench(
           socket,
           session_id,
           conversation_id,
           prev_cid,
           preserve_settings?
         ) do
      {:ok, %{"layout" => %{} = next_ws} = wire} ->
        seq = max(socket.assigns.workbench_seq, wire["seq"] || 0)
        next_sid = State.non_empty(wire["active_session_id"]) || session_id
        next_cid = State.non_empty(wire["active_conversation_id"]) || conversation_id

        socket
        |> assign(workspace: next_ws, workbench_seq: seq)
        |> sync_active_context_transition(next_sid, next_cid)
        |> State.sync_derived_assigns()
        |> broadcast_embedded_chat_targets()

      {:error, _reason} ->
        if preserve_settings?,
          do: Workbench.focus_primary_chat_on_entry(socket),
          else: Workbench.focus_primary_chat(socket)
    end
  end

  @doc "Applies a live `{:workbench_frame, workbench_id, seq, json_bin}` event."
  @spec apply_workbench_frame(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          non_neg_integer(),
          binary()
        ) :: Phoenix.LiveView.Socket.t()
  def apply_workbench_frame(socket, wb_id, seq, json_bin)
      when is_binary(wb_id) and is_integer(seq) and is_binary(json_bin) do
    if wb_id != socket.assigns.workbench_id or seq <= socket.assigns.workbench_seq do
      socket
    else
      case JSON.decode(json_bin) do
        {:ok, %{"layout" => %{} = next_ws} = decoded} ->
          next_sid = State.non_empty(decoded["active_session_id"])
          next_cid = State.non_empty(decoded["active_conversation_id"])

          socket
          |> assign(workspace: next_ws, workbench_seq: seq)
          |> sync_active_context_transition(next_sid, next_cid)
          |> State.sync_derived_assigns()
          |> broadcast_embedded_chat_targets()

        _ ->
          socket
      end
    end
  end

  @doc "Commits a local layout mutation, updates active session context, and persists to `H.Workbench`."
  @spec commit_local_and_persist(Phoenix.LiveView.Socket.t(), map(), map(), map()) ::
          Phoenix.LiveView.Socket.t()
  def commit_local_and_persist(socket, _prev_ws, next_ws, persist_args) do
    {next_sid, next_cid} =
      recompute_active_session(
        next_ws,
        socket.assigns.session_id,
        socket.assigns.conversation_id
      )

    socket
    |> assign(workspace: next_ws, error_banner: nil)
    |> persist_workbench_action(persist_args)
    |> sync_active_context_transition(next_sid, next_cid)
    |> State.sync_derived_assigns()
    |> broadcast_embedded_chat_targets()
  end

  @doc "Resolves `{session_id, conversation_id}` for a `\"chat\"` pane given current active context."
  @spec chat_pane_target(map(), String.t() | nil, String.t() | nil) ::
          {String.t() | nil, String.t() | nil}
  def chat_pane_target(%{"kind" => "chat"} = pane, prev_sid, prev_cid) do
    params = pane["params"] || %{}

    sid =
      State.non_empty(params["session_id"]) ||
        if(pane["id"] == "chat", do: prev_sid)

    if is_binary(sid) do
      cid =
        case State.non_empty(params["conversation_id"]) do
          nil -> if(sid == prev_sid, do: prev_cid || "1", else: "1")
          explicit -> Commands.normalize_cid(explicit)
        end

      {sid, cid}
    else
      {nil, nil}
    end
  end

  def chat_pane_target(_pane, _prev_sid, _prev_cid), do: {nil, nil}

  @doc "Stamps active `{session_id, conversation_id}` onto `\"chat\"` if its params omit `session_id`."
  @spec rehydrate_chat_params(map(), String.t() | nil, String.t() | nil) :: map()
  def rehydrate_chat_params(layout, sid, cid) when is_binary(sid) and sid != "" do
    resolved_cid = cid || "1"

    case get_in(layout, ["panes", "chat"]) do
      %{"kind" => "chat", "params" => params} = chat_pane ->
        if is_nil(State.non_empty(params["session_id"])) do
          next_params =
            Map.merge(params, %{"session_id" => sid, "conversation_id" => resolved_cid})

          put_in(layout, ["panes", "chat"], %{chat_pane | "params" => next_params})
        else
          layout
        end

      _ ->
        layout
    end
  end

  def rehydrate_chat_params(layout, _sid, _cid), do: layout

  @doc """
  Synchronizes the root socket's active session/conversation state to
  `{next_sid, next_cid}` (clearing and patching to `/workbench` if all chat panes closed).
  """
  @spec sync_active_context_transition(
          Phoenix.LiveView.Socket.t(),
          String.t() | nil,
          String.t() | nil
        ) :: Phoenix.LiveView.Socket.t()
  def sync_active_context_transition(%{assigns: %{embedded_pane?: true}} = socket, _sid, _cid),
    do: socket

  def sync_active_context_transition(socket, next_sid, next_cid) do
    prev_sid = socket.assigns.session_id
    prev_cid = socket.assigns.conversation_id

    cond do
      is_nil(next_sid) and is_nil(prev_sid) ->
        socket

      is_nil(next_sid) and is_binary(prev_sid) ->
        socket = State.clear_active_session(socket)

        if socket.assigns[:route_mode] == :session and connected?(socket) do
          socket
          |> assign(:route_mode, :workbench)
          |> push_patch(to: workbench_path(socket.assigns.workbench_id))
        else
          socket
        end

      next_sid == prev_sid and (next_cid || "1") == prev_cid ->
        socket

      true ->
        case State.switch_to_workbench_session(socket, next_sid, next_cid) do
          {:ok, switched} ->
            switched

          {:missing_session, cleared} ->
            _ =
              Backend.update_workbench(cleared.assigns.workbench_id, %{
                "action" => "clear_session"
              })

            cleared
        end
    end
  end

  @doc false
  def persist_workbench_async(workbench_id, args, lv_pid) do
    case Backend.update_workbench(workbench_id, args) do
      {:ok, _wire} -> :ok
      {:error, :not_found} -> :ok
      {:error, reason} -> send(lv_pid, {:workspace_persist_error, reason})
    end
  end

  # Private helpers

  defp subscribe_workbench_snapshot(socket, workbench_id) do
    subscribed? = socket.assigns[:workbench_subscribed?] == true

    socket =
      if subscribed? and socket.assigns[:workbench_id] != workbench_id do
        unsubscribe_workbench(socket)
      else
        socket
      end

    if socket.assigns[:workbench_subscribed?] == true and
         socket.assigns[:workbench_id] == workbench_id do
      {socket, nil}
    else
      case Backend.subscribe_workbench(workbench_id, self()) do
        {:ok, {:snapshot, seq, json_bin}} ->
          case JSON.decode(json_bin) do
            {:ok, %{"layout" => %{} = layout} = decoded} ->
              next_socket =
                assign(socket,
                  workbench_id: workbench_id,
                  workbench_seq: seq,
                  workbench_subscribed?: true,
                  workspace: layout
                )

              {next_socket, decoded}

            _ ->
              {assign(socket, workbench_id: workbench_id, workbench_subscribed?: true), nil}
          end

        {:error, _reason} ->
          {assign(socket, workbench_id: workbench_id, workbench_subscribed?: false), nil}
      end
    end
  end

  defp fetch_workbench_disconnected(socket, workbench_id) do
    case Backend.get_workbench(workbench_id) do
      {:ok, %{"layout" => %{} = layout} = wire} ->
        next_socket =
          assign(socket,
            workbench_id: workbench_id,
            workbench_seq: wire["seq"] || 0,
            workspace: layout
          )

        {next_socket, wire}

      {:error, _reason} ->
        {assign(socket, :workbench_id, workbench_id), nil}
    end
  end

  defp persist_workbench_action(socket, args) do
    if connected?(socket) and not Map.get(socket.assigns, :embedded_pane?, false) do
      wb_id = socket.assigns.workbench_id

      if async_persist?() do
        _ =
          Task.Supervisor.start_child(
            HWeb.TaskSupervisor,
            __MODULE__,
            :persist_workbench_async,
            [wb_id, args, self()]
          )

        socket
      else
        case Backend.update_workbench(wb_id, args) do
          {:ok, %{"seq" => seq, "layout" => %{} = server_ws}} ->
            assign(socket,
              workspace: server_ws,
              workbench_seq: max(socket.assigns.workbench_seq, seq)
            )

          {:error, :not_found} ->
            socket

          {:error, reason} ->
            send(self(), {:workspace_persist_error, reason})
            socket
        end
      end
    else
      socket
    end
  end

  defp async_persist? do
    not is_nil(Process.whereis(HWeb.TaskSupervisor)) and Backend.impl() == HWeb.Backend.HTTP
  end

  defp mint_tab_workbench_id do
    "wb-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
  end

  defp recompute_active_session(next_ws, prev_sid, prev_cid) do
    panes = next_ws["panes"] || %{}
    active_id = next_ws["active_pane_id"]
    active_pane = if is_binary(active_id), do: Map.get(panes, active_id)
    chat_targets = collect_chat_targets(next_ws, prev_sid, prev_cid)

    cond do
      chat_targets == [] ->
        {nil, nil}

      match?(%{"kind" => "chat"}, active_pane) ->
        case chat_pane_target(active_pane, prev_sid, prev_cid) do
          {sid, cid} when is_binary(sid) -> {sid, cid}
          _ -> hd(chat_targets)
        end

      is_binary(prev_sid) ->
        resolved_prev_cid = prev_cid || "1"

        cond do
          {prev_sid, resolved_prev_cid} in chat_targets ->
            {prev_sid, resolved_prev_cid}

          match = Enum.find(chat_targets, fn {sid, _} -> sid == prev_sid end) ->
            match

          true ->
            hd(chat_targets)
        end

      true ->
        hd(chat_targets)
    end
  end

  defp collect_chat_targets(layout, prev_sid, prev_cid) do
    panes = layout["panes"] || %{}
    tiled_active = H.WorkspaceLayout.Tree.active_tiled_pane_ids(layout["root"])
    tiled_all = H.WorkspaceLayout.Tree.tiled_pane_ids(layout["root"])
    floating = Enum.map(layout["floating"] || [], & &1["pane_id"])
    ordered_ids = Enum.uniq(tiled_active ++ floating ++ tiled_all ++ Map.keys(panes))

    Enum.flat_map(ordered_ids, fn id ->
      case Map.get(panes, id) do
        %{"kind" => "chat"} = pane ->
          case chat_pane_target(pane, prev_sid, prev_cid) do
            {sid, cid} when is_binary(sid) -> [{sid, cid}]
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  defp bind_or_retarget_workbench(socket, sid, cid, prev_cid, preserve_settings?) do
    wb_id = socket.assigns.workbench_id
    prev_ws = socket.assigns.workspace

    with pane_id when is_binary(pane_id) <-
           resolve_multi_pane_retarget(prev_ws, sid, cid, prev_cid),
         {:ok, next_layout} <-
           build_retargeted_chat_layout(prev_ws, pane_id, sid, cid, preserve_settings?),
         {:ok, %{"layout" => %{}} = wire} <-
           Backend.update_workbench(wb_id, %{"action" => "set_layout", "layout" => next_layout}) do
      {:ok, wire}
    else
      _ ->
        Backend.open_workbench(%{
          "workbench_id" => wb_id,
          "session_id" => sid,
          "conversation_id" => cid,
          "preserve_settings_focus" => preserve_settings?
        })
    end
  end

  defp resolve_multi_pane_retarget(prev_ws, sid, target_cid, prev_cid) when is_map(prev_ws) do
    panes = prev_ws["panes"] || %{}
    active_id = prev_ws["active_pane_id"]
    tiled_active = H.WorkspaceLayout.Tree.active_tiled_pane_ids(prev_ws["root"])
    tiled_all = H.WorkspaceLayout.Tree.tiled_pane_ids(prev_ws["root"])
    floating = Enum.map(prev_ws["floating"] || [], & &1["pane_id"])

    ordered_ids =
      ([active_id | tiled_active] ++ floating ++ tiled_all ++ Map.keys(panes))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    same_session_panes =
      Enum.flat_map(ordered_ids, fn id ->
        case Map.get(panes, id) do
          %{"kind" => "chat"} = pane ->
            case chat_pane_target(pane, sid, prev_cid) do
              {^sid, pane_cid} -> [{id, pane_cid}]
              _ -> []
            end

          _ ->
            []
        end
      end)

    cond do
      length(same_session_panes) < 2 ->
        nil

      Enum.any?(same_session_panes, fn {_id, pane_cid} -> pane_cid == target_cid end) ->
        nil

      is_binary(prev_cid) ->
        case Enum.find(same_session_panes, fn {_id, pane_cid} -> pane_cid == prev_cid end) do
          {matched_id, _} -> matched_id
          nil -> elem(hd(same_session_panes), 0)
        end

      true ->
        elem(hd(same_session_panes), 0)
    end
  end

  defp resolve_multi_pane_retarget(_prev_ws, _sid, _target_cid, _prev_cid), do: nil

  defp build_retargeted_chat_layout(layout, pane_id, sid, cid, preserve_settings?) do
    panes = layout["panes"] || %{}
    active_id = layout["active_pane_id"]
    active_kind = if is_binary(active_id), do: get_in(panes, [active_id, "kind"])
    focus? = not (preserve_settings? and active_kind in @preserved_entry_pane_kinds)

    update_args = %{
      "action" => "update_pane_params",
      "pane_id" => pane_id,
      "params" => %{"session_id" => sid, "conversation_id" => cid}
    }

    with {:ok, updated} <- WorkspaceLayout.apply_action(layout, update_args),
         {:ok, focused} <- maybe_focus_retargeted_pane(updated, pane_id, focus?) do
      {:ok, preserve_preset_id(focused, layout["preset_id"])}
    end
  end

  defp maybe_focus_retargeted_pane(layout, pane_id, true) do
    WorkspaceLayout.apply_action(layout, %{"action" => "focus_pane", "pane_id" => pane_id})
  end

  defp maybe_focus_retargeted_pane(layout, _pane_id, false), do: {:ok, layout}

  defp preserve_preset_id(layout, nil), do: layout
  defp preserve_preset_id(layout, preset_id), do: Map.put(layout, "preset_id", preset_id)

  @doc "Broadcasts updated `{session_id, conversation_id, from_inbox?, inbox_filter}` targets to all open chat panes."
  @spec broadcast_embedded_chat_targets(Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def broadcast_embedded_chat_targets(socket) do
    if connected?(socket) and not Map.get(socket.assigns, :embedded_pane?, false) do
      panes = get_in(socket.assigns, [:workspace, "panes"]) || %{}
      active_sid = socket.assigns.session_id
      active_cid = socket.assigns.conversation_id
      from_inbox? = socket.assigns.from_inbox?
      inbox_filter = socket.assigns.inbox_filter

      Enum.each(panes, fn
        {pane_id, %{"kind" => "chat"} = pane} ->
          case chat_pane_target(pane, active_sid, active_cid) do
            {target_sid, target_cid} when is_binary(target_sid) and is_binary(target_cid) ->
              _ =
                Phoenix.PubSub.broadcast(
                  HWeb.PubSub,
                  embedded_chat_topic(self(), pane_id),
                  {:embedded_chat_target, pane_id, target_sid, target_cid, from_inbox?,
                   inbox_filter}
                )

            _ ->
              :ok
          end

        _ ->
          :ok
      end)
    end

    socket
  end

  @doc "Broadcasts a message (such as `{:begin_fork_edit_from_tree, ...}`) to a specific chat `pane_id`."
  @spec broadcast_to_chat_pane(Phoenix.LiveView.Socket.t(), String.t(), term()) :: :ok
  def broadcast_to_chat_pane(socket, pane_id, msg) when is_binary(pane_id) do
    if connected?(socket) do
      _ = Phoenix.PubSub.broadcast(HWeb.PubSub, embedded_chat_topic(self(), pane_id), msg)
    end

    :ok
  end

  defp embedded_chat_topic(parent_pid, pane_id) do
    "wb_embedded_chat:" <> inspect(parent_pid) <> ":" <> pane_id
  end
end
