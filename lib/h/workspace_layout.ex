defmodule H.WorkspaceLayout do
  @moduledoc """
  Pure, validated 2D dynamic tiling and floating-window layout model for a
  session's workspace arrangement.

  Layouts are plain JSON-compatible string-keyed maps with bounded pane counts
  (at most 16 total panes, at most 8 floating panes, and maximum split tree
  depth 6). Every valid layout retains at least one open `"chat"` pane.

  No atoms are created from external input; all untrusted maps are validated
  through `H.Schema`.
  """

  alias H.Schema

  @version 1
  @allowed_kinds ~w(chat sidebar file_browser file_preview artifact extension)
  @allowed_directions ~w(row col)
  @allowed_sides ~w(left right top bottom)
  @allowed_targets ~w(tile float)
  @allowed_actions ~w(
    open_pane
    close_pane
    move_pane
    swap_panes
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
  @default_float_w 640
  @default_float_h 480

  @type t :: %{String.t() => term()}

  @doc "Returns the default single-pane tiled `\"chat\"` workspace layout."
  @spec default() :: t()
  def default do
    %{
      "version" => @version,
      "preset_id" => "default-chat",
      "active_pane_id" => "chat",
      "panes" => %{
        "chat" => %{
          "id" => "chat",
          "kind" => "chat",
          "title" => "Chat",
          "closable" => false,
          "params" => %{}
        }
      },
      "root" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"},
      "floating" => []
    }
  end

  @doc """
  Unwraps a stored document record (`nil`, `%{\"value\" => map}`, or raw map)
  through `validate/1`, falling back to `default/0` when absent or malformed.
  """
  @spec from_doc(term()) :: t()
  def from_doc(nil), do: default()
  def from_doc(%{"value" => value}), do: from_doc(value)
  def from_doc(%{value: value}), do: from_doc(value)

  def from_doc(raw) when is_map(raw) do
    case validate(raw) do
      {:ok, layout} -> layout
      {:error, _} -> default()
    end
  end

  def from_doc(_other), do: default()

  @doc """
  Validates and normalizes an untrusted workspace layout map into a canonical
  string-keyed JSON-compatible layout document.
  """
  @spec validate(term()) :: {:ok, t()} | {:error, String.t()}
  def validate(raw) when is_map(raw) and not is_struct(raw) do
    with {:ok, top} <-
           Schema.validate_map(raw, [
             {:version, {:literal, @version}, default: @version},
             {:preset_id,
              {:string,
               pattern: @preset_id_regex, pattern_message: "must be a valid preset identifier"},
              nullable: true, default: nil},
             {:active_pane_id, {:string, pattern: @pane_id_regex}, required: true},
             {:panes, :map, required: true},
             {:root, :map, nullable: true, default: nil},
             {:floating, {:list, :map, max_length: @max_floating}, default: []}
           ]),
         {:ok, panes} <- validate_panes(top.panes),
         {:ok, root, tiled_ids} <- validate_root(top.root, panes),
         {:ok, floating, floating_ids} <- validate_floating(top.floating, panes, tiled_ids),
         :ok <-
           ensure_open_and_chat_invariants(panes, tiled_ids, floating_ids, top.active_pane_id) do
      normalized_panes = normalize_chat_closable(panes)

      {:ok,
       %{
         "version" => @version,
         "preset_id" => top.preset_id,
         "active_pane_id" => top.active_pane_id,
         "panes" => normalized_panes,
         "root" => root,
         "floating" => floating
       }}
    end
  end

  def validate(_other), do: {:error, "layout must be a map"}

  @doc """
  Validates raw action arguments for `apply_action/2` and `"workspace"` commands.
  Returns an atom-keyed validated action map.
  """
  @spec validate_action_args(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_action_args(raw) when is_map(raw) and not is_struct(raw) do
    with {:ok, %{action: action}} <-
           Schema.validate_map(raw, [{:action, {:enum, @allowed_actions}, required: true}]) do
      validate_specific_action(action, raw)
    end
  end

  def validate_action_args(_other), do: {:error, "workspace action must be a map"}

  @doc """
  Pure reducer applying a workspace layout action to `layout`.

  Accepts atom- or string-keyed action maps normalized via `H.Schema`.
  Returns `{:ok, next_layout} | {:error, reason}`.
  """
  @spec apply_action(t(), map()) :: {:ok, t()} | {:error, String.t()}
  def apply_action(layout, action_map) when is_map(layout) and is_map(action_map) do
    with {:ok, current} <- validate(layout),
         {:ok, action} <- validate_action_args(action_map) do
      reduce_action(current, action)
    end
  end

  def apply_action(_layout, _action), do: {:error, "invalid layout or action"}

  @doc """
  Converts a layout into a reusable preset template.

  Preserves pane kinds, split structure, ratios, and floating geometry while
  stripping session-specific state:
    * `"file_browser"` retains `"tab"` and strips pinned `"commit"` SHAs.
    * `"file_preview"` retains `"path"` and `"readonly"`, plus `"source"` only
      when `"working"` or `"head"`.
    * `"artifact"` strips session-specific `"artifact_id"` and keeps `"view"`.
    * `"extension"` retains `"ext_id"`, `"pane_slug"`, and generic params.
    * `"chat"` and `"sidebar"` normalize `params` to `%{}`.
  """
  @spec to_preset_template(t()) :: {:ok, t()} | {:error, String.t()}
  def to_preset_template(layout) do
    with {:ok, valid} <- validate(layout) do
      sanitized_panes =
        Map.new(valid["panes"], fn {id, pane} ->
          {id, %{pane | "params" => template_params(pane["kind"], pane["params"])}}
        end)

      template =
        valid
        |> Map.put("preset_id", nil)
        |> Map.put("panes", sanitized_panes)

      validate(template)
    end
  end

  @doc """
  Applies a preset map (`%{"id" => id, "layout" => layout}`) or raw layout
  template onto `current_layout`.

  When a pane in the preset shares the same `id` and `kind` as an open pane in
  `current_layout`, session-specific `params` keys from `current_layout` are
  preserved whenever the preset does not explicitly specify those keys.
  """
  @spec apply_preset(t(), map()) :: {:ok, t()} | {:error, String.t()}
  def apply_preset(current_layout, preset) when is_map(current_layout) and is_map(preset) do
    with {:ok, current} <- validate(current_layout),
         {preset_id, raw_template} <- extract_preset(preset),
         {:ok, template} <- validate(raw_template) do
      merged_panes =
        Map.new(template["panes"], fn {id, pane} ->
          pane_kind = pane["kind"]

          case Map.get(current["panes"], id) do
            %{"kind" => ^pane_kind, "params" => prev_params} ->
              merged_params = Map.merge(prev_params, pane["params"])

              case validate_params(merged_params) do
                {:ok, clean} -> {id, %{pane | "params" => clean}}
                {:error, _} -> {id, pane}
              end

            _ ->
              {id, pane}
          end
        end)

      template
      |> Map.put("preset_id", preset_id)
      |> Map.put("panes", merged_panes)
      |> validate()
    end
  end

  def apply_preset(_current_layout, _preset), do: {:error, "preset must be a map"}

  @doc "Checks whether `value` matches the pane identifier format."
  @spec valid_pane_id?(term()) :: boolean()
  def valid_pane_id?(value), do: is_binary(value) and Regex.match?(@pane_id_regex, value)

  @doc "Checks whether `value` is a supported pane kind string."
  @spec valid_kind?(term()) :: boolean()
  def valid_kind?(value), do: value in @allowed_kinds

  # Validation helpers

  defp validate_panes(raw_panes) when is_map(raw_panes) and not is_struct(raw_panes) do
    cond do
      map_size(raw_panes) == 0 ->
        {:error, "panes must contain at least one chat pane"}

      map_size(raw_panes) > @max_panes ->
        {:error, "panes cannot exceed #{@max_panes} panes"}

      true ->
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

  defp validate_params(params) when is_map(params) and not is_struct(params) do
    with {:ok, normalized} <- normalize_json_value(params, 0),
         encoded = IO.iodata_to_binary(JSON.encode_to_iodata!(normalized)),
         :ok <- check_params_size(encoded) do
      {:ok, normalized}
    end
  end

  defp validate_params(_), do: {:error, "params must be a plain JSON map"}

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
             {:pane_id, {:string, pattern: @pane_id_regex}, required: true},
             {:id, {:string, pattern: @pane_id_regex}, required: false}
           ]),
         :ok <- ensure_pane_exists(panes, leaf.pane_id),
         :ok <- ensure_not_duplicate_pane(seen_panes, leaf.pane_id, "root") do
      leaf_id = Map.get(leaf, :id) || leaf_id_for(leaf.pane_id)

      {:ok, %{"type" => "pane", "id" => leaf_id, "pane_id" => leaf.pane_id},
       MapSet.put(seen_panes, leaf.pane_id), seen_splits}
    end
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
    if MapSet.member?(seen_splits, id) do
      {:error, "duplicate split id: #{id}"}
    else
      :ok
    end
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

  defp ensure_open_and_chat_invariants(panes, tiled_ids, floating_ids, active_pane_id) do
    open_ids = MapSet.union(tiled_ids, floating_ids)
    declared_ids = MapSet.new(Map.keys(panes))

    has_open_chat? =
      Enum.any?(panes, fn {id, pane} ->
        pane["kind"] == "chat" and MapSet.member?(open_ids, id)
      end)

    cond do
      not has_open_chat? ->
        {:error, "layout must include at least one open chat pane"}

      not MapSet.equal?(open_ids, declared_ids) ->
        {:error, "every declared pane must be placed in root or floating"}

      not MapSet.member?(open_ids, active_pane_id) ->
        {:error, "active_pane_id must reference an open pane"}

      true ->
        :ok
    end
  end

  defp normalize_chat_closable(panes) do
    chat_ids =
      panes
      |> Enum.filter(fn {_id, pane} -> pane["kind"] == "chat" end)
      |> Enum.map(&elem(&1, 0))

    case chat_ids do
      [only_chat_id] ->
        Map.update!(panes, only_chat_id, &Map.put(&1, "closable", false))

      _ ->
        panes
    end
  end

  # Action validation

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
             {:position, {:enum, @allowed_sides}, default: "right"},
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

  # Action reducers

  defp reduce_action(_layout, %{action: "reset"}), do: {:ok, default()}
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
         :ok <- ensure_closable_chat(layout, pane) do
      {next_root, next_floating} = remove_pane_from_regions(layout, pane_id)
      next_panes = layout["panes"] |> Map.delete(pane_id) |> normalize_chat_closable()

      {next_root, next_floating} =
        ensure_tiled_fallback(next_root, next_floating)

      next_active =
        if layout["active_pane_id"] == pane_id do
          pick_fallback_active_pane(next_root, next_floating)
        else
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
      |> validate()
    end
  end

  defp reduce_action(layout, %{
         action: "move_pane",
         pane_id: pane_id,
         target_pane_id: target_id,
         side: side,
         ratio: ratio
       }) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id),
         :ok <- ensure_pane_tiled(layout["root"], target_id) do
      if pane_id == target_id and tiled_pane?(layout["root"], pane_id) do
        {:ok, layout}
      else
        {collapsed_root, next_floating} = remove_pane_from_regions(layout, pane_id)
        split_id = next_split_id(collapsed_root)

        with {:ok, next_root} <-
               insert_tiled_pane(collapsed_root, target_id, %{
                 pane_id: pane_id,
                 side: side,
                 ratio: ratio,
                 split_id: split_id
               }) do
          layout
          |> Map.merge(%{
            "preset_id" => nil,
            "root" => next_root,
            "floating" => next_floating
          })
          |> validate()
        end
      end
    end
  end

  defp reduce_action(layout, %{
         action: "swap_panes",
         pane_id: pane_a,
         target_pane_id: pane_b
       }) do
    with :ok <- ensure_pane_tiled(layout["root"], pane_a),
         :ok <- ensure_pane_tiled(layout["root"], pane_b) do
      if pane_a == pane_b do
        {:ok, layout}
      else
        next_root = swap_leaf_panes(layout["root"], pane_a, pane_b)

        layout
        |> Map.merge(%{"preset_id" => nil, "root" => next_root})
        |> validate()
      end
    end
  end

  defp reduce_action(layout, %{action: "resize_split", split_id: split_id, ratio: ratio}) do
    case update_split_ratio(layout["root"], split_id, ratio) do
      {:ok, next_root} ->
        layout
        |> Map.put("root", next_root)
        |> validate()

      :not_found ->
        {:error, "split #{split_id} not found"}
    end
  end

  defp reduce_action(layout, %{action: "float_pane", pane_id: pane_id} = args) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id) do
      if floating_pane?(layout["floating"], pane_id) do
        next_floating = update_floating_geometry(layout["floating"], pane_id, args)

        layout
        |> Map.merge(%{
          "active_pane_id" => pane_id,
          "floating" => next_floating
        })
        |> validate()
      else
        cond do
          length(tiled_pane_ids(layout["root"])) <= 1 ->
            {:error, "at least one pane must remain tiled"}

          length(layout["floating"]) >= @max_floating ->
            {:error, "maximum floating window limit (#{@max_floating}) reached"}

          true ->
            next_root = remove_leaf(layout["root"], pane_id)
            entry = build_floating_entry(layout["floating"], pane_id, args)

            layout
            |> Map.merge(%{
              "preset_id" => nil,
              "active_pane_id" => pane_id,
              "root" => next_root,
              "floating" => layout["floating"] ++ [entry]
            })
            |> validate()
        end
      end
    end
  end

  defp reduce_action(layout, %{action: "dock_pane", pane_id: pane_id} = args) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id),
         :ok <- ensure_pane_floating(layout["floating"], pane_id) do
      target_id = Map.get(args, :target_pane_id)

      with :ok <- validate_optional_tiled_target(layout["root"], target_id) do
        next_floating = Enum.reject(layout["floating"], &(&1["pane_id"] == pane_id))
        split_id = next_split_id(layout["root"])

        with {:ok, next_root} <-
               insert_tiled_pane(layout["root"], target_id, %{
                 pane_id: pane_id,
                 side: args.side,
                 ratio: args.ratio,
                 split_id: split_id
               }) do
          layout
          |> Map.merge(%{
            "preset_id" => nil,
            "active_pane_id" => pane_id,
            "root" => next_root,
            "floating" => next_floating
          })
          |> validate()
        end
      end
    end
  end

  defp reduce_action(layout, %{action: "focus_pane", pane_id: pane_id}) do
    with {:ok, _pane} <- fetch_open_pane(layout, pane_id) do
      next_floating =
        if floating_pane?(layout["floating"], pane_id),
          do: bump_floating_z(layout["floating"], pane_id),
          else: layout["floating"]

      {:ok,
       %{
         layout
         | "active_pane_id" => pane_id,
           "floating" => next_floating
       }}
    end
  end

  defp reduce_action(layout, %{action: "update_pane_params", pane_id: pane_id} = args) do
    with {:ok, pane} <- fetch_open_pane(layout, pane_id) do
      merged_params =
        if args.replace_params, do: args.params, else: Map.merge(pane["params"], args.params)

      with {:ok, clean_params} <- validate_params(merged_params) do
        updated_pane =
          pane
          |> Map.put("params", clean_params)
          |> maybe_put_title(args)

        layout
        |> Map.put("panes", Map.put(layout["panes"], pane_id, updated_pane))
        |> validate()
      end
    end
  end

  # open_pane helpers

  defp resolve_open_pane_identity(layout, args) do
    explicit_id = Map.get(args, :pane_id)
    kind = Map.get(args, :kind)

    cond do
      is_binary(explicit_id) and Map.has_key?(layout["panes"], explicit_id) ->
        existing_kind = layout["panes"][explicit_id]["kind"]

        if is_nil(kind) or kind == existing_kind do
          {:ok, explicit_id, existing_kind}
        else
          {:error, "pane #{explicit_id} already exists with kind #{existing_kind}"}
        end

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

  defp default_pane_id(_layout, "chat", _params, false), do: {:ok, "chat", "chat"}

  defp default_pane_id(layout, "chat", _params, true),
    do: {:ok, next_indexed_pane_id(layout["panes"], "chat"), "chat"}

  defp default_pane_id(_layout, "sidebar", _params, _new?), do: {:ok, "sidebar", "sidebar"}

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

  defp default_pane_id(_layout, "artifact", params, _new?) do
    case Map.get(params, "artifact_id") do
      id when is_binary(id) and id != "" ->
        pane_id = "artifact:" <> id

        if valid_pane_id?(pane_id),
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

      if valid_pane_id?(pane_id),
        do: {:ok, pane_id, "extension"},
        else: {:error, "extension ext_id and pane_slug produce invalid pane_id"}
    else
      {:error, "params.ext_id and params.pane_slug are required for extension panes"}
    end
  end

  defp next_indexed_pane_id(panes, prefix) do
    Enum.find_value(2..100, fn n ->
      candidate = "#{prefix}:#{n}"
      if not Map.has_key?(panes, candidate) and valid_pane_id?(candidate), do: candidate
    end)
  end

  defp update_existing_open_pane(layout, pane_id, args) do
    pane = Map.fetch!(layout["panes"], pane_id)
    merged_params = Map.merge(pane["params"], args.params)

    with {:ok, clean_params} <- validate_params(merged_params) do
      updated_pane =
        pane
        |> Map.put("params", clean_params)
        |> maybe_put_title(args)

      updated_layout =
        Map.put(layout, "panes", Map.put(layout["panes"], pane_id, updated_pane))

      moved =
        case {Map.get(args, :target), floating_pane?(updated_layout["floating"], pane_id)} do
          {"float", false} ->
            reduce_action(
              updated_layout,
              Map.merge(
                %{action: "float_pane", pane_id: pane_id},
                Map.take(args, [:x, :y, :w, :h])
              )
            )

          {"tile", true} ->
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

            reduce_action(updated_layout, dock_args)

          _ ->
            {:ok, updated_layout}
        end

      with {:ok, next_layout} <- moved do
        next_layout =
          if args.focus do
            next_floating =
              if floating_pane?(next_layout["floating"], pane_id),
                do: bump_floating_z(next_layout["floating"], pane_id),
                else: next_layout["floating"]

            %{next_layout | "active_pane_id" => pane_id, "floating" => next_floating}
          else
            next_layout
          end

        validate(next_layout)
      end
    end
  end

  defp insert_new_pane(layout, pane_id, kind, args) do
    if map_size(layout["panes"]) >= @max_panes do
      {:error, "maximum pane limit (#{@max_panes}) reached"}
    else
      target = Map.get(args, :target, "tile")

      new_pane = %{
        "id" => pane_id,
        "kind" => kind,
        "title" => Map.get(args, :title) || default_pane_title(kind, args.params),
        "closable" => true,
        "params" => args.params
      }

      next_panes = layout["panes"] |> Map.put(pane_id, new_pane) |> normalize_chat_closable()

      case target do
        "float" ->
          if length(layout["floating"]) >= @max_floating do
            {:error, "maximum floating window limit (#{@max_floating}) reached"}
          else
            entry = build_floating_entry(layout["floating"], pane_id, args)
            next_active = if args.focus, do: pane_id, else: layout["active_pane_id"]

            layout
            |> Map.merge(%{
              "preset_id" => nil,
              "active_pane_id" => next_active,
              "panes" => next_panes,
              "floating" => layout["floating"] ++ [entry]
            })
            |> validate()
          end

        "tile" ->
          relative_to = Map.get(args, :relative_to)

          with :ok <- validate_optional_tiled_target(layout["root"], relative_to),
               split_id = next_split_id(layout["root"]),
               {:ok, next_root} <-
                 insert_tiled_pane(layout["root"], relative_to, %{
                   pane_id: pane_id,
                   side: args.position,
                   ratio: args.ratio,
                   split_id: split_id
                 }) do
            next_active = if args.focus, do: pane_id, else: layout["active_pane_id"]

            layout
            |> Map.merge(%{
              "preset_id" => nil,
              "active_pane_id" => next_active,
              "panes" => next_panes,
              "root" => next_root
            })
            |> validate()
          end
      end
    end
  end

  defp default_pane_title("chat", _params), do: "Chat"
  defp default_pane_title("sidebar", _params), do: "Details"
  defp default_pane_title("file_browser", _params), do: "Files"

  defp default_pane_title("file_preview", %{"path" => path})
       when is_binary(path) and path != "" do
    Path.basename(path)
  end

  defp default_pane_title("file_preview", _params), do: "Preview"
  defp default_pane_title("artifact", _params), do: "Artifact"
  defp default_pane_title("extension", _params), do: "Extension"

  # Tree manipulation helpers

  defp insert_tiled_pane(nil, _target_id, %{pane_id: pane_id}) do
    {:ok, leaf_node(pane_id)}
  end

  defp insert_tiled_pane(root, nil, %{pane_id: pane_id} = placement) do
    next_root = wrap_with_split(root, leaf_node(pane_id), placement)
    check_split_depth(next_root)
  end

  defp insert_tiled_pane(root, target_id, %{pane_id: pane_id} = placement) do
    case split_target_leaf(root, target_id, leaf_node(pane_id), placement) do
      {:ok, next_root} -> check_split_depth(next_root)
      :not_found -> {:error, "target pane #{target_id} not found in tiled layout"}
    end
  end

  defp split_target_leaf(
         %{"type" => "pane", "pane_id" => target_id} = leaf,
         target_id,
         new_leaf,
         placement
       ) do
    {:ok, wrap_with_split(leaf, new_leaf, placement)}
  end

  defp split_target_leaf(%{"type" => "pane"}, _target_id, _new_leaf, _placement),
    do: :not_found

  defp split_target_leaf(
         %{"type" => "split", "first" => first, "second" => second} = node,
         target_id,
         new_leaf,
         placement
       ) do
    case split_target_leaf(first, target_id, new_leaf, placement) do
      {:ok, next_first} ->
        {:ok, %{node | "first" => next_first}}

      :not_found ->
        case split_target_leaf(second, target_id, new_leaf, placement) do
          {:ok, next_second} -> {:ok, %{node | "second" => next_second}}
          :not_found -> :not_found
        end
    end
  end

  defp wrap_with_split(existing, new_leaf, %{side: side, ratio: ratio, split_id: split_id}) do
    direction = if side in ["left", "right"], do: "row", else: "col"

    {first, second} =
      if side in ["left", "top"],
        do: {new_leaf, existing},
        else: {existing, new_leaf}

    %{
      "type" => "split",
      "id" => split_id,
      "direction" => direction,
      "ratio" => ratio,
      "first" => first,
      "second" => second
    }
  end

  defp remove_leaf(nil, _pane_id), do: nil
  defp remove_leaf(%{"type" => "pane", "pane_id" => pane_id}, pane_id), do: nil
  defp remove_leaf(%{"type" => "pane"} = leaf, _pane_id), do: leaf

  defp remove_leaf(%{"type" => "split", "first" => first, "second" => second} = node, pane_id) do
    next_first = remove_leaf(first, pane_id)
    next_second = remove_leaf(second, pane_id)

    cond do
      is_nil(next_first) -> next_second
      is_nil(next_second) -> next_first
      true -> %{node | "first" => next_first, "second" => next_second}
    end
  end

  defp swap_leaf_panes(nil, _a, _b), do: nil

  defp swap_leaf_panes(%{"type" => "pane", "pane_id" => a}, a, b), do: leaf_node(b)
  defp swap_leaf_panes(%{"type" => "pane", "pane_id" => b}, a, b), do: leaf_node(a)
  defp swap_leaf_panes(%{"type" => "pane"} = leaf, _a, _b), do: leaf

  defp swap_leaf_panes(%{"type" => "split", "first" => first, "second" => second} = node, a, b) do
    %{node | "first" => swap_leaf_panes(first, a, b), "second" => swap_leaf_panes(second, a, b)}
  end

  defp update_split_ratio(nil, _split_id, _ratio), do: :not_found
  defp update_split_ratio(%{"type" => "pane"}, _split_id, _ratio), do: :not_found

  defp update_split_ratio(%{"type" => "split", "id" => split_id} = node, split_id, ratio) do
    {:ok, %{node | "ratio" => ratio}}
  end

  defp update_split_ratio(
         %{"type" => "split", "first" => first, "second" => second} = node,
         split_id,
         ratio
       ) do
    case update_split_ratio(first, split_id, ratio) do
      {:ok, next_first} ->
        {:ok, %{node | "first" => next_first}}

      :not_found ->
        case update_split_ratio(second, split_id, ratio) do
          {:ok, next_second} -> {:ok, %{node | "second" => next_second}}
          :not_found -> :not_found
        end
    end
  end

  defp check_split_depth(root) do
    if split_depth(root) <= @max_split_depth,
      do: {:ok, root},
      else: {:error, "split depth exceeds maximum of #{@max_split_depth}"}
  end

  defp split_depth(nil), do: 0
  defp split_depth(%{"type" => "pane"}), do: 0

  defp split_depth(%{"type" => "split", "first" => first, "second" => second}) do
    1 + max(split_depth(first), split_depth(second))
  end

  defp tiled_pane_ids(nil), do: []
  defp tiled_pane_ids(%{"type" => "pane", "pane_id" => id}), do: [id]

  defp tiled_pane_ids(%{"type" => "split", "first" => first, "second" => second}) do
    tiled_pane_ids(first) ++ tiled_pane_ids(second)
  end

  defp tiled_pane?(root, pane_id), do: pane_id in tiled_pane_ids(root)

  defp collect_split_ids(nil), do: MapSet.new()
  defp collect_split_ids(%{"type" => "pane"}), do: MapSet.new()

  defp collect_split_ids(%{"type" => "split", "id" => id, "first" => first, "second" => second}) do
    MapSet.new([id])
    |> MapSet.union(collect_split_ids(first))
    |> MapSet.union(collect_split_ids(second))
  end

  defp next_split_id(root) do
    existing = collect_split_ids(root)

    Enum.find_value(1..1000, fn n ->
      candidate = "split-#{n}"
      if not MapSet.member?(existing, candidate), do: candidate
    end)
  end

  defp leaf_node(pane_id) do
    %{"type" => "pane", "id" => leaf_id_for(pane_id), "pane_id" => pane_id}
  end

  defp leaf_id_for(pane_id) do
    candidate = "leaf-" <> pane_id

    if byte_size(candidate) <= 64 do
      candidate
    else
      digest = :crypto.hash(:sha256, pane_id) |> Base.encode16(case: :lower) |> binary_part(0, 12)
      "leaf-" <> digest
    end
  end

  # Floating & region helpers

  defp floating_pane?(floating, pane_id) do
    Enum.any?(floating, &(&1["pane_id"] == pane_id))
  end

  defp max_floating_z(floating) do
    floating
    |> Enum.map(& &1["z"])
    |> Enum.max(fn -> 0 end)
  end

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
    next_root = remove_leaf(layout["root"], pane_id)
    next_floating = Enum.reject(layout["floating"], &(&1["pane_id"] == pane_id))
    {next_root, next_floating}
  end

  defp ensure_tiled_fallback(nil, [first | _] = floating) do
    top = Enum.max_by(floating, & &1["z"], fn -> first end)
    {leaf_node(top["pane_id"]), Enum.reject(floating, &(&1["pane_id"] == top["pane_id"]))}
  end

  defp ensure_tiled_fallback(root, floating), do: {root, floating}

  defp pick_fallback_active_pane(root, floating) do
    case tiled_pane_ids(root) do
      [first | _] ->
        first

      [] ->
        floating
        |> Enum.max_by(& &1["z"])
        |> Map.fetch!("pane_id")
    end
  end

  # Guard & template helpers

  defp fetch_open_pane(layout, pane_id) do
    case Map.fetch(layout["panes"], pane_id) do
      {:ok, pane} -> {:ok, pane}
      :error -> {:error, "pane #{pane_id} not found"}
    end
  end

  defp ensure_closable_chat(layout, %{"kind" => "chat"}) do
    chat_count =
      layout["panes"]
      |> Map.values()
      |> Enum.count(&(&1["kind"] == "chat"))

    if chat_count <= 1, do: {:error, "cannot close primary chat pane"}, else: :ok
  end

  defp ensure_closable_chat(_layout, _pane), do: :ok

  defp ensure_pane_tiled(root, pane_id) do
    if tiled_pane?(root, pane_id),
      do: :ok,
      else: {:error, "pane #{pane_id} is not tiled"}
  end

  defp validate_optional_tiled_target(_root, nil), do: :ok
  defp validate_optional_tiled_target(root, target_id), do: ensure_pane_tiled(root, target_id)

  defp ensure_pane_floating(floating, pane_id) do
    if floating_pane?(floating, pane_id),
      do: :ok,
      else: {:error, "pane #{pane_id} is not floating"}
  end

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

  defp maybe_put_title(pane, %{title: title}), do: Map.put(pane, "title", title)
  defp maybe_put_title(pane, _args), do: pane

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, key, val), do: Map.put(map, key, val)

  defp template_params(kind, _params) when kind in ["chat", "sidebar"], do: %{}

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
end
