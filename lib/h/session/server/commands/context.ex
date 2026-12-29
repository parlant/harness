defmodule H.Session.Server.Commands.Context do
  @moduledoc false

  @enforce_keys [:from, :command, :cid, :request_id, :fingerprint, :args, :now]
  defstruct [:from, :command, :cid, :request_id, :fingerprint, :args, :now]

  @type t :: %__MODULE__{
          from: GenServer.from() | nil,
          command: String.t(),
          cid: pos_integer(),
          request_id: String.t(),
          fingerprint: String.t(),
          args: map(),
          now: integer()
        }

  @spec raw_item(t()) :: {:command, GenServer.from() | nil, map()}
  def raw_item(%__MODULE__{} = ctx) do
    {:command, ctx.from,
     %{
       command: ctx.command,
       conversation_id: ctx.cid,
       request_id: ctx.request_id,
       args: ctx.args
     }}
  end
end
