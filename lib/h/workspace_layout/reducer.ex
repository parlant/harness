defmodule H.WorkspaceLayout.Reducer do
  @moduledoc false

  alias H.WorkspaceLayout.{Tree, Validation}

  @default_float_w 640
  @default_float_h 480

  @spec apply_action(term(), term()) :: {:ok, map()} | {:error, String.t()}
  def apply_action(layout, action_map) when is_map(layout) and is_map(action_map) do
    with {:ok, current} <- Validation.validate(layout),
         {:ok, action} <- Validation.validate_action_args(action_map) do
      reduce_action(current, action)
    end
  end

  def apply_action(_layout, _action), do: {:error, "invalid layout or action"}

  # Action reducers

  defp reduce_action(_layout, %{action: "reset"}), do: {:ok, Validation.default()}
  defp reduce_action(_layout, %{action: "set_layout", layout: next}), do: {:ok, next}

  defp reduce_action(layout, %{action: "open_pane"} = args) do
    with {:ok, pane_id, kind} <- resolve_open_pane_identity(layout, args) do
      if Map.has_key?(layout["panes"], pane_id) do
        update_existing_open_pane(layout, pane_id, args)
      else
        insert_new_pane(layout, pane_id, kind, args)
      end
    end
  end

  defp reduce_action(layout, %{action: "close_pane", pane_id: pane_id}) do
    with {:ok, pane} <- fetch_open_pane(layout, pane_id),
         :ok <- ensure_closable_pane(pane) do
      sibling_tab = Tree.find_sibling_tab(layout["root"], pane_id)
      {next_root, next_floating} = remove_pane_from_regions(layout, pane_id)
      next_panes = layout["panes"] |> Map.delete(pane_id) |> Validation.normalize_chat_closable()
      {next_root, next_floating} = ensure_tiled_fallback(next_root, next_floating)

      next_active =
        cond do
          map_size(next_panes) == 0 ->
            nil

          layout["active_pane_id"] == pane_id ->
            sibling_tab || pick_fallback_active_pane(next_root, next_floating)

          true ->
            layout["active_pane_id"]
        end

      layout
      |> Map.merge(%{
        "preset_id" => nil,
        "active_pane_id" => next_active,
        "panes" => next_panes,
        "root" => next_root,
        "floating" => next_floating
      })
      |> Validation.validate()
    end
  end

  defp reduce_action(
         layout,
         %{action: "move_pane", pane_id: pane_id, target_pane_id: target_id} = args
       ) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id),
         :ok <- ensure_pane_tiled(layout["root"], target_id) do
      case Tree.resolve_move_anchor(layout["root"], pane_id, target_id) do
        :noop ->
          {:ok, layout}

        {:ok, anchor_id} ->
          {collapsed_root, next_floating} = remove_pane_from_regions(layout, pane_id)

          with {:ok, next_root} <-
                 Tree.place_tiled_pane(collapsed_root, anchor_id, pane_id, args.side, args.ratio) do
            layout
            |> Map.merge(%{"preset_id" => nil, "root" => next_root, "floating" => next_floating})
            |> Validation.validate()
          end
      end
    end
  end

  defp reduce_action(layout, %{action: "swap_panes", pane_id: pane_a, target_pane_id: pane_b}) do
    with :ok <- ensure_pane_tiled(layout["root"], pane_a),
         :ok <- ensure_pane_tiled(layout["root"], pane_b) do
      if pane_a == pane_b do
        {:ok, layout}
      else
        next_root = Tree.swap_leaf_panes(layout["root"], pane_a, pane_b)

        layout
        |> Map.merge(%{"preset_id" => nil, "root" => next_root})
        |> Validation.validate()
      end
    end
  end

  defp reduce_action(
         layout,
         %{action: "tab_pane", pane_id: pane_id, target_pane_id: target_id} = args
       ) do
    index = Map.get(args, :index)

    with {:ok, _pane} <- fetch_open_pane(layout, pane_id),
         :ok <- ensure_pane_tiled(layout["root"], target_id) do
      next_active = if args.focus, do: pane_id, else: layout["active_pane_id"]

      if Tree.same_tiled_leaf?(layout["root"], pane_id, target_id) do
        next_root = Tree.reorder_leaf_tab(layout["root"], pane_id, target_id, index)

        layout
        |> Map.merge(%{
          "preset_id" => nil,
          "active_pane_id" => next_active,
          "root" => next_root
        })
        |> Validation.validate()
      else
        {collapsed_root, next_floating} = remove_pane_from_regions(layout, pane_id)
        next_root = Tree.add_tab_to_leaf(collapsed_root, target_id, pane_id, index)

        layout
        |> Map.merge(%{
          "preset_id" => nil,
          "active_pane_id" => next_active,
          "root" => next_root,
          "floating" => next_floating
        })
        |> Validation.validate()
      end
    end
  end

  defp reduce_action(layout, %{action: "activate_tab", pane_id: pane_id, focus: focus}) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id) do
      cond do
        floating_pane?(layout["floating"], pane_id) and focus ->
          {:ok, focus_pane(layout, pane_id)}

        floating_pane?(layout["floating"], pane_id) ->
          {:ok, layout}

        true ->
          next_root = Tree.activate_leaf_tab(layout["root"], pane_id)
          next_active = if focus, do: pane_id, else: layout["active_pane_id"]

          Validation.validate(%{layout | "root" => next_root, "active_pane_id" => next_active})
      end
    end
  end

  defp reduce_action(layout, %{action: "resize_split", split_id: split_id, ratio: ratio}) do
    case Tree.update_split_ratio(layout["root"], split_id, ratio) do
      {:ok, next_root} -> layout |> Map.put("root", next_root) |> Validation.validate()
      :not_found -> {:error, "split #{split_id} not found"}
    end
  end

  defp reduce_action(layout, %{action: "float_pane", pane_id: pane_id} = args) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id) do
      if floating_pane?(layout["floating"], pane_id) do
        next_floating = update_floating_geometry(layout["floating"], pane_id, args)

        layout
        |> Map.merge(%{"active_pane_id" => pane_id, "floating" => next_floating})
        |> Validation.validate()
      else
        float_tiled_pane(layout, pane_id, args)
      end
    end
  end

  defp reduce_action(layout, %{action: "dock_pane", pane_id: pane_id} = args) do
    target_id = Map.get(args, :target_pane_id)

    with {:ok, _pane} <- fetch_open_pane(layout, pane_id),
         :ok <- ensure_pane_floating(layout["floating"], pane_id),
         :ok <- validate_optional_tiled_target(layout["root"], target_id),
         {:ok, next_root} <-
           Tree.place_tiled_pane(layout["root"], target_id, pane_id, args.side, args.ratio) do
      next_floating = Enum.reject(layout["floating"], &(&1["pane_id"] == pane_id))

      layout
      |> Map.merge(%{
        "preset_id" => nil,
        "active_pane_id" => pane_id,
        "root" => next_root,
        "floating" => next_floating
      })
      |> Validation.validate()
    end
  end

  defp reduce_action(layout, %{action: "focus_pane", pane_id: pane_id}) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id) do
      {:ok, focus_pane(layout, pane_id)}
    end
  end

  defp reduce_action(layout, %{action: "update_pane_params", pane_id: pane_id} = args) do
    params_mode = if args.replace_params, do: :replace, else: :merge

    with {:ok, updated_layout} <- update_pane_entry(layout, pane_id, args, params_mode) do
      Validation.validate(updated_layout)
    end
  end

  # open_pane and pane update helpers

  defp float_tiled_pane(layout, pane_id, args) do
    max_floating = Validation.max_floating()

    cond do
      length(Tree.tiled_pane_ids(layout["root"])) <= 1 ->
        {:error, "at least one pane must remain tiled"}

      length(layout["floating"]) >= max_floating ->
        {:error, "maximum floating window limit (#{max_floating}) reached"}

      true ->
        next_root = Tree.remove_leaf(layout["root"], pane_id)
        entry = build_floating_entry(layout["floating"], pane_id, args)

        layout
        |> Map.merge(%{
          "preset_id" => nil,
          "active_pane_id" => pane_id,
          "root" => next_root,
          "floating" => layout["floating"] ++ [entry]
        })
        |> Validation.validate()
    end
  end

  defp resolve_open_pane_identity(layout, args) do
    explicit_id = Map.get(args, :pane_id)
    kind = Map.get(args, :kind)

    cond do
      is_binary(explicit_id) and Map.has_key?(layout["panes"], explicit_id) ->
        existing_kind = layout["panes"][explicit_id]["kind"]

        if is_nil(kind) or kind == existing_kind,
          do: {:ok, explicit_id, existing_kind},
          else: {:error, "pane #{explicit_id} already exists with kind #{existing_kind}"}

      is_binary(explicit_id) and is_binary(kind) ->
        {:ok, explicit_id, kind}

      is_binary(explicit_id) ->
        {:error, "kind is required when opening a new pane"}

      is_binary(kind) ->
        default_pane_id(layout, kind, args.params, args.new_pane)

      true ->
        {:error, "kind is required"}
    end
  end

  defp default_pane_id(layout, "chat", %{"session_id" => sid} = params, new?)
       when is_binary(sid) and sid != "" do
    cid =
      case Map.get(params, "conversation_id") do
        c when is_binary(c) and c != "" -> c
        c when is_integer(c) and c > 0 -> Integer.to_string(c)
        _ -> nil
      end

    raw_candidate =
      if is_binary(cid) and cid != "1",
        do: "chat:#{sid}:#{cid}",
        else: "chat:#{sid}"

    candidate =
      if Validation.valid_pane_id?(raw_candidate) do
        raw_candidate
      else
        digest =
          :crypto.hash(:sha256, raw_candidate)
          |> Base.encode16(case: :lower)
          |> binary_part(0, 12)

        "chat:" <> digest
      end

    id =
      if new? and Map.has_key?(layout["panes"], candidate),
        do: next_indexed_pane_id(layout["panes"], candidate),
        else: candidate

    {:ok, id, "chat"}
  end

  defp default_pane_id(_layout, "chat", _params, false), do: {:ok, "chat", "chat"}

  defp default_pane_id(layout, "chat", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "chat"), "chat"}

  defp default_pane_id(_layout, "sidebar", _params, _new?), do: {:ok, "sidebar", "sidebar"}

  defp default_pane_id(_layout, "conversations", _params, false),
    do: {:ok, "conversations", "conversations"}

  defp default_pane_id(layout, "conversations", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "conversations"), "conversations"}

  defp default_pane_id(_layout, "inbox", _params, false), do: {:ok, "inbox", "inbox"}

  defp default_pane_id(layout, "inbox", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "inbox"), "inbox"}

  defp default_pane_id(_layout, "workspaces", _params, false),
    do: {:ok, "workspaces", "workspaces"}

  defp default_pane_id(layout, "workspaces", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "workspaces"), "workspaces"}

  defp default_pane_id(_layout, "file_browser", _params, _new?),
    do: {:ok, "files", "file_browser"}

  defp default_pane_id(_layout, "file_preview", _params, false),
    do: {:ok, "preview", "file_preview"}

  defp default_pane_id(layout, "file_preview", params, true) do
    candidate =
      case Map.get(params, "path") do
        path when is_binary(path) and path != "" ->
          digest = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower) |> binary_part(0, 8)
          "preview:" <> digest

        _ ->
          next_indexed_pane_id(layout["panes"], "preview")
      end

    id =
      if Map.has_key?(layout["panes"], candidate),
        do: next_indexed_pane_id(layout["panes"], candidate),
        else: candidate

    {:ok, id, "file_preview"}
  end

  defp default_pane_id(_layout, "settings", _params, false),
    do: {:ok, "settings", "settings"}

  defp default_pane_id(layout, "settings", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "settings"), "settings"}

  defp default_pane_id(_layout, "agent_settings", _params, false),
    do: {:ok, "agent-options", "agent_settings"}

  defp default_pane_id(layout, "agent_settings", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "agent-options"), "agent_settings"}

  defp default_pane_id(_layout, "tool_inspection", _params, _new?),
    do: {:ok, "tool-inspection", "tool_inspection"}

  defp default_pane_id(_layout, "session_tree", _params, _new?),
    do: {:ok, "session-tree", "session_tree"}

  defp default_pane_id(_layout, "slash_help", _params, _new?),
    do: {:ok, "slash-help", "slash_help"}

  defp default_pane_id(_layout, "artifact", params, _new?) do
    case Map.get(params, "artifact_id") do
      id when is_binary(id) and id != "" ->
        pane_id = "artifact:" <> id

        if Validation.valid_pane_id?(pane_id),
          do: {:ok, pane_id, "artifact"},
          else: {:error, "artifact_id produces invalid pane_id"}

      _ ->
        {:error, "params.artifact_id is required for artifact panes"}
    end
  end

  defp default_pane_id(_layout, "extension", params, _new?) do
    ext_id = Map.get(params, "ext_id")
    slug = Map.get(params, "pane_slug")

    if is_binary(ext_id) and ext_id != "" and is_binary(slug) and slug != "" do
      pane_id = "ext:#{ext_id}:#{slug}"

      if Validation.valid_pane_id?(pane_id),
        do: {:ok, pane_id, "extension"},
        else: {:error, "extension ext_id and pane_slug produce invalid pane_id"}
    else
      {:error, "params.ext_id and params.pane_slug are required for extension panes"}
    end
  end

  defp next_indexed_pane_id(panes, prefix) do
    Enum.find_value(2..100, fn n ->
      candidate = "#{prefix}:#{n}"

      if not Map.has_key?(panes, candidate) and Validation.valid_pane_id?(candidate),
        do: candidate
    end)
  end

  defp update_pane_entry(layout, pane_id, args, params_mode)
       when params_mode in [:merge, :replace] do
    with {:ok, pane} <- fetch_open_pane(layout, pane_id) do
      merged_params =
        case params_mode do
          :replace -> args.params
          :merge -> Map.merge(pane["params"], args.params)
        end

      with {:ok, clean_params} <- Validation.validate_params(merged_params) do
        updated_pane = pane |> Map.put("params", clean_params) |> maybe_put_title(args)
        {:ok, Map.put(layout, "panes", Map.put(layout["panes"], pane_id, updated_pane))}
      end
    end
  end

  defp update_existing_open_pane(layout, pane_id, args) do
    with {:ok, updated_layout} <- update_pane_entry(layout, pane_id, args, :merge),
         {:ok, next_layout} <- maybe_reposition_existing_pane(updated_layout, pane_id, args) do
      next_layout
      |> maybe_focus_pane(pane_id, args.focus)
      |> Validation.validate()
    end
  end

  defp maybe_reposition_existing_pane(layout, pane_id, args) do
    case {Map.get(args, :target), floating_pane?(layout["floating"], pane_id)} do
      {"float", false} ->
        reduce_action(
          layout,
          Map.merge(%{action: "float_pane", pane_id: pane_id}, Map.take(args, [:x, :y, :w, :h]))
        )

      {"tile", true} ->
        reposition_floating_to_tiled(layout, pane_id, args)

      _ ->
        {:ok, layout}
    end
  end

  defp reposition_floating_to_tiled(layout, pane_id, %{position: "tab"} = args) do
    case resolve_tab_target_id(layout, Map.get(args, :relative_to)) do
      nil ->
        reduce_action(layout, %{
          action: "dock_pane",
          pane_id: pane_id,
          side: "right",
          ratio: args.ratio
        })

      target_id ->
        reduce_action(layout, %{
          action: "tab_pane",
          pane_id: pane_id,
          target_pane_id: target_id,
          focus: args.focus
        })
    end
  end

  defp reposition_floating_to_tiled(layout, pane_id, args) do
    dock_args = %{
      action: "dock_pane",
      pane_id: pane_id,
      side: args.position,
      ratio: args.ratio
    }

    dock_args =
      if Map.has_key?(args, :relative_to),
        do: Map.put(dock_args, :target_pane_id, args.relative_to),
        else: dock_args

    reduce_action(layout, dock_args)
  end

  defp maybe_focus_pane(layout, pane_id, true), do: focus_pane(layout, pane_id)
  defp maybe_focus_pane(layout, _pane_id, false), do: layout

  defp focus_pane(layout, pane_id) do
    if floating_pane?(layout["floating"], pane_id) do
      %{
        layout
        | "active_pane_id" => pane_id,
          "floating" => bump_floating_z(layout["floating"], pane_id)
      }
    else
      %{
        layout
        | "active_pane_id" => pane_id,
          "root" => Tree.activate_leaf_tab(layout["root"], pane_id)
      }
    end
  end

  defp insert_new_pane(layout, pane_id, kind, args) do
    max_panes = Validation.max_panes()

    if map_size(layout["panes"]) >= max_panes do
      {:error, "maximum pane limit (#{max_panes}) reached"}
    else
      target = Map.get(args, :target, "tile")

      new_pane = %{
        "id" => pane_id,
        "kind" => kind,
        "title" => Map.get(args, :title) || default_pane_title(kind, args.params),
        "closable" => true,
        "params" => args.params
      }

      next_panes =
        layout["panes"] |> Map.put(pane_id, new_pane) |> Validation.normalize_chat_closable()

      insert_pane_into_target(layout, pane_id, next_panes, target, args)
    end
  end

  defp insert_pane_into_target(layout, pane_id, next_panes, "float", args) do
    max_floating = Validation.max_floating()

    if length(layout["floating"]) >= max_floating do
      {:error, "maximum floating window limit (#{max_floating}) reached"}
    else
      entry = build_floating_entry(layout["floating"], pane_id, args)
      next_active = resolve_inserted_active(layout["active_pane_id"], pane_id, args.focus)

      layout
      |> Map.merge(%{
        "preset_id" => nil,
        "active_pane_id" => next_active,
        "panes" => next_panes,
        "floating" => layout["floating"] ++ [entry]
      })
      |> Validation.validate()
    end
  end

  defp insert_pane_into_target(layout, pane_id, next_panes, "tile", %{position: "tab"} = args) do
    relative_to = Map.get(args, :relative_to)

    with :ok <- validate_optional_tiled_target(layout["root"], relative_to) do
      target_id = resolve_tab_target_id(layout, relative_to)
      next_root = Tree.add_tab_to_leaf(layout["root"], target_id, pane_id, nil)
      next_active = resolve_inserted_active(layout["active_pane_id"], pane_id, args.focus)

      layout
      |> Map.merge(%{
        "preset_id" => nil,
        "active_pane_id" => next_active,
        "panes" => next_panes,
        "root" => next_root
      })
      |> Validation.validate()
    end
  end

  defp insert_pane_into_target(layout, pane_id, next_panes, "tile", args) do
    relative_to = Map.get(args, :relative_to)

    with :ok <- validate_optional_tiled_target(layout["root"], relative_to),
         {:ok, next_root} <-
           Tree.place_tiled_pane(layout["root"], relative_to, pane_id, args.position, args.ratio) do
      next_active = resolve_inserted_active(layout["active_pane_id"], pane_id, args.focus)

      layout
      |> Map.merge(%{
        "preset_id" => nil,
        "active_pane_id" => next_active,
        "panes" => next_panes,
        "root" => next_root
      })
      |> Validation.validate()
    end
  end

  defp default_pane_title("chat", _params), do: "Chat"
  defp default_pane_title("sidebar", _params), do: "Session details"
  defp default_pane_title("conversations", _params), do: "Conversations"
  defp default_pane_title("inbox", _params), do: "Sessions"
  defp default_pane_title("workspaces", _params), do: "Workspaces"
  defp default_pane_title("file_browser", _params), do: "Files"

  defp default_pane_title("file_preview", %{"path" => path})
       when is_binary(path) and path != "",
       do: Path.basename(path)

  defp default_pane_title("file_preview", _params), do: "Preview"
  defp default_pane_title("artifact", _params), do: "Artifact"
  defp default_pane_title("extension", _params), do: "Extension"
  defp default_pane_title("settings", _params), do: "Settings"
  defp default_pane_title("agent_settings", _params), do: "Agent settings"
  defp default_pane_title("tool_inspection", _params), do: "Tool call"
  defp default_pane_title("session_tree", _params), do: "Session tree"
  defp default_pane_title("slash_help", _params), do: "Slash commands"

  # Floating & region helpers

  defp resolve_inserted_active(nil, pane_id, _focus), do: pane_id
  defp resolve_inserted_active(_current, pane_id, true), do: pane_id
  defp resolve_inserted_active(current, _pane_id, false), do: current

  defp resolve_tab_target_id(_layout, relative_to) when is_binary(relative_to), do: relative_to

  defp resolve_tab_target_id(layout, nil) do
    active_id = layout["active_pane_id"]

    if is_binary(active_id) and Tree.tiled_pane?(layout["root"], active_id),
      do: active_id,
      else: List.first(Tree.active_tiled_pane_ids(layout["root"]))
  end

  defp floating_pane?(floating, pane_id), do: Enum.any?(floating, &(&1["pane_id"] == pane_id))

  defp max_floating_z(floating), do: floating |> Enum.map(& &1["z"]) |> Enum.max(fn -> 0 end)

  defp bump_floating_z(floating, pane_id) do
    next_z = max_floating_z(floating) + 1

    Enum.map(floating, fn item ->
      if item["pane_id"] == pane_id, do: %{item | "z" => next_z}, else: item
    end)
  end

  defp update_floating_geometry(floating, pane_id, args) do
    next_z = max_floating_z(floating) + 1

    Enum.map(floating, fn item ->
      if item["pane_id"] == pane_id do
        item
        |> maybe_put_field("x", Map.get(args, :x))
        |> maybe_put_field("y", Map.get(args, :y))
        |> maybe_put_field("w", Map.get(args, :w))
        |> maybe_put_field("h", Map.get(args, :h))
        |> Map.put("z", next_z)
      else
        item
      end
    end)
  end

  defp build_floating_entry(floating, pane_id, args) do
    offset = 80 + 28 * length(floating)

    %{
      "pane_id" => pane_id,
      "x" => Map.get(args, :x, offset),
      "y" => Map.get(args, :y, offset),
      "w" => Map.get(args, :w, @default_float_w),
      "h" => Map.get(args, :h, @default_float_h),
      "z" => max_floating_z(floating) + 1
    }
  end

  defp remove_pane_from_regions(layout, pane_id) do
    {Tree.remove_leaf(layout["root"], pane_id),
     Enum.reject(layout["floating"], &(&1["pane_id"] == pane_id))}
  end

  defp ensure_tiled_fallback(nil, [first | _] = floating) do
    top = Enum.max_by(floating, & &1["z"], fn -> first end)
    {Tree.leaf_node(top["pane_id"]), Enum.reject(floating, &(&1["pane_id"] == top["pane_id"]))}
  end

  defp ensure_tiled_fallback(root, floating), do: {root, floating}

  defp pick_fallback_active_pane(nil, []), do: nil

  defp pick_fallback_active_pane(root, floating) do
    case Tree.active_tiled_pane_ids(root) do
      [first | _] -> first
      [] -> floating |> Enum.max_by(& &1["z"]) |> Map.fetch!("pane_id")
    end
  end

  # Guard & field helpers

  defp fetch_open_pane(layout, pane_id) do
    case Map.fetch(layout["panes"], pane_id) do
      {:ok, pane} -> {:ok, pane}
      :error -> {:error, "pane #{pane_id} not found"}
    end
  end

  defp ensure_closable_pane(%{"closable" => false, "id" => id}),
    do: {:error, "cannot close non-closable pane #{id}"}

  defp ensure_closable_pane(_pane), do: :ok

  defp ensure_pane_tiled(root, pane_id) do
    if Tree.tiled_pane?(root, pane_id), do: :ok, else: {:error, "pane #{pane_id} is not tiled"}
  end

  defp validate_optional_tiled_target(_root, nil), do: :ok
  defp validate_optional_tiled_target(root, target_id), do: ensure_pane_tiled(root, target_id)

  defp ensure_pane_floating(floating, pane_id) do
    if floating_pane?(floating, pane_id),
      do: :ok,
      else: {:error, "pane #{pane_id} is not floating"}
  end

  defp maybe_put_title(pane, %{title: title}), do: Map.put(pane, "title", title)
  defp maybe_put_title(pane, _args), do: pane

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, key, val), do: Map.put(map, key, val)
end
