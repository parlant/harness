defmodule H.Credentials.CacheEntry do
  @moduledoc false

  @enforce_keys [:token, :expires_at]
  defstruct [:token, :expires_at]

  @type t :: %__MODULE__{token: term(), expires_at: integer()}

  defimpl Inspect do
    def inspect(%{expires_at: expires_at}, _opts) do
      "#H.Credentials.CacheEntry<token: [REDACTED], expires_at: #{expires_at}>"
    end
  end
end
