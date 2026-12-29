defmodule H.Conversation do
  @moduledoc """
  A linear transcript segment, optionally inheriting another conversation's prefix.

  `parent` describes history, never task ownership or process supervision.
  Own entry IDs are stored newest first for constant-time append.
  """

  @enforce_keys [:id]
  defstruct [:id, :parent, entry_ids: []]

  @type t :: %__MODULE__{
          id: pos_integer(),
          parent: nil | %{conversation_id: pos_integer(), at: pos_integer()},
          entry_ids: [pos_integer()]
        }

  @type branch ::
          t()
          | %{
              required(:id) => pos_integer(),
              required(:entry_ids) => [pos_integer()],
              optional(atom()) => term()
            }

  @doc "Ranks branches by newest own entry or fork creation, without scanning inherited history."
  @spec resume_order([branch()]) :: [branch()]
  def resume_order(conversations) do
    Enum.sort_by(conversations, &activity_id/1, :desc)
  end

  @doc "Gets the default conversation ID, or nil if there are no alternate branches."
  @spec resume_id([branch()]) :: pos_integer() | nil
  def resume_id([_, _ | _] = conversations), do: Enum.max_by(conversations, &activity_id/1).id
  def resume_id(_), do: nil

  defp activity_id(conv), do: max(conv.id, List.first(conv.entry_ids) || 0)
end
