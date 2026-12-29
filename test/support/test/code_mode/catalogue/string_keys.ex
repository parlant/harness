defmodule H.Test.CodeMode.Catalogue.StringKeys do
  @moduledoc false
  @behaviour H.Tool

  if {:code_mode, 0} in H.Tool.behaviour_info(:callbacks) do
    @impl true
  end

  def code_mode,
    do: %{
      "id" => "editor.buffer_summary",
      "summary" => "Summary",
      "aliases" => [],
      "tags" => [],
      "version" => 1
    }

  @impl true
  def name, do: "string_keys"
  @impl true
  def description, do: "Summarize unsaved buffers and cursor selection in an editor."
  @impl true
  def parameters_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "selection_range" => %{
          "type" => "string",
          "description" => "Restrict to highlighted region"
        }
      },
      "additionalProperties" => false
    }

  @impl true
  def replay, do: :safe
  @impl true
  def mutating?, do: false
  @impl true
  def execute(_, _), do: raise("discovery must never execute tools")
end
