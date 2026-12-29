defmodule H.Test.CodeModeTool do
  @moduledoc false
  @behaviour H.Tool
  def name, do: "code"
  def description, do: "Fake pure Code Mode evaluator for coordinator tests."
  def parameters_schema, do: H.Tools.Code.parameters_schema()
  def replay, do: :unsafe
  def mutating?, do: false

  def execute(%{"source" => "reduce"}, context) do
    {:ok, H.Tools.Code.output(%{"count" => length(context.code_mode_results)})}
  end

  def execute(args, _context), do: {:ok, H.Tools.Code.output(args["input"])}
end
