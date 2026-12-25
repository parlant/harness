defmodule H.Credentials.Redacted do
  @moduledoc """
  Inspect-safe wrapper for secret credential values (`token`, `api_key`, etc.)
  held in runtime configuration structs.
  """

  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: term()}

  defimpl Inspect do
    def inspect(_struct, _opts), do: "#H.Credentials.Redacted<[REDACTED]>"
  end
end
