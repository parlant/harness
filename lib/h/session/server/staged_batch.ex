defmodule H.Session.Server.StagedBatch do
  @moduledoc """
  Transient staged commit envelope drained and committed in order by
  `H.Session.Server`.

  Only `writes` cross the `H.Storage.commit/2` persistence boundary; runtime
  reply targets (`reply_from`), post-commit `effects`, and mailbox replay items
  (`raw_item`) remain in transient coordinator memory.
  """

  alias H.Session.Server.ConversationEvents

  @enforce_keys [:raw_item]
  defstruct raw_item: nil,
            state_before: nil,
            writes: [],
            conv_events: %{},
            submissions: [],
            effects: [],
            reply_from: nil,
            receipt: nil

  @type t :: %__MODULE__{
          raw_item: term(),
          state_before: nil | map(),
          writes: [H.Storage.write()],
          conv_events: %{pos_integer() => ConversationEvents.t()},
          submissions: [map()],
          effects: [term()],
          reply_from: nil | GenServer.from(),
          receipt: nil | map()
        }
end
