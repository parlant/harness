defmodule H.Test.CodeMode.Catalogue.Deep do
  @moduledoc false
  @behaviour H.Tool

  if {:code_mode, 0} in H.Tool.behaviour_info(:callbacks) do
    @impl true
  end

  def code_mode,
    do: %{
      id: "editor.buffer_summary",
      summary: "Summarize open buffers",
      aliases: ["buffers"],
      tags: ["editor"],
      version: 1
    }

  @impl true
  def name, do: "deep"
  @impl true
  def description, do: "Summarize unsaved buffers and cursor selection in an editor."
  @impl true
  def parameters_schema,
    do:
      Enum.reduce(1..30, %{"type" => "object"}, fn _, acc ->
        %{"type" => "object", "properties" => %{"nested" => acc}}
      end)

  @impl true
  def replay, do: :safe
  @impl true
  def mutating?, do: false
  @impl true
  def execute(_, _), do: raise("discovery must never execute tools")
end
