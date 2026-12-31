defmodule H.WorkspaceLayout.Tree do
  @moduledoc false

  alias H.WorkspaceLayout.Validation

  @spec leaf_node(String.t()) :: map()
  def leaf_node(pane_id) do
    %{
      "type" => "pane",
      "id" => Validation.leaf_id_for(pane_id),
      "pane_id" => pane_id,
      "tabs" => [pane_id]
    }
  end

  @spec leaf_tabs(map()) :: [String.t()]
  def leaf_tabs(%{"tabs" => tabs}) when is_list(tabs) and tabs != [], do: tabs
  def leaf_tabs(%{"pane_id" => id}), do: [id]

  @spec leaf_contains?(map(), String.t()) :: boolean()
  def leaf_contains?(%{"type" => "pane", "pane_id" => active_id} = leaf, pane_id) do
    active_id == pane_id or pane_id in leaf_tabs(leaf)
  end

  @spec tiled_pane_ids(map() | nil) :: [String.t()]
  def tiled_pane_ids(nil), do: []
  def tiled_pane_ids(%{"type" => "pane"} = leaf), do: leaf_tabs(leaf)

  def tiled_pane_ids(%{"type" => "split", "first" => first, "second" => second}),
    do: tiled_pane_ids(first) ++ tiled_pane_ids(second)

  @spec active_tiled_pane_ids(map() | nil) :: [String.t()]
  def active_tiled_pane_ids(nil), do: []
  def active_tiled_pane_ids(%{"type" => "pane", "pane_id" => id}), do: [id]

  def active_tiled_pane_ids(%{"type" => "split", "first" => first, "second" => second}),
    do: active_tiled_pane_ids(first) ++ active_tiled_pane_ids(second)

  @spec tiled_pane?(map() | nil, String.t()) :: boolean()
  def tiled_pane?(root, pane_id), do: pane_id in tiled_pane_ids(root)

  @spec find_leaf_for_pane(map() | nil, String.t()) :: map() | nil
  def find_leaf_for_pane(nil, _pane_id), do: nil

  def find_leaf_for_pane(%{"type" => "pane"} = leaf, pane_id) do
    if leaf_contains?(leaf, pane_id), do: leaf, else: nil
  end

  def find_leaf_for_pane(%{"type" => "split", "first" => first, "second" => second}, pane_id) do
    find_leaf_for_pane(first, pane_id) || find_leaf_for_pane(second, pane_id)
  end

  @spec same_tiled_leaf?(map() | nil, String.t(), String.t()) :: boolean()
  def same_tiled_leaf?(root, pane_id, target_id) do
    case find_leaf_for_pane(root, target_id) do
      %{"type" => "pane"} = leaf -> leaf_contains?(leaf, pane_id)
      nil -> false
    end
  end

  @spec find_sibling_tab(map() | nil, String.t()) :: String.t() | nil
  def find_sibling_tab(root, pane_id) do
    case find_leaf_for_pane(root, pane_id) do
      %{"tabs" => tabs} when length(tabs) > 1 ->
        pick_replacement_tab(tabs, pane_id, List.delete(tabs, pane_id))

      _ ->
        nil
    end
  end

  @spec resolve_move_anchor(map() | nil, String.t(), String.t()) :: :noop | {:ok, String.t()}
  def resolve_move_anchor(root, pane_id, pane_id) do
    case find_leaf_for_pane(root, pane_id) do
      %{"tabs" => tabs} when length(tabs) > 1 -> {:ok, hd(List.delete(tabs, pane_id))}
      _ -> :noop
    end
  end

  def resolve_move_anchor(_root, _pane_id, target_id), do: {:ok, target_id}

  @spec place_tiled_pane(map() | nil, String.t() | nil, String.t(), String.t(), float()) ::
          {:ok, map()} | {:error, String.t()}
  def place_tiled_pane(root, target_id, pane_id, side, ratio) do
    placement = %{pane_id: pane_id, side: side, ratio: ratio, split_id: next_split_id(root)}
    insert_tiled_pane(root, target_id, placement)
  end

  @spec remove_leaf(map() | nil, String.t()) :: map() | nil
  def remove_leaf(nil, _pane_id), do: nil

  def remove_leaf(%{"type" => "pane"} = leaf, pane_id) do
    tabs = leaf_tabs(leaf)

    if pane_id in tabs do
      case List.delete(tabs, pane_id) do
        [] ->
          nil

        remaining ->
          next_active =
            if leaf["pane_id"] == pane_id,
              do: pick_replacement_tab(tabs, pane_id, remaining),
              else: leaf["pane_id"]

          %{leaf | "pane_id" => next_active, "tabs" => remaining}
      end
    else
      leaf
    end
  end

  def remove_leaf(%{"type" => "split", "first" => first, "second" => second} = node, pane_id) do
    next_first = remove_leaf(first, pane_id)
    next_second = remove_leaf(second, pane_id)

    cond do
      is_nil(next_first) -> next_second
      is_nil(next_second) -> next_first
      true -> %{node | "first" => next_first, "second" => next_second}
    end
  end

  @spec swap_leaf_panes(map() | nil, String.t(), String.t()) :: map() | nil
  def swap_leaf_panes(nil, _a, _b), do: nil

  def swap_leaf_panes(%{"type" => "pane"} = leaf, a, b) do
    tabs = leaf_tabs(leaf)
    has_a? = a in tabs
    has_b? = b in tabs

    cond do
      has_a? and has_b? ->
        %{leaf | "pane_id" => a, "tabs" => Enum.map(tabs, &swap_tab_id(&1, a, b))}

      tabs == [a] ->
        leaf_node(b)

      tabs == [b] ->
        leaf_node(a)

      has_a? or has_b? ->
        %{
          leaf
          | "pane_id" => swap_tab_id(leaf["pane_id"], a, b),
            "tabs" => Enum.map(tabs, &swap_tab_id(&1, a, b))
        }

      true ->
        leaf
    end
  end

  def swap_leaf_panes(%{"type" => "split", "first" => first, "second" => second} = node, a, b) do
    %{node | "first" => swap_leaf_panes(first, a, b), "second" => swap_leaf_panes(second, a, b)}
  end

  @spec activate_leaf_tab(map() | nil, String.t()) :: map() | nil
  def activate_leaf_tab(nil, _pane_id), do: nil

  def activate_leaf_tab(%{"type" => "pane"} = leaf, pane_id) do
    if leaf_contains?(leaf, pane_id), do: %{leaf | "pane_id" => pane_id}, else: leaf
  end

  def activate_leaf_tab(%{"type" => "split", "first" => first, "second" => second} = node, id) do
    %{node | "first" => activate_leaf_tab(first, id), "second" => activate_leaf_tab(second, id)}
  end

  @spec add_tab_to_leaf(map() | nil, String.t() | nil, String.t(), non_neg_integer() | nil) ::
          map()
  def add_tab_to_leaf(nil, _target_id, pane_id, _index), do: leaf_node(pane_id)

  def add_tab_to_leaf(%{"type" => "pane"} = leaf, target_id, pane_id, index) do
    if leaf_contains?(leaf, target_id) do
      tabs = leaf_tabs(leaf)

      next_tabs =
        if is_integer(index),
          do: List.insert_at(tabs, min(index, length(tabs)), pane_id),
          else: tabs ++ [pane_id]

      %{leaf | "pane_id" => pane_id, "tabs" => next_tabs}
    else
      leaf
    end
  end

  def add_tab_to_leaf(
        %{"type" => "split", "first" => first, "second" => second} = node,
        target_id,
        pane_id,
        index
      ) do
    %{
      node
      | "first" => add_tab_to_leaf(first, target_id, pane_id, index),
        "second" => add_tab_to_leaf(second, target_id, pane_id, index)
    }
  end

  @spec reorder_leaf_tab(map() | nil, String.t(), String.t(), non_neg_integer() | nil) ::
          map() | nil
  def reorder_leaf_tab(nil, _pane_id, _target_id, _index), do: nil

  def reorder_leaf_tab(%{"type" => "pane"} = leaf, pane_id, target_id, index) do
    tabs = leaf_tabs(leaf)

    if pane_id in tabs and target_id in tabs do
      %{
        leaf
        | "pane_id" => pane_id,
          "tabs" => compute_reordered_tabs(tabs, pane_id, target_id, index)
      }
    else
      leaf
    end
  end

  def reorder_leaf_tab(
        %{"type" => "split", "first" => first, "second" => second} = node,
        pane_id,
        target_id,
        index
      ) do
    %{
      node
      | "first" => reorder_leaf_tab(first, pane_id, target_id, index),
        "second" => reorder_leaf_tab(second, pane_id, target_id, index)
    }
  end

  @spec update_split_ratio(map() | nil, String.t(), float()) :: {:ok, map()} | :not_found
  def update_split_ratio(nil, _split_id, _ratio), do: :not_found
  def update_split_ratio(%{"type" => "pane"}, _split_id, _ratio), do: :not_found

  def update_split_ratio(%{"type" => "split", "id" => split_id} = node, split_id, ratio),
    do: {:ok, %{node | "ratio" => ratio}}

  def update_split_ratio(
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

  # Private helpers

  defp insert_tiled_pane(nil, _target_id, %{pane_id: pane_id}), do: {:ok, leaf_node(pane_id)}

  defp insert_tiled_pane(root, nil, %{pane_id: pane_id} = placement) do
    root |> wrap_with_split(leaf_node(pane_id), placement) |> check_split_depth()
  end

  defp insert_tiled_pane(root, target_id, %{pane_id: pane_id} = placement) do
    case split_target_leaf(root, target_id, leaf_node(pane_id), placement) do
      {:ok, next_root} -> check_split_depth(next_root)
      :not_found -> {:error, "target pane #{target_id} not found in tiled layout"}
    end
  end

  defp split_target_leaf(%{"type" => "pane"} = leaf, target_id, new_leaf, placement) do
    if leaf_contains?(leaf, target_id),
      do: {:ok, wrap_with_split(leaf, new_leaf, placement)},
      else: :not_found
  end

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
      if side in ["left", "top"], do: {new_leaf, existing}, else: {existing, new_leaf}

    %{
      "type" => "split",
      "id" => split_id,
      "direction" => direction,
      "ratio" => ratio,
      "first" => first,
      "second" => second
    }
  end

  defp swap_tab_id(id, a, b) when id == a, do: b
  defp swap_tab_id(id, a, b) when id == b, do: a
  defp swap_tab_id(id, _a, _b), do: id

  defp compute_reordered_tabs(tabs, pane_id, pane_id, nil), do: tabs

  defp compute_reordered_tabs(tabs, pane_id, _target_id, index) when is_integer(index) do
    tabs_without = List.delete(tabs, pane_id)
    List.insert_at(tabs_without, min(index, length(tabs_without)), pane_id)
  end

  defp compute_reordered_tabs(tabs, pane_id, target_id, nil) do
    tabs_without = List.delete(tabs, pane_id)
    target_idx = Enum.find_index(tabs_without, &(&1 == target_id)) || length(tabs_without) - 1
    List.insert_at(tabs_without, target_idx + 1, pane_id)
  end

  defp pick_replacement_tab(tabs, removed_id, remaining) do
    idx = Enum.find_index(tabs, &(&1 == removed_id)) || 0
    Enum.at(remaining, min(idx, length(remaining) - 1))
  end

  defp check_split_depth(root) do
    max_split_depth = Validation.max_split_depth()

    if split_depth(root) <= max_split_depth,
      do: {:ok, root},
      else: {:error, "split depth exceeds maximum of #{max_split_depth}"}
  end

  defp split_depth(nil), do: 0
  defp split_depth(%{"type" => "pane"}), do: 0

  defp split_depth(%{"type" => "split", "first" => first, "second" => second}),
    do: 1 + max(split_depth(first), split_depth(second))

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
end
