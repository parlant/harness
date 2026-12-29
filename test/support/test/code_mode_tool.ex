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
        case context.code_mode_call.(call["function"], call["arguments"]) do
          {:ok, value} -> value
          {:error, code, message} -> %{"error" => code, "message" => message}
        end
      end)

    {:ok, H.Tools.Code.output(results)}
  end
end
