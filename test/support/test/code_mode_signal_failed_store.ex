defmodule H.Test.CodeModeSignalFailedStore do
  @moduledoc false

  def commit(_state, _batches), do: {:error, :eio}
end
