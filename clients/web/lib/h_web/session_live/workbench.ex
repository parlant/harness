defmodule HWeb.SessionLive.Workbench do
  @moduledoc """
  Dynamic workbench state projection, preset management, optimistic layout
  updates, and `"workspace"` command dispatch for `HWeb.SessionLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  alias H.{Schema, WorkspaceLayout, WorkspacePresets}
  alias HWeb.{Backend, CatalogState, PageTitle, ReviewPath}
  alias HWeb.SessionLive.{Commands, State}

  @valid_inbox_scopes ~w(folder all)
  @valid_inbox_modes ~w(all inbox attention running archived)
  @preserved_entry_pane_kinds ~w(settings agent_settings)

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
  @spec pane_visible?(map() | nil, String.t()) :: boolean()
  def pane_visible?(%{"root" => root, "floating" => floating}, pane_id) when is_binary(pane_id) do
    pane_id in H.WorkspaceLayout.Tree.active_tiled_pane_ids(root) or
      Enum.any?(floating || [], &(&1["pane_id"] == pane_id))
  end

  def pane_visible?(_workspace, _pane_id), do: false

  @doc "Re-streams primary chat entries when `\"chat\"` transitions from hidden tab to visible."
  @spec maybe_restream_primary_chat(Phoenix.LiveView.Socket.t(), map() | nil, map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def maybe_restream_primary_chat(socket, prev_ws, next_ws) do
    if not Map.get(socket.assigns, :embedded_pane?, false) and
         not pane_visible?(prev_ws, "chat") and pane_visible?(next_ws, "chat") do
      State.restream_entries(socket)
    else
      socket
    end
  end

  @doc "Returns resolved display titles (`%{pane_id => title}`) for open panes, naming chat panes by session/branch."
  @spec pane_titles(map(), map(), map() | nil, {String.t(), String.t()}) :: %{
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

      if sid == socket.assigns.session_id and cid == socket.assigns.conversation_id do
        {:noreply, focus_primary_chat(socket)}
      else
        position = normalize_open_position(Schema.get_field(params, :position))

        args =
          %{
            "action" => "open_pane",
            "kind" => "chat",
            "position" => position,
            "params" => %{"session_id" => sid, "conversation_id" => cid}
          }
          |> maybe_put_chat_anchor(socket.assigns.workspace)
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
    if Map.has_key?(socket.assigns.workspace["panes"] || %{}, pane_id) do
      execute_workspace_action(socket, %{
        "action" => "update_pane_params",
        "pane_id" => pane_id,
        "params" => %{"session_id" => session_id, "conversation_id" => conversation_id}
      })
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
      args = %{
        "action" => "open_pane",
        "kind" => "file_preview",
        "pane_id" => "preview",
        "title" => Path.basename(next_file),
        "position" => "right",
        "relative_to" => "chat",
        "params" => %{
          "path" => next_file,
          "source" => "working",
          "readonly" => true
        }
      }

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
    files_args = %{
      "action" => "open_pane",
      "kind" => "file_browser",
      "pane_id" => "files",
      "position" => "left",
      "relative_to" => "chat",
      "ratio" => 0.24,
      "focus" => false
    }

    preview_args = %{
      "action" => "open_pane",
      "kind" => "file_preview",
      "pane_id" => "preview",
      "position" => "right",
      "relative_to" => "chat",
      "focus" => true
    }

    prev_ws = socket.assigns.workspace

    with {:ok, ws1} <- WorkspaceLayout.apply_action(prev_ws, files_args),
         {:ok, ws2} <- WorkspaceLayout.apply_action(ws1, preview_args) do
      socket =
        socket
        |> assign(workspace: ws2, error_banner: nil)
        |> State.sync_derived_assigns()
        |> maybe_restream_primary_chat(prev_ws, ws2)

      persist_workspace_command(socket, %{"action" => "set_layout", "layout" => ws2})
      {:noreply, socket}
    else
      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, reason)}
    end
  end

  @doc "Opens or updates the primary `\"preview\"` (`file_preview`) pane for a workspace-relative `path`."
  @spec open_preview_file(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_preview_file(socket, path) when is_binary(path) do
    args = %{
      "action" => "open_pane",
      "kind" => "file_preview",
      "pane_id" => "preview",
      "title" => Path.basename(path),
      "position" => "right",
      "relative_to" => "chat",
      "params" => %{
        "path" => path,
        "source" => "working",
        "readonly" => false
      }
    }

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

    args = %{
      "action" => "open_pane",
      "kind" => "file_preview",
      "pane_id" => "preview",
      "title" => Path.basename(path),
      "position" => "right",
      "relative_to" => "chat",
      "params" => pane_params
    }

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
    active_kind = get_in(ws, ["panes", active_id, "kind"])

    if active_kind in @preserved_entry_pane_kinds do
      socket
    else
      focus_primary_chat(socket)
    end
  end

  @doc "Focuses the primary `\"chat\"` pane (activating its tab if hidden) when not already active and visible."
  @spec focus_primary_chat(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def focus_primary_chat(%{assigns: %{embedded_pane?: true}} = socket), do: socket

  def focus_primary_chat(socket) do
    ws = socket.assigns.workspace

    case resolve_primary_chat_pane_id(ws) do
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
          {:ok, next_ws} ->
            socket =
              socket
              |> assign(workspace: next_ws, error_banner: nil)
              |> State.sync_derived_assigns()
              |> maybe_restream_primary_chat(prev_ws, next_ws)

            persist_workspace_command(socket, %{
              "action" => "apply_preset",
              "preset_id" => preset_id
            })

            {:noreply, socket}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, reason)}
        end
    end
  end

  def handle_event("wb_reset_layout", _params, socket) do
    execute_workspace_action(socket, %{"action" => "reset"})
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

  @doc false
  def persist_command_async(session_id, envelope, lv_pid) do
    case Backend.execute_command(session_id, envelope) do
      {:ok, _receipt} -> :ok
      {:error, {:bad_request, "command:" <> _}} -> :ok
      {:error, reason} -> send(lv_pid, {:workspace_persist_error, reason})
    end
  end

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
      {:ok, next_ws} ->
        socket =
          socket
          |> assign(workspace: next_ws, error_banner: nil)
          |> State.sync_derived_assigns()
          |> maybe_restream_primary_chat(prev_ws, next_ws)

        persist_workspace_command(socket, args)
        {:ok, socket}

      {:error, reason} ->
        {:error, assign(socket, :error_banner, reason)}
    end
  end

  defp persist_workspace_command(socket, args) do
    if connected?(socket) and not CatalogState.archived?(socket.assigns.session) do
      sid = socket.assigns.session_id
      envelope = Commands.build_envelope(socket, "workspace", args, nil)

      if async_persist?(socket) do
        _ =
          Task.Supervisor.start_child(
            HWeb.TaskSupervisor,
            __MODULE__,
            :persist_command_async,
            [sid, envelope, self()]
          )

        :ok
      else
        case Backend.execute_command(sid, envelope) do
          {:ok, _receipt} -> :ok
          {:error, {:bad_request, "command:" <> _}} -> :ok
          {:error, reason} -> send(self(), {:workspace_persist_error, reason})
        end
      end
    else
      :ok
    end
  end

  defp async_persist?(socket) do
    not is_nil(Process.whereis(HWeb.TaskSupervisor)) and
      (Backend.impl() == HWeb.Backend.HTTP or socket.assigns.run_active?)
  end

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
    params = pane["params"] || %{}
    sid = State.non_empty(params["session_id"]) || primary_sid

    cid =
      case State.non_empty(params["conversation_id"]) do
        nil -> if(sid == primary_sid, do: primary_cid, else: "1")
        explicit -> Commands.normalize_cid(explicit)
      end

    session =
      Map.get(catalog_by_id, sid) ||
        if(sid == primary_sid, do: primary_session)

    session_name = PageTitle.session(session, sid)
    branch = if session, do: CatalogState.branch(session, cid)
    branch_title = branch && branch.title

    cond do
      is_binary(branch_title) and branch_title not in ["", "Original branch", "Branch"] ->
        "#{session_name} · #{branch_title}"

      cid != "1" ->
        "#{session_name} · ##{cid}"

      true ->
        session_name
    end
  end

  defp normalize_open_position(pos) when pos in ["tab", "right", "left", "top", "bottom"], do: pos
  defp normalize_open_position(_), do: "tab"

  defp maybe_put_chat_anchor(args, workspace) do
    if H.WorkspaceLayout.Tree.tiled_pane?(workspace["root"], "chat"),
      do: Map.put(args, "relative_to", "chat"),
      else: args
  end

  defp resolve_primary_chat_pane_id(%{"panes" => panes}) when is_map(panes) do
    if Map.has_key?(panes, "chat") do
      "chat"
    else
      Enum.find_value(panes, fn
        {id, %{"kind" => "chat"}} -> id
        _ -> nil
      end)
    end
  end

  defp resolve_primary_chat_pane_id(_), do: nil
end
