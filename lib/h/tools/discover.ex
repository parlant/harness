defmodule H.Tools.Discover do
  @moduledoc """
  Pure discovery adapter for the fixed Code Mode catalogue.

  Only `context.code_mode_capabilities` grants authority. Model-facing tool
  selections, string-keyed context data, and submitted arguments cannot grant
  capabilities. This tool performs no filesystem, provider or process work.
  """

  @behaviour H.Tool

  alias H.CodeMode.Catalogue

  @impl true
  def name, do: "discover"

  @impl true
  def description do
    "Search authorized Code Mode function cards or describe exact function IDs for explicit sequential plans."
  end

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{
        "op" => %{"type" => "string", "enum" => ["search", "describe"]},
        "query" => %{"type" => "string", "minLength" => 1, "maxLength" => 1024},
        "ids" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 20,
          "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
        },
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 20}
      },
      "required" => ["op"],
      "additionalProperties" => false,
      "oneOf" => [
        %{
          "properties" => %{"op" => %{"const" => "search"}},
          "required" => ["query"],
          "not" => %{"required" => ["ids"]}
        },
        %{
          "properties" => %{"op" => %{"const" => "describe"}},
          "required" => ["ids"],
          "not" => %{"anyOf" => [%{"required" => ["query"]}, %{"required" => ["limit"]}]}
        }
      ]
    }
  end

  @impl true
  def replay, do: :safe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(args, %{code_mode_capabilities: names}) when is_list(names) do
    if valid_names?(names) do
      case request(args, names) do
        {:ok, result} -> {:ok, output(JSON.encode!(result), result, nil)}
        {:error, message} -> {:error, output(message, %{}, "invalid_request")}
      end
    else
      unavailable()
    end
  end

  @impl true
  def execute(_, _), do: unavailable()

  defp valid_names?([]), do: true
  defp valid_names?([name | rest]) when is_binary(name), do: valid_names?(rest)
  defp valid_names?(_), do: false

  defp request(%{"op" => "search", "query" => query} = args, names) do
    if Enum.all?(Map.keys(args), &(&1 in ["op", "query", "limit"])) do
      Catalogue.search(query, names, limit: Map.get(args, "limit", 5))
    else
      {:error, "unexpected discovery fields"}
    end
  end

  defp request(%{"op" => "describe", "ids" => ids} = args, names) do
    if map_size(args) == 2,
      do: Catalogue.describe(ids, names),
      else: {:error, "unexpected discovery fields"}
  end

  defp request(_, _), do: {:error, "expected search with query or describe with ids"}

  defp unavailable do
    {:error, output("Code Mode discovery is unavailable in this context.", %{}, "unavailable")}
  end

  defp output(text, details, diagnostic) do
    %{
      content: [%{"type" => "text", "text" => text}],
      details: details,
      is_error: not is_nil(diagnostic),
      diagnostic: diagnostic
    }
  end
end
