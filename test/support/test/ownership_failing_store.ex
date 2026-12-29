defmodule H.Test.OwnershipFailingStore do
  @moduledoc false

  def commit(observer, _batches) do
    send(observer, :ownership_commit_attempt)
    {:error, :ambiguous_write}
  end
end
