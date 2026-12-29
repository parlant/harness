defmodule H.Test.CodeModeTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "code"

  @impl true
  def description, do: "Fake live Code Mode evaluator for coordinator tests."

  @impl true
  def parameters_schema, do: H.Tools.Code.parameters_schema()

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(%{"source" => "literal", "input" => value}, _context),
    do: {:ok, H.Tools.Code.output(value)}

  @impl true
  def execute(args, context) do
    results =
      Enum.map(args["input"] || [], fn call ->
        outcome =
          if args["source"] == "delegated",
            do: delegated_call(context, call),
            else: context.code_mode_call.(call["function"], call["arguments"])

        case outcome do
          {:ok, value} -> value
          {:error, code, message} -> %{"error" => code, "message" => message}
        end
      end)

    {:ok, H.Tools.Code.output(results)}
  end

  def run_delegated_call(callback, call, owner) do
    receive do
      :go -> send(owner, {:call_result, self(), callback.(call["function"], call["arguments"])})
    end
  end

  defp delegated_call(context, call) do
    {child, ref} =
      :erlang.spawn_opt(__MODULE__, :run_delegated_call, [context.code_mode_call, call, self()], [
        :link,
        :monitor
      ])

    try do
      :ok = context.code_mode_call_start.(child)
      send(child, :go)

      receive do
        {:call_result, ^child, result} ->
          receive do
            {:DOWN, ^ref, :process, ^child, :normal} -> result
          end
      end
    after
      Process.unlink(child)
      if Process.alive?(child), do: Process.exit(child, :kill)
      Process.demonitor(ref, [:flush])
    end
  end
end
