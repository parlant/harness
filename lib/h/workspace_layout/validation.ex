defmodule H.WorkspaceLayout.Validation do
  @moduledoc false

  alias H.Schema

  @version 1
  @allowed_kinds ~w(chat sidebar conversations inbox workspaces file_browser file_preview artifact extension settings agent_settings tool_inspection session_tree slash_help)
  @stateless_template_kinds ~w(chat sidebar conversations agent_settings tool_inspection session_tree slash_help)
  @allowed_directions ~w(row col)
  @allowed_sides ~w(left right top bottom)
  @allowed_positions ~w(left right top bottom tab)
  @allowed_targets ~w(tile float)
  @allowed_actions ~w(
    open_pane
    close_pane
    move_pane
    swap_panes
    tab_pane
    activate_tab
    resize_split
    float_pane
    dock_pane
    focus_pane
    update_pane_params
    set_layout
    reset
  )

  @pane_id_regex ~r/\A[a-zA-Z0-9][a-zA-Z0-9:._-]{0,63}\z/
  @preset_id_regex ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/
  @max_panes 16
  @max_floating 8
  @max_split_depth 6
  @max_title_bytes 120
  @max_params_bytes 4096
  @min_ratio 0.15
  @max_ratio 0.85
  @default_ratio 0.5

  @spec max_panes() :: pos_integer()
  def max_panes, do: @max_panes

  @spec max_floating() :: pos_integer()
  def max_floating, do: @max_floating

  @spec max_split_depth() :: pos_integer()
  def max_split_depth, do: @max_split_depth

  @spec valid_pane_id?(term()) :: boolean()
  def valid_pane_id?(value), do: is_binary(value) and Regex.match?(@pane_id_regex, value)

  @spec valid_kind?(term()) :: boolean()
  def valid_kind?(value), do: value in @allowed_kinds

  @spec leaf_id_for(String.t()) :: String.t()
  def leaf_id_for(pane_id) do
    candidate = "leaf-" <> pane_id

    if byte_size(candidate) <= 64 do
      candidate
    else
      digest = :crypto.hash(:sha256, pane_id) |> Base.encode16(case: :lower) |> binary_part(0, 12)
      "leaf-" <> digest
    end
  end

  @spec default() :: map()
  def default do
    %{
      "version" => @version,
      "preset_id" => "default",
      "active_pane_id" => "chat",
      "panes" => %{
        "chat" => default_pane("chat", "chat", "Chat"),
        "sidebar" => default_pane("sidebar", "sidebar", "Session details"),
        "conversations" => default_pane("conversations", "conversations", "Conversations"),
        "inbox" =>
          default_pane("inbox", "inbox", "Sessions",
            params: %{"scope" => "folder", "mode" => "all"}
          )
      },
      "root" => %{
        "type" => "split",
        "id" => "split-root",
        "direction" => "row",
        "ratio" => 0.72,
        "first" => default_leaf("chat"),
        "second" => %{
          "type" => "split",
          "id" => "split-sidebar-top",
          "direction" => "col",
          "ratio" => 0.36,
          "first" => default_leaf("sidebar"),
          "second" => %{
            "type" => "split",
            "id" => "split-sidebar-bottom",
            "direction" => "col",
            "ratio" => 0.45,
            "first" => default_leaf("conversations"),
            "second" => default_leaf("inbox")
          }
        }
      },
      "floating" => []
    }
  end

  @spec focused_chat() :: map()
  def focused_chat do
    %{
      "version" => @version,
      "preset_id" => "focused-chat",
      "active_pane_id" => "chat",
      "panes" => %{"chat" => default_pane("chat", "chat", "Chat")},
      "root" => default_leaf("chat"),
      "floating" => []
    }
  end

  @spec empty_workbench() :: map()
  def empty_workbench do
    %{
      "version" => @version,
      "preset_id" => "empty-workbench",
      "active_pane_id" => "workspaces",
      "panes" => %{
        "workspaces" => default_pane("workspaces", "workspaces", "Workspaces"),
        "inbox" =>
          default_pane("inbox", "inbox", "Sessions", params: %{"scope" => "all", "mode" => "all"})
      },
      "root" => %{
        "type" => "split",
        "id" => "split-root",
        "direction" => "row",
        "ratio" => 0.68,
        "first" => default_leaf("workspaces"),
        "second" => default_leaf("inbox")
      },
      "floating" => []
    }
  end

  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(raw) when is_map(raw) and not is_struct(raw) do
    with {:ok, top} <-
           Schema.validate_map(raw, [
             {:version, {:literal, @version}, default: @version},
             {:preset_id,
              {:string,
               pattern: @preset_id_regex, pattern_message: "must be a valid preset identifier"},
              nullable: true, default: nil},
             {:active_pane_id, {:string, pattern: @pane_id_regex}, nullable: true, default: nil},
             {:panes, :map, required: true},
             {:root, :map, nullable: true, default: nil},
             {:floating, {:list, :map, max_length: @max_floating}, default: []}
           ]),
         {:ok, panes} <- validate_panes(top.panes),
         {:ok, root, tiled_ids} <- validate_root(top.root, panes),
         {:ok, floating, floating_ids} <- validate_floating(top.floating, panes, tiled_ids),
         :ok <- ensure_open_invariants(panes, tiled_ids, floating_ids, top.active_pane_id) do
      {:ok,
       %{
         "version" => @version,
         "preset_id" => top.preset_id,
         "active_pane_id" => top.active_pane_id,
         "panes" => normalize_chat_closable(panes),
         "root" => root,
         "floating" => floating
       }}
    end
  end

  def validate(_other), do: {:error, "layout must be a map"}

  @spec validate_action_args(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_action_args(raw) when is_map(raw) and not is_struct(raw) do
    with {:ok, %{action: action}} <-
           Schema.validate_map(raw, [{:action, {:enum, @allowed_actions}, required: true}]) do
      validate_specific_action(action, raw)
    end
  end

  def validate_action_args(_other), do: {:error, "workspace action must be a map"}

  @spec validate_params(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_params(params) when is_map(params) and not is_struct(params) do
    with {:ok, normalized} <- normalize_json_value(params, 0),
         encoded = IO.iodata_to_binary(JSON.encode_to_iodata!(normalized)),
         :ok <- check_params_size(encoded) do
      {:ok, normalized}
    end
  end

  def validate_params(_), do: {:error, "params must be a plain JSON map"}

  @spec normalize_chat_closable(map()) :: map()
  def normalize_chat_closable(panes) do
    Map.new(panes, fn
      {id, %{"kind" => "chat"} = pane} -> {id, Map.put(pane, "closable", true)}
      other -> other
    end)
  end

  @spec to_preset_template(term()) :: {:ok, map()} | {:error, String.t()}
  def to_preset_template(layout) do
    with {:ok, valid} <- validate(layout) do
      sanitized_panes =
        Map.new(valid["panes"], fn {id, pane} ->
          {id, %{pane | "params" => template_params(pane["kind"], pane["params"])}}
        end)

      valid
      |> Map.put("preset_id", nil)
      |> Map.put("panes", sanitized_panes)
      |> validate()
    end
  end

  @spec apply_preset(term(), term()) :: {:ok, map()} | {:error, String.t()}
  def apply_preset(current_layout, preset) when is_map(current_layout) and is_map(preset) do
    with {:ok, current} <- validate(current_layout),
         {preset_id, raw_template} <- extract_preset(preset),
         {:ok, template} <- validate(raw_template) do
      merged_panes =
        Map.new(template["panes"], fn {id, pane} ->
          merge_preset_pane_params(current["panes"], id, pane)
        end)

      template
      |> Map.put("preset_id", preset_id)
      |> Map.put("panes", merged_panes)
      |> validate()
    end
  end

  def apply_preset(_current_layout, _preset), do: {:error, "preset must be a map"}

  defp default_pane(id, kind, title, opts \\ []) do
    %{
      "id" => id,
      "kind" => kind,
      "title" => title,
      "closable" => Keyword.get(opts, :closable, true),
      "params" => Keyword.get(opts, :params, %{})
    }
  end

  defp default_leaf(pane_id) do
    %{"type" => "pane", "id" => leaf_id_for(pane_id), "pane_id" => pane_id, "tabs" => [pane_id]}
  end

  # Pane & JSON validation helpers

  defp validate_panes(raw_panes) when is_map(raw_panes) and not is_struct(raw_panes) do
    if map_size(raw_panes) > @max_panes do
      {:error, "panes cannot exceed #{@max_panes} panes"}
    else
      Enum.reduce_while(raw_panes, {:ok, %{}}, fn {raw_key, raw_pane}, {:ok, acc} ->
        with {:ok, pane_id} <- normalize_pane_key(raw_key),
             {:ok, pane} <- validate_pane(pane_id, raw_pane) do
          {:cont, {:ok, Map.put(acc, pane_id, pane)}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp validate_panes(_), do: {:error, "panes must be a map"}

  defp normalize_pane_key(key) when is_binary(key) do
    if valid_pane_id?(key), do: {:ok, key}, else: {:error, "invalid pane_id: #{key}"}
  end

  defp normalize_pane_key(_), do: {:error, "pane keys must be strings"}

  defp validate_pane(expected_id, raw_pane) when is_map(raw_pane) and not is_struct(raw_pane) do
    with {:ok, parsed} <-
           Schema.validate_map(raw_pane, [
             {:id, {:string, pattern: @pane_id_regex}, default: expected_id},
             {:kind, {:enum, @allowed_kinds}, required: true},
             {:title, :string, nullable: true, default: nil},
             {:closable, :boolean, default: true},
             {:params, :map, default: %{}}
           ]),
         :ok <- ensure_matching_pane_id(parsed.id, expected_id),
         {:ok, title} <- validate_title(parsed.title),
         {:ok, params} <- validate_params(parsed.params) do
      {:ok,
       %{
         "id" => expected_id,
         "kind" => parsed.kind,
         "title" => title,
         "closable" => parsed.closable,
         "params" => params
       }}
    end
  end

  defp validate_pane(id, _), do: {:error, "pane #{id} must be a map"}

  defp ensure_matching_pane_id(id, id), do: :ok

  defp ensure_matching_pane_id(id, expected),
    do: {:error, "pane id #{id} does not match key #{expected}"}

  defp validate_title(nil), do: {:ok, nil}

  defp validate_title(title) when is_binary(title) do
    cond do
      not String.valid?(title) ->
        {:error, "title must be valid UTF-8"}

      String.contains?(title, <<0>>) or Regex.match?(~r/[\x00-\x1F\x7F]/u, title) ->
        {:error, "title must not contain control characters"}

      byte_size(title) > @max_title_bytes ->
        {:error, "title exceeds #{@max_title_bytes} bytes"}

      true ->
        {:ok, title}
    end
  end

  defp validate_title(_), do: {:error, "title must be a string"}

  defp check_params_size(encoded) when byte_size(encoded) <= @max_params_bytes, do: :ok
  defp check_params_size(_), do: {:error, "params exceed #{@max_params_bytes} encoded bytes"}

  defp normalize_json_value(_val, depth) when depth > 12,
    do: {:error, "params nesting depth exceeded"}

  defp normalize_json_value(val, _depth)
       when is_nil(val) or is_boolean(val) or is_integer(val) or is_float(val) do
    {:ok, val}
  end

  defp normalize_json_value(val, _depth) when is_binary(val) do
    if String.valid?(val) and not String.contains?(val, <<0>>) do
      {:ok, val}
    else
      {:error, "params contain invalid string"}
    end
  end

  defp normalize_json_value(val, depth) when is_list(val) do
    val
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case normalize_json_value(item, depth + 1) do
        {:ok, clean} -> {:cont, {:ok, [clean | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      err -> err
    end
  end

  defp normalize_json_value(val, depth) when is_map(val) and not is_struct(val) do
    Enum.reduce_while(val, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      with {:ok, key} <- normalize_json_key(k),
           {:ok, clean} <- normalize_json_value(v, depth + 1) do
        {:cont, {:ok, Map.put(acc, key, clean)}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp normalize_json_value(_other, _depth), do: {:error, "params must contain only JSON values"}

  defp normalize_json_key(k) when is_binary(k) do
    if String.valid?(k) and not String.contains?(k, <<0>>),
      do: {:ok, k},
      else: {:error, "params contain invalid key"}
  end

  defp normalize_json_key(k) when is_atom(k) and k not in [nil, true, false],
    do: {:ok, Atom.to_string(k)}

  defp normalize_json_key(_), do: {:error, "params keys must be strings"}

  # Root tree & floating validation helpers

  defp validate_root(nil, _panes), do: {:ok, nil, MapSet.new()}

  defp validate_root(node, panes) when is_map(node) do
    case validate_node(node, panes, 0, MapSet.new(), MapSet.new()) do
      {:ok, clean, pane_ids, _split_ids} -> {:ok, clean, pane_ids}
      {:error, _} = err -> err
    end
  end

  defp validate_node(_node, _panes, depth, _seen_panes, _seen_splits)
       when depth > @max_split_depth do
    {:error, "split depth exceeds maximum of #{@max_split_depth}"}
  end

  defp validate_node(raw, panes, depth, seen_panes, seen_splits)
       when is_map(raw) and not is_struct(raw) do
    case Schema.get_field(raw, :type) do
      "pane" ->
        validate_leaf_node(raw, panes, seen_panes, seen_splits)

      "split" ->
        validate_split_node(raw, panes, depth + 1, seen_panes, seen_splits)

      _ ->
        {:error, "root node type must be \"pane\" or \"split\""}
    end
  end

  defp validate_node(_, _, _, _, _), do: {:error, "layout tree node must be a map"}

  defp validate_leaf_node(raw, panes, seen_panes, seen_splits) do
    with {:ok, leaf} <-
           Schema.validate_map(raw, [
             {:type, {:literal, "pane"}, required: true},
             {:pane_id, {:string, pattern: @pane_id_regex}, nullable: true, default: nil},
             {:tabs,
              {:list, {:string, pattern: @pane_id_regex}, min_length: 1, max_length: @max_panes},
              nullable: true, default: nil},
             {:id, {:string, pattern: @pane_id_regex}, required: false}
           ]),
         {:ok, active_pane_id, tabs} <- resolve_leaf_tabs(leaf),
         {:ok, next_seen} <- validate_leaf_tabs(tabs, panes, seen_panes) do
      leaf_id = Map.get(leaf, :id) || leaf_id_for(active_pane_id)

      {:ok,
       %{
         "type" => "pane",
         "id" => leaf_id,
         "pane_id" => active_pane_id,
         "tabs" => tabs
       }, next_seen, seen_splits}
    end
  end

  defp resolve_leaf_tabs(%{pane_id: nil, tabs: nil}),
    do: {:error, "leaf must specify pane_id or tabs"}

  defp resolve_leaf_tabs(%{pane_id: pane_id, tabs: nil}) when is_binary(pane_id),
    do: {:ok, pane_id, [pane_id]}

  defp resolve_leaf_tabs(%{pane_id: nil, tabs: [first | _] = tabs}),
    do: {:ok, first, tabs}

  defp resolve_leaf_tabs(%{pane_id: pane_id, tabs: tabs})
       when is_binary(pane_id) and is_list(tabs) do
    if pane_id in tabs,
      do: {:ok, pane_id, tabs},
      else: {:error, "leaf pane_id #{pane_id} must be one of its tabs"}
  end

  defp validate_leaf_tabs(tabs, panes, seen_panes) do
    Enum.reduce_while(tabs, {:ok, seen_panes}, fn tab_id, {:ok, acc_seen} ->
      with :ok <- ensure_pane_exists(panes, tab_id),
           :ok <- ensure_not_duplicate_pane(acc_seen, tab_id, "root") do
        {:cont, {:ok, MapSet.put(acc_seen, tab_id)}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_split_node(_raw, _panes, depth, _seen_panes, _seen_splits)
       when depth > @max_split_depth do
    {:error, "split depth exceeds maximum of #{@max_split_depth}"}
  end

  defp validate_split_node(raw, panes, depth, seen_panes, seen_splits) do
    with {:ok, split} <-
           Schema.validate_map(raw, [
             {:type, {:literal, "split"}, required: true},
             {:id, {:string, pattern: @pane_id_regex}, required: true},
             {:direction, {:enum, @allowed_directions}, required: true},
             {:ratio, {:custom, &clamp_ratio_value/1}, default: @default_ratio},
             {:first, :map, required: true},
             {:second, :map, required: true}
           ]),
         :ok <- ensure_unique_split_id(seen_splits, split.id),
         seen_splits = MapSet.put(seen_splits, split.id),
         {:ok, first, seen_panes, seen_splits} <-
           validate_node(split.first, panes, depth, seen_panes, seen_splits),
         {:ok, second, seen_panes, seen_splits} <-
           validate_node(split.second, panes, depth, seen_panes, seen_splits) do
      {:ok,
       %{
         "type" => "split",
         "id" => split.id,
         "direction" => split.direction,
         "ratio" => split.ratio,
         "first" => first,
         "second" => second
       }, seen_panes, seen_splits}
    end
  end

  defp ensure_unique_split_id(seen_splits, id) do
    if MapSet.member?(seen_splits, id),
      do: {:error, "duplicate split id: #{id}"},
      else: :ok
  end

  defp validate_floating(raw_list, panes, tiled_ids) when is_list(raw_list) do
    if length(raw_list) > @max_floating do
      {:error, "floating windows cannot exceed #{@max_floating}"}
    else
      raw_list
      |> Enum.reduce_while({:ok, [], MapSet.new()}, fn item, {:ok, acc, seen} ->
        case validate_floating_item(item, panes, tiled_ids, seen) do
          {:ok, entry, next_seen} -> {:cont, {:ok, [entry | acc], next_seen}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, entries_rev, seen} -> {:ok, Enum.reverse(entries_rev), seen}
        err -> err
      end
    end
  end

  defp validate_floating_item(raw, panes, tiled_ids, seen) do
    with {:ok, item} <-
           Schema.validate_map(raw, [
             {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
             {:x, {:int, min: 0, max: 10_000}, required: true},
             {:y, {:int, min: 0, max: 10_000}, required: true},
             {:w, {:int, min: 240, max: 4000}, required: true},
             {:h, {:int, min: 180, max: 4000}, required: true},
             {:z, :pos_int, required: true}
           ]),
         :ok <- ensure_pane_exists(panes, item.pane_id),
         :ok <- ensure_not_tiled(tiled_ids, item.pane_id),
         :ok <- ensure_not_duplicate_pane(seen, item.pane_id, "floating") do
      entry = %{
        "pane_id" => item.pane_id,
        "x" => item.x,
        "y" => item.y,
        "w" => item.w,
        "h" => item.h,
        "z" => item.z
      }

      {:ok, entry, MapSet.put(seen, item.pane_id)}
    end
  end

  defp ensure_pane_exists(panes, pane_id) do
    if Map.has_key?(panes, pane_id),
      do: :ok,
      else: {:error, "referenced pane #{pane_id} does not exist in panes"}
  end

  defp ensure_not_tiled(tiled_ids, pane_id) do
    if MapSet.member?(tiled_ids, pane_id),
      do: {:error, "pane #{pane_id} cannot appear in both root and floating"},
      else: :ok
  end

  defp ensure_not_duplicate_pane(seen, pane_id, region) do
    if MapSet.member?(seen, pane_id),
      do: {:error, "duplicate pane #{pane_id} in #{region}"},
      else: :ok
  end

  defp ensure_open_invariants(panes, tiled_ids, floating_ids, active_pane_id) do
    open_ids = MapSet.union(tiled_ids, floating_ids)
    declared_ids = MapSet.new(Map.keys(panes))

    cond do
      not MapSet.equal?(open_ids, declared_ids) ->
        {:error, "every declared pane must be placed in root or floating"}

      MapSet.size(open_ids) == 0 and not is_nil(active_pane_id) ->
        {:error, "active_pane_id must be nil when no panes are open"}

      MapSet.size(open_ids) > 0 and not MapSet.member?(open_ids, active_pane_id) ->
        {:error, "active_pane_id must reference an open pane"}

      true ->
        :ok
    end
  end

  # Action validation helpers

  defp validate_specific_action("open_pane", raw) do
    with {:ok, args} <-
           Schema.validate_map(raw, [
             {:action, {:literal, "open_pane"}, required: true},
             {:kind, {:enum, @allowed_kinds}},
             {:pane_id, {:string, pattern: @pane_id_regex}},
             {:new_pane, :boolean, default: false},
             {:title, :string, nullable: true},
             {:params, :map, default: %{}},
             {:target, {:enum, @allowed_targets}},
             {:position, {:enum, @allowed_positions}, default: "right"},
             {:relative_to, {:string, pattern: @pane_id_regex}},
             {:ratio, {:custom, &clamp_ratio_value/1}, default: @default_ratio},
             {:focus, :boolean, default: true},
             {:x, {:int, min: 0, max: 10_000}},
             {:y, {:int, min: 0, max: 10_000}},
             {:w, {:int, min: 240, max: 4000}},
             {:h, {:int, min: 180, max: 4000}}
           ]),
         {:ok, title} <- validate_optional_title(args),
         {:ok, params} <- validate_params(args.params) do
      updated = %{args | params: params}

      if Map.has_key?(args, :title),
        do: {:ok, Map.put(updated, :title, title)},
        else: {:ok, updated}
    end
  end

  defp validate_specific_action("close_pane", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "close_pane"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true}
    ])
  end

  defp validate_specific_action("move_pane", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "move_pane"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:target_pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:side, {:enum, @allowed_sides}, required: true},
      {:ratio, {:custom, &clamp_ratio_value/1}, default: @default_ratio}
    ])
  end

  defp validate_specific_action("swap_panes", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "swap_panes"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:target_pane_id, {:string, pattern: @pane_id_regex}, required: true}
    ])
  end

  defp validate_specific_action("tab_pane", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "tab_pane"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:target_pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:index, {:int, min: 0}, nullable: true},
      {:focus, :boolean, default: true}
    ])
  end

  defp validate_specific_action("activate_tab", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "activate_tab"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:focus, :boolean, default: true}
    ])
  end

  defp validate_specific_action("resize_split", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "resize_split"}, required: true},
      {:split_id, {:string, pattern: @pane_id_regex}, required: true},
      {:ratio, {:custom, &clamp_ratio_value/1}, required: true}
    ])
  end

  defp validate_specific_action("float_pane", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "float_pane"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:x, {:int, min: 0, max: 10_000}},
      {:y, {:int, min: 0, max: 10_000}},
      {:w, {:int, min: 240, max: 4000}},
      {:h, {:int, min: 180, max: 4000}}
    ])
  end

  defp validate_specific_action("dock_pane", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "dock_pane"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
      {:target_pane_id, {:string, pattern: @pane_id_regex}},
      {:side, {:enum, @allowed_sides}, default: "right"},
      {:ratio, {:custom, &clamp_ratio_value/1}, default: @default_ratio}
    ])
  end

  defp validate_specific_action("focus_pane", raw) do
    Schema.validate_map(raw, [
      {:action, {:literal, "focus_pane"}, required: true},
      {:pane_id, {:string, pattern: @pane_id_regex}, required: true}
    ])
  end

  defp validate_specific_action("update_pane_params", raw) do
    with {:ok, args} <-
           Schema.validate_map(raw, [
             {:action, {:literal, "update_pane_params"}, required: true},
             {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
             {:params, :map, default: %{}},
             {:replace_params, :boolean, default: false},
             {:title, :string, nullable: true}
           ]),
         {:ok, title} <- validate_optional_title(args),
         {:ok, params} <- validate_params(args.params) do
      updated = %{args | params: params}

      if Map.has_key?(args, :title),
        do: {:ok, Map.put(updated, :title, title)},
        else: {:ok, updated}
    end
  end

  defp validate_specific_action("set_layout", raw) do
    with {:ok, args} <-
           Schema.validate_map(raw, [
             {:action, {:literal, "set_layout"}, required: true},
             {:layout, :map, required: true}
           ]),
         {:ok, valid_layout} <- validate(args.layout) do
      {:ok, %{action: "set_layout", layout: valid_layout}}
    end
  end

  defp validate_specific_action("reset", _raw), do: {:ok, %{action: "reset"}}

  defp validate_optional_title(%{title: title}), do: validate_title(title)
  defp validate_optional_title(_args), do: {:ok, nil}

  defp clamp_ratio_value(value) when is_number(value) do
    clamped =
      value
      |> Kernel.*(1.0)
      |> max(@min_ratio)
      |> min(@max_ratio)
      |> Float.round(4)

    {:ok, clamped}
  end

  defp clamp_ratio_value(_), do: {:error, "must be a number"}

  # Template & preset helpers

  defp template_params(kind, _params) when kind in @stateless_template_kinds, do: %{}
  defp template_params("settings", params), do: Map.take(params, ["tab", "provider"])
  defp template_params("inbox", params), do: Map.take(params, ["scope", "mode", "subsessions"])
  defp template_params("workspaces", params), do: Map.take(params, ["env_id", "path"])

  defp template_params("file_browser", params) do
    case Map.fetch(params, "tab") do
      {:ok, tab} -> %{"tab" => tab}
      :error -> %{}
    end
  end

  defp template_params("file_preview", params) do
    base = Map.take(params, ["path", "readonly"])

    case Map.get(params, "source") do
      source when source in ["working", "head"] -> Map.put(base, "source", source)
      _ -> base
    end
  end

  defp template_params("artifact", params), do: Map.take(params, ["view"])
  defp template_params("extension", params), do: params

  defp extract_preset(preset) do
    case Schema.fetch_field(preset, :layout) do
      {:ok, layout} when is_map(layout) ->
        id = Schema.get_field(preset, :id)
        {if(is_binary(id), do: id, else: nil), layout}

      _ ->
        {Schema.get_field(preset, :preset_id), preset}
    end
  end

  defp merge_preset_pane_params(current_panes, id, pane) do
    pane_kind = pane["kind"]

    case Map.get(current_panes, id) do
      %{"kind" => ^pane_kind, "params" => prev_params} ->
        case validate_params(Map.merge(prev_params, pane["params"])) do
          {:ok, clean} -> {id, %{pane | "params" => clean}}
          {:error, _} -> {id, pane}
        end

      _ ->
        {id, pane}
    end
  end
end
