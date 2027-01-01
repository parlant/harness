defmodule H.Tools.Workspace do
  @moduledoc """
  Workbench-backed tool (`name: "workspace"`) for inspecting and arranging
  the dynamic 2D workbench UI layout (tiled splits, floating panes, and
  reusable presets).

  `mutating?/0` returns `false` because workbench layout changes target the
  standalone `H.Workbench` service and never contend on a filesystem
  `H.WorkspaceLease`.
  """

  @behaviour H.Tool

  alias H.{Schema, Workbench}

  @pane_id_pattern "^[a-zA-Z0-9][a-zA-Z0-9:._-]{0,63}$"
  @preset_id_pattern "^[a-z0-9][a-z0-9._-]{0,63}$"
  @pane_kinds ~w(chat sidebar conversations inbox workspaces file_browser file_preview artifact extension settings agent_settings tool_inspection session_tree slash_help)
  @arrange_actions ~w(move_pane swap_panes tab_pane activate_tab resize_split float_pane dock_pane focus_pane apply_preset reset)

  @impl true
  def name, do: "workspace"

  @impl true
  def description do
    "Inspect or arrange the session UI workspace layout (get, open_pane, close_pane, or arrange panes/splits/presets). Pass relative workspace paths for file_preview panes."
  end

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{
        "op" => %{"type" => "string", "enum" => ["get", "open_pane", "close_pane", "arrange"]},
        "kind" => %{"type" => "string", "enum" => @pane_kinds},
        "pane_id" => %{"type" => "string", "pattern" => @pane_id_pattern},
        "new_pane" => %{"type" => "boolean"},
        "title" => %{"type" => "string", "maxLength" => 120},
        "target" => %{"type" => "string", "enum" => ["tile", "float"]},
        "position" => %{"type" => "string", "enum" => ["left", "right", "top", "bottom", "tab"]},
        "relative_to" => %{"type" => "string", "pattern" => @pane_id_pattern},
        "ratio" => %{"type" => "number", "minimum" => 0.15, "maximum" => 0.85},
        "index" => %{"type" => "integer", "minimum" => 0, "maximum" => 16},
        "focus" => %{"type" => "boolean"},
        "path" => %{"type" => "string", "minLength" => 1, "maxLength" => 1024},
        "params" => %{"type" => "object"},
        "action" => %{"type" => "string", "enum" => @arrange_actions},
        "target_pane_id" => %{"type" => "string", "pattern" => @pane_id_pattern},
        "side" => %{"type" => "string", "enum" => ["left", "right", "top", "bottom"]},
        "split_id" => %{"type" => "string", "pattern" => @pane_id_pattern},
        "preset_id" => %{"type" => "string", "pattern" => @preset_id_pattern},
        "x" => %{"type" => "integer", "minimum" => 0, "maximum" => 10_000},
        "y" => %{"type" => "integer", "minimum" => 0, "maximum" => 10_000},
        "w" => %{"type" => "integer", "minimum" => 240, "maximum" => 4000},
        "h" => %{"type" => "integer", "minimum" => 180, "maximum" => 4000}
      },
      "required" => ["op"],
      "additionalProperties" => false
    }
  end

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(args, context) when is_map(args) and is_map(context) do
    with {:ok, request} <- build_request(args),
         {:ok, result} <- dispatch_to_workbench(request, context) do
      format_success(request.op, result)
    else
      {:error, diagnostic, message} ->
        error_output(diagnostic, message)
    end
  end

  @impl true
  def execute(_args, _context) do
    error_output("invalid_arguments", "Workspace tool arguments and context must be maps.")
  end

  # Private helpers

  defp build_request(%{"op" => "get"}) do
    {:ok, %{op: "get"}}
  end

  defp build_request(%{"op" => "open_pane"} = args) do
    with {:ok, params} <- normalize_open_pane_params(args) do
      action_args =
        args
        |> Map.take([
          "kind",
          "pane_id",
          "new_pane",
          "title",
          "target",
          "position",
          "relative_to",
          "ratio",
          "focus",
          "x",
          "y",
          "w",
          "h"
        ])
        |> Map.put("action", "open_pane")
        |> Map.put("params", params)

      {:ok, %{op: "open_pane", action_args: action_args}}
    end
  end

  defp build_request(%{"op" => "close_pane", "pane_id" => pane_id}) when is_binary(pane_id) do
    {:ok, %{op: "close_pane", action_args: %{"action" => "close_pane", "pane_id" => pane_id}}}
  end

  defp build_request(%{"op" => "close_pane"}) do
    {:error, "invalid_arguments", "pane_id is required for close_pane."}
  end

  defp build_request(%{"op" => "arrange", "action" => action} = args)
       when action in @arrange_actions do
    action_args =
      Map.take(args, [
        "action",
        "pane_id",
        "target_pane_id",
        "side",
        "split_id",
        "ratio",
        "index",
        "focus",
        "preset_id",
        "x",
        "y",
        "w",
        "h"
      ])

    {:ok, %{op: "arrange", action_args: action_args}}
  end

  defp build_request(%{"op" => "arrange"}) do
    {:error, "invalid_arguments", "action is required for arrange."}
  end

  defp build_request(_args) do
    {:error, "invalid_arguments", "op must be one of get, open_pane, close_pane, arrange."}
  end

  defp normalize_open_pane_params(args) do
    with {:ok, raw_params} <- fetch_optional_object(args, "params") do
      maybe_normalize_preview_path(args, raw_params)
    end
  end

  defp fetch_optional_object(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, %{}}
      obj when is_map(obj) and not is_struct(obj) -> {:ok, obj}
      _ -> {:error, "invalid_arguments", "#{key} must be a JSON object."}
    end
  end

  defp maybe_normalize_preview_path(args, raw_params) do
    if args["kind"] == "file_preview" or is_binary(Map.get(args, "path")) do
      case Map.get(args, "path") || Map.get(raw_params, "path") do
        nil ->
          {:ok, raw_params}

        path ->
          case normalize_safe_relative_path(path) do
            {:ok, safe_path} -> {:ok, Map.put(raw_params, "path", safe_path)}
            {:error, msg} -> {:error, "invalid_path", msg}
          end
      end
    else
      {:ok, raw_params}
    end
  end

  defp normalize_safe_relative_path(path) when is_binary(path) do
    cleaned = strip_leading_dot_slash(String.trim(path))

    cond do
      cleaned == "" ->
        {:error, "file_preview path must be a non-empty relative path."}

      not String.valid?(cleaned) or String.contains?(cleaned, [<<0>>, "\\"]) ->
        {:error, "file_preview path contains invalid characters."}

      String.starts_with?(cleaned, "/") or cleaned == "~" or String.starts_with?(cleaned, "~/") ->
        {:error, "file_preview path must be relative to the workspace root."}

      true ->
        segments = String.split(cleaned, "/")

        if Enum.any?(segments, &(&1 in ["", ".", ".."])) do
          {:error, "file_preview path must not contain '.' or '..' traversal segments."}
        else
          {:ok, Enum.join(segments, "/")}
        end
    end
  end

  defp normalize_safe_relative_path(_), do: {:error, "file_preview path must be a string."}

  defp strip_leading_dot_slash("./" <> rest), do: strip_leading_dot_slash(rest)
  defp strip_leading_dot_slash(other), do: other

  defp dispatch_to_workbench(request, context) do
    server = Map.get(context, :workbench_server)

    cond do
      is_function(Map.get(context, :workspace_call), 1) ->
        context.workspace_call.(request)

      workbench_available?(server) ->
        req =
          request
          |> maybe_put(:session_id, Map.get(context, :session_id))
          |> maybe_put(:conversation_id, Map.get(context, :conversation_id))
          |> maybe_put(:workbench_id, Map.get(context, :workbench_id))

        Workbench.execute_tool(server, req)

      true ->
        {:error, "workspace_unavailable",
         "Workspace layout tool requires a running workbench service."}
    end
  catch
    :exit, _ ->
      {:error, "workspace_unavailable", "Workbench service is no longer available."}
  end

  defp workbench_available?(nil), do: false
  defp workbench_available?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp workbench_available?(name) when is_atom(name), do: not is_nil(Process.whereis(name))
  defp workbench_available?(_other), do: true

  defp format_success(op, %{"workspace" => ws} = result) do
    floating_ids = MapSet.new(ws["floating"] || [], & &1["pane_id"])

    pane_ids =
      ws["panes"]
      |> Map.keys()
      |> Enum.sort()

    panes =
      Enum.map(pane_ids, fn id ->
        pane = Map.fetch!(ws["panes"], id)

        %{
          "id" => pane["id"],
          "kind" => pane["kind"],
          "title" => pane["title"],
          "floating" => MapSet.member?(floating_ids, id)
        }
      end)

    details =
      %{
        "op" => op,
        "active_pane_id" => ws["active_pane_id"],
        "preset_id" => ws["preset_id"],
        "pane_ids" => pane_ids,
        "panes" => panes,
        "open_count" => map_size(ws["panes"]),
        "floating_count" => length(ws["floating"] || []),
        "workspace" => ws
      }
      |> maybe_put("default_preset_id", Map.get(result, "default_preset_id"))
      |> maybe_put("presets", Map.get(result, "presets"))

    summary_payload =
      details
      |> Map.take([
        "active_pane_id",
        "preset_id",
        "pane_ids",
        "panes",
        "open_count",
        "floating_count",
        "default_preset_id",
        "presets"
      ])
      |> Schema.to_json_map()

    {:ok,
     %{
       content: [%{"type" => "text", "text" => JSON.encode!(summary_payload)}],
       details: details,
       is_error: false,
       diagnostic: nil
     }}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp error_output(diagnostic, message) do
    {:error,
     %{
       content: [%{"type" => "text", "text" => message}],
       details: %{},
       is_error: true,
       diagnostic: diagnostic
     }}
  end
end
