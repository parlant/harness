defmodule H.WorkspaceLayout do
  @moduledoc """
  Pure, validated 2D dynamic tiling and floating-window layout model for a
  workbench arrangement.

  Layouts are plain JSON-compatible string-keyed maps with bounded pane counts
  (at most 16 total panes, at most 8 floating panes, and maximum split tree
  depth 6). Layouts may contain zero, one, or multiple `"chat"` panes (or zero
  open panes altogether when all panes have been closed).

  No atoms are created from external input; all untrusted maps are validated
  through `H.Schema`.
  """

  alias H.WorkspaceLayout.{Reducer, Validation}

  @type t :: %{String.t() => term()}

  @doc """
  Returns the default modular workspace layout (`"preset_id" => "default"`):
  `"chat"` on the left (`ratio: 0.72`) and stacked `"sidebar"` (Session details),
  `"conversations"`, and `"inbox"` panes on the right.
  """
  @spec default() :: t()
  defdelegate default(), to: Validation

  @doc "Returns the single-pane tiled `\"chat\"` focused workspace layout (`\"preset_id\" => \"focused-chat\"`)."
  @spec focused_chat() :: t()
  defdelegate focused_chat(), to: Validation

  @doc """
  Returns the session-independent launcher workbench layout (`"preset_id" => "empty-workbench"`):
  `"workspaces"` on the left (`ratio: 0.68`) and `"inbox"` (`"Sessions"`, all folders) on the right.
  """
  @spec empty_workbench() :: t()
  defdelegate empty_workbench(), to: Validation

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
  defdelegate validate(raw), to: Validation

  @doc """
  Validates raw action arguments for `apply_action/2` and `"workspace"` commands.
  Returns an atom-keyed validated action map.
  """
  @spec validate_action_args(term()) :: {:ok, map()} | {:error, String.t()}
  defdelegate validate_action_args(raw), to: Validation

  @doc """
  Pure reducer applying a workspace layout action to `layout`.

  Accepts atom- or string-keyed action maps normalized via `H.Schema`.
  Returns `{:ok, next_layout} | {:error, reason}`.
  """
  @spec apply_action(t(), map()) :: {:ok, t()} | {:error, String.t()}
  defdelegate apply_action(layout, action_map), to: Reducer

  @doc """
  Converts a layout into a reusable preset template.

  Preserves pane kinds, split structure, tab groups, ratios, and floating
  geometry while stripping session-specific state:
    * `"file_browser"` retains `"tab"` and strips pinned `"commit"` SHAs.
    * `"file_preview"` retains `"path"` and `"readonly"`, plus `"source"` only
      when `"working"` or `"head"`.
    * `"artifact"` strips session-specific `"artifact_id"` and keeps `"view"`.
    * `"extension"` retains `"ext_id"`, `"pane_slug"`, and generic params.
    * `"inbox"` retains filter/scope params (`"scope"`, `"mode"`, `"subsessions"`).
    * `"workspaces"` retains `"env_id"` and `"path"`.
    * `"settings"` retains `"tab"` and `"provider"`.
    * `"chat"`, `"sidebar"`, `"conversations"`, `"agent_settings"`,
      `"tool_inspection"`, `"session_tree"`, and `"slash_help"` normalize
      `params` to `%{}`.
  """
  @spec to_preset_template(t()) :: {:ok, t()} | {:error, String.t()}
  defdelegate to_preset_template(layout), to: Validation

  @doc """
  Applies a preset map (`%{"id" => id, "layout" => layout}`) or raw layout
  template onto `current_layout`.

  When a pane in the preset shares the same `id` and `kind` as an open pane in
  `current_layout`, session-specific `params` keys from `current_layout` are
  preserved whenever the preset does not explicitly specify those keys.
  """
  @spec apply_preset(t(), map()) :: {:ok, t()} | {:error, String.t()}
  defdelegate apply_preset(current_layout, preset), to: Validation

  @doc "Checks whether `value` matches the pane identifier format."
  @spec valid_pane_id?(term()) :: boolean()
  defdelegate valid_pane_id?(value), to: Validation

  @doc "Checks whether `value` is a supported pane kind string."
  @spec valid_kind?(term()) :: boolean()
  defdelegate valid_kind?(value), to: Validation
end
