defmodule H.Test.DiscoveryTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "discovery_probe"

  @impl true
  def description, do: "Read a test value without external effects."

  @impl true
  def code_mode,
    do: %{id: "probe.read", summary: "Read a disposable probe value.", version: 1}

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{"value" => %{"type" => "string"}},
      "required" => ["value"],
      "additionalProperties" => false
    }
  end

  @impl true
  def replay, do: :safe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(args, _context) do
    {:ok,
     %{
       content: [%{"type" => "text", "text" => args["value"]}],
       details: %{"private_fixture" => "must not reach reducer"},
       is_error: false,
       diagnostic: nil
     }}
  end
end
