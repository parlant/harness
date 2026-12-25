defmodule H.Session.Server.ConversationEvents do
  @moduledoc """
  Transient per-conversation entry appends and document delta operations bundled
  with a `H.Session.Server.StagedBatch` for post-commit PubSub broadcast.
  """

  defstruct entries: [], doc_ops: %{}

  @type t :: %__MODULE__{
          entries: [map()],
          doc_ops: %{String.t() => [H.Document.op()]}
        }
end
