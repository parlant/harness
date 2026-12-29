defmodule H.Test.CodeModeTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "code"

  @impl true
  def description, do: "Fake pure Code Mode evaluator for coordinator tests."

  @impl true
  def parameters_schema, do: H.Tools.Code.parameters_schema()

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(%{"source" => "reduce"}, context) do
    {:ok, H.Tools.Code.output(%{"count" => length(context.code_mode_results)})}
  end

  @impl true
  def execute(args, _context), do: {:ok, H.Tools.Code.output(args["input"])}
end
