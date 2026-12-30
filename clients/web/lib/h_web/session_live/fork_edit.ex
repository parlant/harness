defmodule HWeb.SessionLive.ForkEdit do
  @moduledoc """
  Ephemeral composer state while editing an earlier user prompt to fork a branch or root session.
  """

  @type t :: %__MODULE__{
          entry_id: String.t(),
          source_cid: String.t(),
          predecessor_id: String.t() | nil,
          saved_draft: String.t(),
          images: [map()]
        }

  @enforce_keys [:entry_id, :source_cid]
  defstruct [
    :entry_id,
    :source_cid,
    predecessor_id: nil,
    saved_draft: "",
    images: []
  ]
end
