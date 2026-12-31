defmodule HWeb.SessionLive.TreeState do
  @moduledoc """
  Cohesive ephemeral UI state for the session turn-step tree dialog in `HWeb.SessionLive`.
  """

  alias HWeb.SessionTree

  @type t :: %__MODULE__{
          raw: map() | nil,
          view: map(),
          filter: String.t(),
          query: String.t(),
          folded_ids: MapSet.t(String.t()),
          error: String.t() | nil
        }

  defstruct raw: nil,
            view: SessionTree.project(nil),
            filter: "default",
            query: "",
            folded_ids: MapSet.new(),
            error: nil

  @doc "Builds a fresh `%TreeState{}` projected for `conversation_id`."
  @spec new(String.t()) :: t()
  def new(conversation_id \\ "1")

  def new(conversation_id) when is_binary(conversation_id) do
    %__MODULE__{view: SessionTree.project(nil, current_conversation_id: conversation_id)}
  end

  @doc "Maps raw turn-step entry kinds to compact tree badge labels."
  @spec kind_label(String.t()) :: String.t()
  def kind_label("user"), do: "user"
  def kind_label("assistant"), do: "assistant"
  def kind_label("tool_result"), do: "tool"
  def kind_label("user_shell"), do: "shell"
  def kind_label("compaction"), do: "compact"
  def kind_label(other), do: other
end
