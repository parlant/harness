defmodule HWeb.SessionLive.Workbench do
  @moduledoc """
  Dynamic workbench state projection, preset management, and `"workspace"`
  command dispatch for `HWeb.SessionLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias H.{WorkspaceLayout, WorkspacePresets}
  alias HWeb.{Backend, ReviewPath}
  alias HWeb.SessionLive.{Commands, State}

  @url_review_pane_id "url-review"

  @doc "Returns the initial preset catalog (`%{default_preset_id, presets}`)."
  @spec load_presets() :: %{default_preset_id: String.t(), presets: [map()]}
  def load_presets do
    case Backend.list_workspace_presets() do
      {:ok, %{default_preset_id: default_id, presets: presets}} when is_list(presets) ->
        %{default_preset_id: default_id, presets: presets}

      _ ->
        %{default_preset_id: "default-chat", presets: WorkspacePresets.builtin_presets()}
    end
  end

  @doc """
  Computes the effective workspace layout for rendering, overlaying an
  ephemeral read-only URL `?file=...` review pane when `review_file` is active.
  """
  @spec effective_workspace(map(), String.t() | nil) :: map()
  def effective_workspace(workspace, nil), do: WorkspaceLayout.from_doc(workspace)

  def effective_workspace(workspace, review_file) when is_binary(review_file) do
    base = WorkspaceLayout.from_doc(workspace)

    if ReviewPath.valid?(review_file) do
      pane = %{
        "id" => @url_review_pane_id,
        "kind" => "file_preview",
        "title" => "File review",
        "closable" => true,
        "params" => %{
          "path" => review_file,
          "source" => "working",
          "readonly" => true,
          "url_review" => true
        }
      }

      next_root = %{
        "type" => "split",
        "id" => "split-url-review",
        "direction" => "row",
        "ratio" => 0.54,
        "first" => base["root"],
        "second" => %{
          "type" => "pane",
          "id" => "leaf-" <> @url_review_pane_id,
          "pane_id" => @url_review_pane_id
        }
      }

      base
      |> Map.put("panes", Map.put(base["panes"], @url_review_pane_id, pane))
      |> Map.put("root", next_root)
    else
      base
    end
  end

  @doc "Finds the open `\"sidebar\"` pane ID in `workspace`, or `nil` when closed."
  @spec open_sidebar_pane_id(map()) :: String.t() | nil
  def open_sidebar_pane_id(%{"panes" => panes}) when is_map(panes) do
    Enum.find_value(panes, fn
      {id, %{"kind" => "sidebar"}} -> id
      _ -> nil
    end)
  end

  def open_sidebar_pane_id(_), do: nil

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

  @doc "Dispatches a `\"wb_*\"` UI event from `SessionLive`."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("wb_open_pane", params, socket) when is_map(params) do
    args = build_open_pane_args(params)
    execute_workspace_action(socket, args)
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
      %{
        "action" => "move_pane",
        "pane_id" => pane_id,
        "target_pane_id" => target_id,
        "side" => side
      }
      |> maybe_put_float("ratio", params["ratio"])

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
    if pane_id == @url_review_pane_id do
      {:noreply, socket}
    else
      execute_workspace_action(socket, %{"action" => "focus_pane", "pane_id" => pane_id})
    end
  end

  def handle_event("wb_apply_preset", %{"preset_id" => preset_id}, socket)
      when is_binary(preset_id) do
    args = %{"action" => "apply_preset", "preset_id" => preset_id}
    envelope = Commands.build_envelope(socket, "workspace", args, nil)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} ->
        {:noreply, apply_local_preset(socket, preset_id)}

      {:error, {:bad_request, "command:" <> _}} ->
        {:noreply, apply_local_preset(socket, preset_id)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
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
         socket
         |> assign(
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
         socket
         |> assign(
           workspace_presets: load_presets(),
           error_banner: nil,
           info_banner: "Deleted layout preset #{deleted_id}."
         )}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @doc "Opens or updates the primary `\"file_preview\"` pane when a file is selected in a file browser."
  @spec open_file_from_browser(Phoenix.LiveView.Socket.t(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def open_file_from_browser(socket, %{path: path} = payload) when is_binary(path) do
    pane_params =
      %{
        "path" => path,
        "source" => Map.get(payload, :source) || "working",
        "changed" => Map.get(payload, :changed?) == true,
        "deleted" => Map.get(payload, :deleted?) == true
      }
      |> State.maybe_put("alternate_source", Map.get(payload, :alternate_source))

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

  defp execute_workspace_action(socket, args) do
    envelope = Commands.build_envelope(socket, "workspace", args, nil)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} ->
        {:noreply, apply_local_action(socket, args)}

      {:error, {:bad_request, "command:" <> _}} ->
        case WorkspaceLayout.apply_action(socket.assigns.workspace, args) do
          {:ok, ws} ->
            {:noreply,
             socket
             |> assign(workspace: ws, error_banner: nil)
             |> State.sync_derived_assigns()}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, reason)}
        end

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp apply_local_action(socket, args) do
    next_ws =
      case WorkspaceLayout.apply_action(socket.assigns.workspace, args) do
        {:ok, ws} -> ws
        {:error, _} -> socket.assigns.workspace
      end

    socket
    |> assign(workspace: next_ws, error_banner: nil)
    |> State.sync_derived_assigns()
  end

  defp apply_local_preset(socket, preset_id) do
    preset = Enum.find(socket.assigns.workspace_presets.presets, &(&1["id"] == preset_id))

    next_ws =
      case preset && WorkspaceLayout.apply_preset(socket.assigns.workspace, preset) do
        {:ok, ws} -> ws
        _ -> socket.assigns.workspace
      end

    socket
    |> assign(workspace: next_ws, error_banner: nil)
    |> State.sync_derived_assigns()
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
end
