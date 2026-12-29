defmodule H.Test.DiscoveryUnicodeTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "unicode_fixture"

  @impl true
  def description, do: String.duplicate("é漢🙂", 700)

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{"text" => %{"type" => "string", "description" => "é漢🙂"}},
      "additionalProperties" => false
    }
  end

  @impl true
  def replay, do: :safe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(_, _), do: raise("discovery must never execute tools")

  @impl true
  def code_mode do
    %{
      id: "unicode.fixture",
      summary: String.duplicate("é漢🙂", 100),
      aliases: ["unicode"],
      tags: ["text"],
      version: 1
    }
  end
end
