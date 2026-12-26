defmodule H.Session.Server.Ephemeral do
  @moduledoc """
  Transient per-conversation streaming accumulator and timer handles for
  `H.Session.Server.Stream`.

  Only projected text/output fields are periodically flushed to the `"live"`
  conversation document; `emit_timer` and `flush_timer` never enter storage.
  """

  defstruct thinking: "",
            text: "",
            tool_calls: %{},
            tool_order: [],
            tool_outputs: %{},
            user_shell_output: nil,
            dirty: false,
            pending_ops: [],
            emit_timer: nil,
            flush_timer: nil

  @type t :: %__MODULE__{
          thinking: String.t(),
          text: String.t(),
          tool_calls: %{optional(term()) => map()},
          tool_order: [term()],
          tool_outputs: %{optional(String.t()) => String.t()},
          user_shell_output: nil | String.t(),
          dirty: boolean(),
          pending_ops: [H.Document.op()],
          emit_timer: nil | {reference(), reference()},
          flush_timer: nil | {reference(), reference()}
        }
end
