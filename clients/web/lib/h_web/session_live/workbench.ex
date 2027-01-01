defmodule HWeb.SessionLive.Workbench do
  @moduledoc """
  Dynamic workbench state projection, preset management, and UI layout action
  dispatch for `HWeb.SessionLive`.

  Delegates PubSub/SSE subscription lifecycle, active session recomputation,
  and daemon persistence to `HWeb.SessionLive.Workbench.Sync`.
  """

  use Phoenix.VerifiedRoutes,
    endpoint: HWeb.Endpoint,
    router: HWeb.Router,
    statics: HWeb.static_paths()

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_patch: 2]

  alias H.{Schema, WorkspaceLayout, WorkspacePresets}
  alias HWeb.{Backend, CatalogState, DynamicWorkbench, InboxFilter, PageTitle, ReviewPath}
  alias HWeb.SessionLive.{Commands, State}
  alias HWeb.SessionLive.Workbench.Sync

  @valid_inbox_scopes ~w(folder all)
  @valid_inbox_modes ~w(all inbox attention running archived)
  @preserved_entry_pane_kinds ~w(settings agent_settings)

  defdelegate resolve_mount_workbench_id(socket, params), to: Sync
  defdelegate resolve_params_workbench_id(socket, params), to: Sync
  defdelegate workbench_path(workbench_id), to: Sync
  defdelegate load_workbench(socket, workbench_id), to: Sync
  defdelegate unsubscribe_workbench(socket), to: Sync
  defdelegate subscribe_embedded_chat(socket, pane_id), to: Sync
  defdelegate reply_embedded_chat_target(socket, child_pid, pane_id), to: Sync

  defdelegate sync_embedded_chat_target(
                socket,
                pane_id,
                target_sid,
                target_cid,
                from_inbox? \\ nil,
                inbox_filter \\ nil
              ),
              to: Sync

  defdelegate broadcast_embedded_chat_targets(socket), to: Sync
  defdelegate broadcast_to_chat_pane(socket, pane_id, msg), to: Sync
  defdelegate bind_url_session(socket, session_id, conversation_id, opts \\ []), to: Sync
  defdelegate apply_workbench_frame(socket, wb_id, seq, json_bin), to: Sync
  defdelegate sync_active_context_transition(socket, next_sid, next_cid), to: Sync

  @doc """
  Returns the DOM prefix (`""` for `"chat"`, `"emb-<safe_id>-"` for any other
  chat pane ID) so every chat pane instance has collision-free DOM IDs.
  """
  @spec chat_dom_prefix(String.t() | nil) :: String.t()
  def chat_dom_prefix("chat"), do: ""
  def chat_dom_prefix(nil), do: ""

  def chat_dom_prefix(pane_id) when is_binary(pane_id) do
    "emb-" <> DynamicWorkbench.dom_safe_id(pane_id) <> "-"
  end

  @doc """
  Returns the DOM ID of the active session/branch's `<.running_context_pane>`
  (`"running-context-pane"` for `"chat"`, `"emb-<safe_id>-running-context-pane"`
  for other chat panes, or `nil` when no open chat pane matches).
  """
  @spec active_running_context_dom_id(map() | nil, String.t() | nil, String.t() | nil) ::
          String.t() | nil
  def active_running_context_dom_id(workspace, session_id, conversation_id)
      when is_map(workspace) and is_binary(session_id) and session_id != "" do
    case find_matching_open_chat_id(workspace, session_id, conversation_id) do
      nil -> nil
      pane_id -> chat_dom_prefix(pane_id) <> "running-context-pane"
    end
  end

  def active_running_context_dom_id(_workspace, _sid, _cid), do: nil

  @doc "Finds the open chat pane ID matching `{session_id, conversation_id}`, if any."
  @spec find_matching_chat_pane_id(map() | nil, String.t() | nil, String.t() | nil) ::
          String.t() | nil
  def find_matching_chat_pane_id(workspace, session_id, conversation_id) do
    find_matching_open_chat_id(workspace, session_id, conversation_id)
  end

  @doc "Notifies a parent workbench LiveView (when embedded via `live_render/3`) to open a session chat pane."
  @spec notify_parent_open_session(Phoenix.LiveView.Socket.t(), map()) :: :ok
  def notify_parent_open_session(socket, attrs) when is_map(attrs) do
    if is_pid(socket.parent_pid) do
      send(socket.parent_pid, {:workbench_open_session_pane, attrs})
    end

    :ok
  end

  @doc "Notifies a parent workbench LiveView that an embedded chat pane switched conversation branches."
  @spec notify_parent_update_chat_branch(
          Phoenix.LiveView.Socket.t(),
          String.t() | nil,
          String.t(),
          String.t()
        ) :: :ok
  def notify_parent_update_chat_branch(socket, pane_id, session_id, conversation_id) do
    if is_pid(socket.parent_pid) do
      send(
        socket.parent_pid,
        {:workbench_update_chat_pane, pane_id, session_id, conversation_id}
      )
    end

    :ok
  end

  @doc "Notifies a parent workbench LiveView to close an embedded pane."
  @spec notify_parent_close_pane(Phoenix.LiveView.Socket.t(), String.t() | nil) :: :ok
  def notify_parent_close_pane(socket, pane_id) do
    if is_pid(socket.parent_pid) and is_binary(pane_id) do
      send(socket.parent_pid, {:workbench_close_pane, pane_id})
    end

    :ok
  end

  @doc "Notifies a parent `WorkbenchLive` to open or activate a utility pane (`agent_settings`, `session_tree`, `slash_help`, `tool_inspection`, `file_browser`, `file_preview`, `inbox`)."
  @spec notify_parent_utility_action(Phoenix.LiveView.Socket.t(), term()) :: boolean()
  def notify_parent_utility_action(socket, msg) do
    if is_pid(socket.parent_pid) do
      send(socket.parent_pid, msg)
      true
    else
      false
    end
  end

  @doc "Notifies a parent `WorkbenchLive` to `push_patch` or `push_navigate` on the browser URL."
  @spec notify_parent_navigate(Phoenix.LiveView.Socket.t(), :patch | :navigate, String.t()) ::
          boolean()
  def notify_parent_navigate(socket, mode, to)
      when mode in [:patch, :navigate] and is_binary(to) do
    if is_pid(socket.parent_pid) do
      send(socket.parent_pid, {:workbench_navigate, mode, to})
      true
    else
      false
    end
  end

  @doc "Returns the initial preset catalog (`%{default_preset_id, presets}`)."
  @spec load_presets() :: %{default_preset_id: String.t(), presets: [map()]}
  def load_presets do
    case Backend.list_workspace_presets() do
      {:ok, %{default_preset_id: default_id, presets: presets}} when is_list(presets) ->
        %{default_preset_id: default_id, presets: presets}

      _ ->
        %{default_preset_id: "default", presets: WorkspacePresets.builtin_presets()}
    end
  end

  @doc "Returns true when `pane_id` is currently rendered (active tab of a tiled leaf or floating)."
  @spec pane_visible?(map() | nil, String.t() | nil) :: boolean()
  def pane_visible?(%{"root" => root, "floating" => floating}, pane_id) when is_binary(pane_id) do
    pane_id in H.WorkspaceLayout.Tree.active_tiled_pane_ids(root) or
      Enum.any?(floating || [], &(&1["pane_id"] == pane_id))
  end

  def pane_visible?(_workspace, _pane_id), do: false

  @doc "Returns resolved display titles (`%{pane_id => title}`) for open panes, naming chat panes by session/branch."
  @spec pane_titles(map(), map(), map() | nil, {String.t() | nil, String.t() | nil}) :: %{
          String.t() => String.t()
        }
  def pane_titles(workspace, catalog_by_id, primary_session, {primary_sid, primary_cid})
      when is_map(workspace) and is_map(catalog_by_id) do
    panes = Map.get(workspace, "panes") || %{}

    Enum.reduce(panes, %{}, fn
      {pane_id, %{"kind" => "chat"} = pane}, acc ->
        title =
          chat_pane_title(pane, catalog_by_id, primary_session, {primary_sid, primary_cid})

        Map.put(acc, pane_id, title)

      _other, acc ->
        acc
    end)
  end

  def pane_titles(_workspace, _catalog_by_id, _primary_session, _primary), do: %{}

  @doc "Opens another session or conversation branch as a tiled tab or side-by-side chat pane."
  @spec open_session_pane(Phoenix.LiveView.Socket.t(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_session_pane(socket, params) when is_map(params) do
    sid = State.non_empty(Schema.get_field(params, :session_id))

    if is_nil(sid) do
      {:noreply, socket}
    else
      raw_cid = Schema.get_field(params, :conversation_id)
      catalog_session = socket.assigns.catalog.by_id[sid]

      cid =
        case State.non_empty(
               if(is_integer(raw_cid), do: Integer.to_string(raw_cid), else: raw_cid)
             ) do
          nil ->
            if catalog_session,
              do: CatalogState.resume_conversation_id(catalog_session),
              else: "1"

          explicit ->
            Commands.normalize_cid(explicit)
        end

      ws = socket.assigns.workspace
      existing_id = find_matching_open_chat_id(ws, sid, cid)

      cond do
        sid == socket.assigns.session_id and cid == socket.assigns.conversation_id ->
          {:noreply, focus_primary_chat(socket)}

        is_binary(existing_id) ->
          execute_workspace_action(socket, %{"action" => "focus_pane", "pane_id" => existing_id})

        true ->
          panes = ws["panes"] || %{}
          use_primary_id? = not has_any_chat_pane?(panes) and not Map.has_key?(panes, "chat")
          position = normalize_open_position(Schema.get_field(params, :position))

          args =
            %{
              "action" => "open_pane",
              "kind" => "chat",
              "new_pane" => not use_primary_id?,
              "position" => position,
              "params" => %{"session_id" => sid, "conversation_id" => cid}
            }
            |> State.maybe_put("pane_id", if(use_primary_id?, do: "chat"))
            |> maybe_put_chat_anchor(ws)
            |> State.maybe_put("title", State.non_empty(Schema.get_field(params, :title)))

          execute_workspace_action(socket, args)
      end
    end
  end

  @doc "Updates an embedded chat pane's stored `conversation_id` when it switches or forks branches."
  @spec update_chat_pane_branch(
          Phoenix.LiveView.Socket.t(),
          String.t() | nil,
          String.t(),
          String.t()
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def update_chat_pane_branch(socket, pane_id, session_id, conversation_id)
      when is_binary(pane_id) and is_binary(session_id) and is_binary(conversation_id) do
    panes = socket.assigns.workspace["panes"] || %{}

    if Map.has_key?(panes, pane_id) do
      was_active? =
        socket.assigns.workspace["active_pane_id"] == pane_id or
          session_id == socket.assigns.session_id

      socket =
        if session_id == socket.assigns.session_id,
          do: State.refresh_detail(socket),
          else: socket

      {:noreply, next_socket} =
        execute_workspace_action(socket, %{
          "action" => "update_pane_params",
          "pane_id" => pane_id,
          "params" => %{"session_id" => session_id, "conversation_id" => conversation_id}
        })

      next_socket =
        if was_active? and
             next_socket.assigns[:route_mode] == :session and
             connected?(next_socket) and
             next_socket.assigns.session_id == session_id do
          push_patch(next_socket,
            to:
              InboxFilter.session_path(
                session_id,
                next_socket.assigns.inbox_filter,
                next_socket.assigns.from_inbox?,
                conversation_id
              )
          )
        else
          next_socket
        end

      {:noreply, next_socket}
    else
      {:noreply, socket}
    end
  end

  def update_chat_pane_branch(socket, _pane_id, _session_id, _conversation_id),
    do: {:noreply, socket}

  @doc "Returns the active previewed file path (if any) to highlight in file browsers."
  @spec selected_preview_path(map(), String.t() | nil) :: String.t() | nil
  def selected_preview_path(_workspace, review_file) when is_binary(review_file), do: review_file

  def selected_preview_path(%{"panes" => panes, "active_pane_id" => active_id}, _review_file)
      when is_map(panes) do
    active_path =
      case Map.get(panes, active_id) do
        %{"kind" => "file_preview", "params" => %{"path" => path}}
        when is_binary(path) and path != "" ->
          path

        _ ->
          nil
      end

    active_path ||
      Enum.find_value(panes, fn
        {_id, %{"kind" => "file_preview", "params" => %{"path" => path}}}
        when is_binary(path) and path != "" ->
          path

        _ ->
          nil
      end)
  end

  def selected_preview_path(_workspace, _review_file), do: nil

  @doc """
  Synchronizes the `?file=<path>` URL query parameter with the real `"preview"`
  (`kind: "file_preview"`) workbench pane.
  """
  @spec sync_url_review_file(Phoenix.LiveView.Socket.t(), String.t() | nil, String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def sync_url_review_file(socket, same, same), do: socket

  def sync_url_review_file(socket, _previous, next_file) when is_binary(next_file) do
    if ReviewPath.valid?(next_file) do
      args =
        %{
          "action" => "open_pane",
          "kind" => "file_preview",
          "pane_id" => "preview",
          "title" => Path.basename(next_file),
          "position" => "right",
          "params" => %{
            "path" => next_file,
            "source" => "working",
            "readonly" => true
          }
        }
        |> maybe_put_chat_anchor(socket.assigns.workspace)

      case apply_workspace_action(socket, args) do
        {:ok, next_socket} -> next_socket
        {:error, next_socket} -> next_socket
      end
    else
      socket
    end
  end

  def sync_url_review_file(socket, previous, nil) when is_binary(previous) do
    preview_pane = get_in(socket.assigns.workspace, ["panes", "preview"])

    if is_map(preview_pane) and get_in(preview_pane, ["params", "path"]) == previous do
      case apply_workspace_action(socket, %{"action" => "close_pane", "pane_id" => "preview"}) do
        {:ok, next_socket} -> next_socket
        {:error, next_socket} -> next_socket
      end
    else
      socket
    end
  end

  def sync_url_review_file(socket, _previous, _next), do: socket

  @doc "Opens or focuses the `\"file_browser\"` (left) and `\"file_preview\"` (right) workbench panes."
  @spec open_review_workbench(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_review_workbench(socket) do
    files_args =
      %{
        "action" => "open_pane",
        "kind" => "file_browser",
        "pane_id" => "files",
        "position" => "left",
        "ratio" => 0.24,
        "focus" => false
      }
      |> maybe_put_chat_anchor(socket.assigns.workspace)

    prev_ws = socket.assigns.workspace

    with {:ok, ws1} <- WorkspaceLayout.apply_action(prev_ws, files_args),
         preview_args =
           %{
             "action" => "open_pane",
             "kind" => "file_preview",
             "pane_id" => "preview",
             "position" => "right",
             "focus" => true
           }
           |> maybe_put_chat_anchor(ws1),
         {:ok, ws2} <- WorkspaceLayout.apply_action(ws1, preview_args) do
      {:noreply,
       Sync.commit_local_and_persist(socket, prev_ws, ws2, %{
         "action" => "set_layout",
         "layout" => ws2
       })}
    else
      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, reason)}
    end
  end

  @doc "Opens or updates the primary `\"preview\"` (`file_preview`) pane for a workspace-relative `path`."
  @spec open_preview_file(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_preview_file(socket, path) when is_binary(path) do
    args =
      %{
        "action" => "open_pane",
        "kind" => "file_preview",
        "pane_id" => "preview",
        "title" => Path.basename(path),
        "position" => "right",
        "params" => %{
          "path" => path,
          "source" => "working",
          "readonly" => false
        }
      }
      |> maybe_put_chat_anchor(socket.assigns.workspace)

    execute_workspace_action(socket, args)
  end

  @doc "Opens or updates the primary `\"file_preview\"` pane when a file is selected in a file browser."
  @spec open_file_from_browser(Phoenix.LiveView.Socket.t(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_file_from_browser(socket, %{path: path} = payload) when is_binary(path) do
    base_params = %{
      "path" => path,
      "source" => Map.get(payload, :source) || "working",
      "changed" => Map.get(payload, :changed?) == true,
      "deleted" => Map.get(payload, :deleted?) == true,
      "readonly" => false
    }

    pane_params =
      State.maybe_put(base_params, "alternate_source", Map.get(payload, :alternate_source))

    args =
      %{
        "action" => "open_pane",
        "kind" => "file_preview",
        "pane_id" => "preview",
        "title" => Path.basename(path),
        "position" => "right",
        "params" => pane_params
      }
      |> maybe_put_chat_anchor(socket.assigns.workspace)

    execute_workspace_action(socket, args)
  end

  def open_file_from_browser(socket, _payload), do: {:noreply, socket}

  @doc """
  Opens a workbench pane or activates it in-place if already open (preserving
  tiled/tabbed/floating placement when `target` is omitted).
  """
  @spec open_or_activate_pane(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def open_or_activate_pane(socket, args) when is_map(args) do
    action = Map.put(args, "action", "open_pane")

    case apply_workspace_action(socket, action) do
      {:ok, next_socket} -> next_socket
      {:error, next_socket} -> next_socket
    end
  end

  @doc """
  Focuses the primary `"chat"` pane when entering a session unless the persisted
  active pane is an in-progress settings view (`"settings"` or `"agent_settings"`).
  """
  @spec focus_primary_chat_on_entry(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def focus_primary_chat_on_entry(%{assigns: %{embedded_pane?: true}} = socket), do: socket

  def focus_primary_chat_on_entry(socket) do
    ws = socket.assigns.workspace
    active_id = ws["active_pane_id"]
    active_kind = if is_binary(active_id), do: get_in(ws, ["panes", active_id, "kind"])

    if active_kind in @preserved_entry_pane_kinds do
      socket
    else
      focus_primary_chat(socket)
    end
  end

  @doc "Focuses the active session's `\"chat\"` pane (activating its tab if hidden) when not already active and visible."
  @spec focus_primary_chat(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def focus_primary_chat(%{assigns: %{embedded_pane?: true}} = socket), do: socket

  def focus_primary_chat(socket) do
    ws = socket.assigns.workspace

    target_id =
      find_matching_open_chat_id(ws, socket.assigns.session_id, socket.assigns.conversation_id) ||
        resolve_any_chat_pane_id(ws)

    case target_id do
      nil ->
        socket

      pane_id ->
        if ws["active_pane_id"] == pane_id and pane_visible?(ws, pane_id) do
          socket
        else
          case apply_workspace_action(socket, %{"action" => "focus_pane", "pane_id" => pane_id}) do
            {:ok, next_socket} -> next_socket
            {:error, _err_socket} -> socket
          end
        end
    end
  end

  @doc "Dispatches a `\"wb_*\"` UI event from `SessionLive`."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("wb_open_pane", params, socket) when is_map(params) do
    args = build_open_pane_args(params)
    execute_workspace_action(socket, args)
  end

  def handle_event("wb_open_session_pane", params, socket) when is_map(params) do
    open_session_pane(socket, params)
  end

  def handle_event("wb_open_review_workbench", _params, socket) do
    open_review_workbench(socket)
  end

  def handle_event("wb_close_pane", %{"pane_id" => pane_id}, socket) when is_binary(pane_id) do
    execute_workspace_action(socket, %{"action" => "close_pane", "pane_id" => pane_id})
  end

  def handle_event(
        "wb_move_pane",
        %{"pane_id" => pane_id, "target_pane_id" => target_id, "side" => side} = params,
        socket
      )
      when is_binary(pane_id) and is_binary(target_id) and is_binary(side) do
    args =
      maybe_put_float(
        %{
          "action" => "move_pane",
          "pane_id" => pane_id,
          "target_pane_id" => target_id,
          "side" => side
        },
        "ratio",
        params["ratio"]
      )

    execute_workspace_action(socket, args)
  end

  def handle_event(
        "wb_swap_panes",
        %{"pane_id" => pane_id, "target_pane_id" => target_id},
        socket
      )
      when is_binary(pane_id) and is_binary(target_id) do
    execute_workspace_action(socket, %{
      "action" => "swap_panes",
      "pane_id" => pane_id,
      "target_pane_id" => target_id
    })
  end

  def handle_event(
        "wb_tab_pane",
        %{"pane_id" => pane_id, "target_pane_id" => target_id} = params,
        socket
      )
      when is_binary(pane_id) and is_binary(target_id) do
    args =
      %{
        "action" => "tab_pane",
        "pane_id" => pane_id,
        "target_pane_id" => target_id
      }
      |> maybe_put_int("index", params["index"])
      |> maybe_put_bool("focus", params["focus"])

    execute_workspace_action(socket, args)
  end

  def handle_event("wb_activate_tab", %{"pane_id" => pane_id} = params, socket)
      when is_binary(pane_id) do
    args =
      maybe_put_bool(
        %{"action" => "activate_tab", "pane_id" => pane_id},
        "focus",
        params["focus"]
      )

    execute_workspace_action(socket, args)
  end

  def handle_event("wb_resize_split", %{"split_id" => split_id, "ratio" => raw_ratio}, socket)
      when is_binary(split_id) do
    case parse_float(raw_ratio) do
      {:ok, ratio} ->
        execute_workspace_action(socket, %{
          "action" => "resize_split",
          "split_id" => split_id,
          "ratio" => ratio
        })

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("wb_float_pane", %{"pane_id" => pane_id} = params, socket)
      when is_binary(pane_id) do
    args =
      %{"action" => "float_pane", "pane_id" => pane_id}
      |> maybe_put_int("x", params["x"])
      |> maybe_put_int("y", params["y"])
      |> maybe_put_int("w", params["w"])
      |> maybe_put_int("h", params["h"])

    execute_workspace_action(socket, args)
  end

  def handle_event("wb_float_geometry", %{"pane_id" => pane_id} = params, socket)
      when is_binary(pane_id) do
    args =
      %{"action" => "float_pane", "pane_id" => pane_id}
      |> maybe_put_int("x", params["x"])
      |> maybe_put_int("y", params["y"])
      |> maybe_put_int("w", params["w"])
      |> maybe_put_int("h", params["h"])

    execute_workspace_action(socket, args)
  end

  def handle_event("wb_dock_pane", %{"pane_id" => pane_id} = params, socket)
      when is_binary(pane_id) do
    args =
      %{"action" => "dock_pane", "pane_id" => pane_id}
      |> State.maybe_put("target_pane_id", State.non_empty(params["target_pane_id"]))
      |> State.maybe_put("side", State.non_empty(params["side"]))
      |> maybe_put_float("ratio", params["ratio"])

    execute_workspace_action(socket, args)
  end

  def handle_event("wb_focus_pane", %{"pane_id" => pane_id}, socket) when is_binary(pane_id) do
    execute_workspace_action(socket, %{"action" => "focus_pane", "pane_id" => pane_id})
  end

  def handle_event("wb_inbox_pane_param", %{"pane_id" => pane_id} = params, socket)
      when is_binary(pane_id) do
    updates =
      %{}
      |> maybe_put_enum("scope", params["scope"], @valid_inbox_scopes)
      |> maybe_put_enum("mode", params["mode"], @valid_inbox_modes)
      |> maybe_put_bool("subsessions", params["subsessions"])

    if map_size(updates) == 0 do
      {:noreply, socket}
    else
      execute_workspace_action(socket, %{
        "action" => "update_pane_params",
        "pane_id" => pane_id,
        "params" => updates
      })
    end
  end

  def handle_event(
        "wb_update_pane_params",
        %{"pane_id" => pane_id, "params" => pane_params} = params,
        socket
      )
      when is_binary(pane_id) and is_map(pane_params) do
    args =
      %{
        "action" => "update_pane_params",
        "pane_id" => pane_id,
        "params" => pane_params
      }
      |> State.maybe_put("title", State.non_empty(params["title"]))
      |> maybe_put_bool("replace_params", params["replace_params"])

    execute_workspace_action(socket, args)
  end

  def handle_event("wb_apply_preset", %{"preset_id" => preset_id}, socket)
      when is_binary(preset_id) do
    prev_ws = socket.assigns.workspace

    case Enum.find(socket.assigns.workspace_presets.presets, &(&1["id"] == preset_id)) do
      nil ->
        {:noreply, assign(socket, :error_banner, "Workspace preset not found.")}

      preset ->
        case WorkspaceLayout.apply_preset(prev_ws, preset) do
          {:ok, applied} ->
            next_ws =
              Sync.rehydrate_chat_params(
                applied,
                socket.assigns.session_id,
                socket.assigns.conversation_id
              )

            {:noreply,
             Sync.commit_local_and_persist(socket, prev_ws, next_ws, %{
               "action" => "apply_preset",
               "preset_id" => preset_id
             })}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, reason)}
        end
    end
  end

  def handle_event("wb_reset_layout", _params, socket) do
    prev_ws = socket.assigns.workspace

    next_ws =
      if is_binary(socket.assigns.session_id) do
        Sync.rehydrate_chat_params(
          WorkspaceLayout.default(),
          socket.assigns.session_id,
          socket.assigns.conversation_id
        )
      else
        WorkspaceLayout.empty_workbench()
      end

    {:noreply, Sync.commit_local_and_persist(socket, prev_ws, next_ws, %{"action" => "reset"})}
  end

  def handle_event("wb_save_preset", %{"name" => name} = params, socket) when is_binary(name) do
    set_default? = params["set_default"] in ["true", "on", "1", true]

    payload = %{
      "name" => String.trim(name),
      "layout" => socket.assigns.workspace,
      "set_default" => set_default?
    }

    case Backend.save_workspace_preset(payload) do
      {:ok, %{preset: preset}} ->
        {:noreply,
         socket
         |> assign(
           workspace_presets: load_presets(),
           error_banner: nil,
           info_banner: "Saved layout preset \"#{preset["name"]}\"."
         )
         |> State.sync_derived_assigns()}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event("wb_set_default_preset", %{"preset_id" => preset_id}, socket)
      when is_binary(preset_id) do
    case Backend.set_default_workspace_preset(preset_id) do
      {:ok, %{default_preset_id: default_id}} ->
        {:noreply,
         assign(socket,
           workspace_presets: load_presets(),
           error_banner: nil,
           info_banner: "Default layout for new sessions set to #{default_id}."
         )}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event("wb_delete_preset", %{"preset_id" => preset_id}, socket)
      when is_binary(preset_id) do
    case Backend.delete_workspace_preset(preset_id) do
      {:ok, %{deleted_id: deleted_id}} ->
        {:noreply,
         assign(socket,
           workspace_presets: load_presets(),
           error_banner: nil,
           info_banner: "Deleted layout preset #{deleted_id}."
         )}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Private helpers

  defp execute_workspace_action(socket, args) do
    case apply_workspace_action(socket, args) do
      {:ok, next_socket} -> {:noreply, next_socket}
      {:error, next_socket} -> {:noreply, next_socket}
    end
  end

  defp apply_workspace_action(socket, args) do
    prev_ws = socket.assigns.workspace

    case WorkspaceLayout.apply_action(prev_ws, args) do
      {:ok, raw_next_ws} ->
        next_ws =
          Sync.rehydrate_chat_params(
            raw_next_ws,
            socket.assigns.session_id,
            socket.assigns.conversation_id
          )

        {:ok, Sync.commit_local_and_persist(socket, prev_ws, next_ws, args)}

      {:error, reason} ->
        {:error, assign(socket, :error_banner, reason)}
    end
  end

  defp chat_pane_matches?(%{"kind" => "chat"} = pane, session_id, cid) do
    Sync.chat_pane_target(pane, session_id, cid) == {session_id, cid}
  end

  defp chat_pane_matches?(_pane, _session_id, _cid), do: false

  defp build_open_pane_args(params) do
    kind = params["kind"]

    pane_params =
      case params["params"] do
        map when is_map(map) -> map
        _ -> %{}
      end
      |> State.maybe_put("path", State.non_empty(params["path"]))
      |> State.maybe_put("source", State.non_empty(params["source"]))
      |> State.maybe_put("tab", State.non_empty(params["tab"]))
      |> State.maybe_put("commit", State.non_empty(params["commit"]))
      |> State.maybe_put("ext_id", State.non_empty(params["ext_id"]))
      |> State.maybe_put("pane_slug", State.non_empty(params["pane_slug"]))
      |> State.maybe_put("env_id", State.non_empty(params["env_id"]))
      |> State.maybe_put("session_id", State.non_empty(params["session_id"]))
      |> State.maybe_put("conversation_id", State.non_empty(params["conversation_id"]))
      |> maybe_put_enum("scope", params["scope"], @valid_inbox_scopes)
      |> maybe_put_enum("mode", params["mode"], @valid_inbox_modes)
      |> maybe_put_bool("subsessions", params["subsessions"])
      |> maybe_put_bool("readonly", params["readonly"])

    %{"action" => "open_pane", "params" => pane_params}
    |> State.maybe_put("kind", State.non_empty(kind))
    |> State.maybe_put("pane_id", State.non_empty(params["pane_id"]))
    |> State.maybe_put("title", State.non_empty(params["title"]))
    |> State.maybe_put("target", State.non_empty(params["target"]))
    |> State.maybe_put("position", State.non_empty(params["position"]))
    |> State.maybe_put("relative_to", State.non_empty(params["relative_to"]))
    |> maybe_put_bool("new_pane", params["new_pane"])
    |> maybe_put_float("ratio", params["ratio"])
  end

  defp maybe_put_enum(map, key, val, allowed) when is_binary(val) do
    if val in allowed, do: Map.put(map, key, val), else: map
  end

  defp maybe_put_enum(map, _key, _val, _allowed), do: map

  defp maybe_put_bool(map, _key, nil), do: map
  defp maybe_put_bool(map, key, val) when is_boolean(val), do: Map.put(map, key, val)
  defp maybe_put_bool(map, key, "true"), do: Map.put(map, key, true)
  defp maybe_put_bool(map, key, "false"), do: Map.put(map, key, false)
  defp maybe_put_bool(map, _key, _), do: map

  defp maybe_put_float(map, _key, nil), do: map

  defp maybe_put_float(map, key, val) do
    case parse_float(val) do
      {:ok, f} -> Map.put(map, key, f)
      :error -> map
    end
  end

  defp maybe_put_int(map, _key, nil), do: map
  defp maybe_put_int(map, key, val) when is_integer(val), do: Map.put(map, key, val)
  defp maybe_put_int(map, key, val) when is_float(val), do: Map.put(map, key, round(val))

  defp maybe_put_int(map, key, val) when is_binary(val) do
    case Float.parse(val) do
      {num, ""} -> Map.put(map, key, round(num))
      _ -> map
    end
  end

  defp maybe_put_int(map, _key, _), do: map

  defp parse_float(val) when is_float(val), do: {:ok, val}
  defp parse_float(val) when is_integer(val), do: {:ok, val * 1.0}

  defp parse_float(val) when is_binary(val) do
    case Float.parse(val) do
      {f, ""} -> {:ok, f}
      _ -> :error
    end
  end

  defp parse_float(_), do: :error

  defp chat_pane_title(pane, catalog_by_id, primary_session, {primary_sid, primary_cid}) do
    {sid, cid} = Sync.chat_pane_target(pane, primary_sid, primary_cid)

    if is_nil(sid) do
      pane["title"] || "Chat"
    else
      session =
        Map.get(catalog_by_id, sid) ||
          if(sid == primary_sid, do: primary_session)

      branch = if session, do: CatalogState.branch(session, cid)
      branch_title = branch && branch.title

      has_custom_branch_title? =
        is_binary(branch_title) and branch_title not in ["", "Original branch", "Branch"]

      if sid == primary_sid do
        cond do
          has_custom_branch_title? -> branch_title
          cid != "1" -> "##{cid}"
          true -> "Chat"
        end
      else
        session_name = PageTitle.session(session, sid)

        cond do
          has_custom_branch_title? -> "#{session_name} · #{branch_title}"
          cid != "1" -> "#{session_name} · ##{cid}"
          true -> session_name
        end
      end
    end
  end

  defp normalize_open_position(pos) when pos in ["tab", "right", "left", "top", "bottom"], do: pos
  defp normalize_open_position(_), do: "tab"

  defp maybe_put_chat_anchor(args, workspace) do
    cond do
      H.WorkspaceLayout.Tree.tiled_pane?(workspace["root"], "chat") ->
        Map.put(args, "relative_to", "chat")

      chat_id = find_first_tiled_chat(workspace) ->
        Map.put(args, "relative_to", chat_id)

      true ->
        args
    end
  end

  defp find_first_tiled_chat(workspace) do
    panes = workspace["panes"] || %{}
    tiled_ids = H.WorkspaceLayout.Tree.tiled_pane_ids(workspace["root"])

    Enum.find(tiled_ids, fn id ->
      match?(%{"kind" => "chat"}, Map.get(panes, id))
    end)
  end

  defp has_any_chat_pane?(panes) when is_map(panes) do
    Enum.any?(panes, fn {_id, pane} -> pane["kind"] == "chat" end)
  end

  defp find_matching_open_chat_id(%{"panes" => panes} = workspace, sid, cid)
       when is_map(panes) and is_binary(sid) and sid != "" do
    resolved_cid = cid || "1"
    active_id = workspace["active_pane_id"]

    cond do
      is_binary(active_id) and chat_pane_matches?(Map.get(panes, active_id), sid, resolved_cid) ->
        active_id

      chat_pane_matches?(Map.get(panes, "chat"), sid, resolved_cid) and
          pane_visible?(workspace, "chat") ->
        "chat"

      visible_id =
          Enum.find_value(panes, fn {id, pane} ->
            if chat_pane_matches?(pane, sid, resolved_cid) and pane_visible?(workspace, id),
              do: id
          end) ->
        visible_id

      chat_pane_matches?(Map.get(panes, "chat"), sid, resolved_cid) ->
        "chat"

      true ->
        Enum.find_value(panes, fn
          {id, pane} -> if chat_pane_matches?(pane, sid, resolved_cid), do: id
        end)
    end
  end

  defp find_matching_open_chat_id(_ws, _sid, _cid), do: nil

  defp resolve_any_chat_pane_id(%{"panes" => panes}) when is_map(panes) do
    if Map.has_key?(panes, "chat") do
      "chat"
    else
      Enum.find_value(panes, fn
        {id, %{"kind" => "chat"}} -> id
        _ -> nil
      end)
    end
  end

  defp resolve_any_chat_pane_id(_), do: nil
end
