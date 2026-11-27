defmodule H.Test.WorkspaceScanGate do
  @moduledoc false

  # Only a fixture. Simulates a delayed open or a stall before the next batch
  # without touching TCC, a real mount, or a protected folder.
  def scanner(owner, path, operation) do
    %{
      open: fn
        ^path -> open(path, owner, operation)
        other -> Scandir.open(other)
      end,
      next: &next/2,
      close: &close/1
    }
  end

  defp open(path, owner, operation) do
    if operation == :open, do: wait(owner, :open)

    case Scandir.open(path) do
      {:ok, cursor} -> {:ok, {:gate, cursor, owner, operation}}
      error -> error
    end
  end

  defp next({:gate, cursor, owner, operation}, budget) do
    if operation == :next do
      case Process.get({__MODULE__, cursor}) do
        nil -> Process.put({__MODULE__, cursor}, true)
        true -> wait(owner, :next)
      end
    end

    Scandir.next(cursor, budget)
  end

  defp next(cursor, budget), do: Scandir.next(cursor, budget)

  defp close({:gate, cursor, owner, _operation}) do
    Process.delete({__MODULE__, cursor})
    result = Scandir.close(cursor)
    send(owner, {:scan_closed, self()})
    result
  end

  defp close(cursor), do: Scandir.close(cursor)

  defp wait(owner, operation) do
    send(owner, {:scan_gate, operation, self()})

    receive do
      :release_scan -> :ok
    after
      5_000 -> raise "test fixture gate was not released"
    end
  end
end
