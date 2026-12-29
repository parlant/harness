defmodule H.Test.CodeModeErrorTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "error_fixture"

  @impl true
  def description, do: "Public error projection fixture."

  @impl true
  def code_mode, do: %{id: "test.error", summary: "Error projection fixture.", version: 1}

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{"mode" => %{"type" => "string", "enum" => ["public", "empty", "long"]}},
      "required" => ["mode"],
      "additionalProperties" => false
    }
  end

  @impl true
  def replay, do: :safe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(%{"mode" => mode}, _context) do
    text =
      case mode do
        "public" -> "Visible failure: check the supplied path."
        "empty" -> "  "
        "long" -> "Visible prefix: " <> String.duplicate("🙂", 3000)
      end

    {:error,
     %{
       content: [
         %{"type" => "text", "text" => text},
         %{"type" => "thinking", "text" => "PRIVATE_REASONING_SENTINEL"}
       ],
       details: %{"private" => "PRIVATE_DETAILS_SENTINEL"},
       is_error: true,
       diagnostic: "fixture_error"
     }}
  end
end
