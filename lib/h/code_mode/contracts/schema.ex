defmodule H.CodeMode.Contracts.Schema do
  @moduledoc false

  @max_bytes 4096
  @max_nodes 128
  @max_depth 6
  @unsupported ~w($ref $dynamicRef $recursiveRef allOf not if then else dependentSchemas dependencies patternProperties unevaluatedProperties unevaluatedItems)

  # Deliberately a lossy display, never a validator or a schema/code evaluator.
  # Bounds apply to generated text, not the original definition retained by enrich.
  def render(schema) do
    {text, _remaining} = render(schema, 0, @max_nodes)
    text
  end

  def literal_id(id) do
    case quoted(id, 128) do
      {:ok, text} -> text
      :error -> "string"
    end
  end

  defp render(_, depth, remaining) when depth > @max_depth or remaining <= 0,
    do: {"unknown", 0}

  defp render(false, _, remaining), do: {"never", remaining - 1}

  defp render(schema, depth, remaining) when is_map(schema) and not is_struct(schema) do
    {text, remaining} =
      if Enum.any?(@unsupported, &Map.has_key?(schema, &1)),
        do: {"unknown", remaining - 1},
        else: shape(schema, depth, remaining - 1)

    if byte_size(text) <= @max_bytes, do: {text, remaining}, else: {"unknown", remaining}
  end

  defp render(_, _, remaining), do: {"unknown", remaining - 1}

  defp shape(%{"const" => value}, _, remaining), do: {literal(value), remaining}

  defp shape(%{"enum" => values}, _, remaining) do
    if short_list?(values, 16) and values != [],
      do: {union(Enum.map(values, &literal/1)), remaining},
      else: {"unknown", remaining}
  end

  defp shape(%{"oneOf" => branches}, depth, remaining),
    do: branches(branches, depth, remaining)

  defp shape(%{"anyOf" => branches}, depth, remaining),
    do: branches(branches, depth, remaining)

  defp shape(%{"type" => types} = schema, depth, remaining) when is_list(types) do
    if short_list?(types, 8) and types != [] and Enum.all?(types, &is_binary/1) do
      types
      |> Enum.map(&Map.put(schema, "type", &1))
      |> branches(depth, remaining)
    else
      {"unknown", remaining}
    end
  end

  defp shape(%{"type" => "object"} = schema, depth, remaining),
    do: object(schema, depth, remaining)

  defp shape(%{"type" => "array", "prefixItems" => _}, _, remaining),
    do: {"unknown", remaining}

  defp shape(%{"type" => "array", "items" => items}, _, remaining) when is_list(items),
    do: {"unknown", remaining}

  defp shape(%{"type" => "array"} = schema, depth, remaining) do
    {item, remaining} = render(Map.get(schema, "items", true), depth + 1, remaining)
    {"Array<#{item}>", remaining}
  end

  defp shape(%{"type" => type}, _, remaining) when type in ["number", "integer"],
    do: {"number", remaining}

  defp shape(%{"type" => type}, _, remaining) when type in ["string", "boolean", "null"],
    do: {type, remaining}

  defp shape(_, _, remaining), do: {"unknown", remaining}

  defp branches(values, depth, remaining) do
    if short_list?(values, 8) and values != [] do
      {types, remaining} = Enum.map_reduce(values, remaining, &render(&1, depth + 1, &2))
      {union(types), remaining}
    else
      {"unknown", remaining}
    end
  end

  defp union(types) do
    if "unknown" in types, do: "unknown", else: Enum.join(Enum.uniq(types), " | ")
  end

  defp object(schema, depth, remaining) do
    properties = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])

    if valid_properties?(properties, required) do
      {fields, remaining} =
        properties
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map_reduce(remaining, fn {name, child}, remaining ->
          {:ok, name_text} = quoted(name, 256)
          optional = if name in required, do: "", else: "?"
          {type, remaining} = render(child, depth + 1, remaining)
          {"#{name_text}#{optional}: #{type}", remaining}
        end)

      # An unknown index signature does not contradict named property types.
      # additionalProperties schemas remain authoritative in input_schema.
      fields =
        if Map.get(schema, "additionalProperties") == false,
          do: fields,
          else: ["[key: string]: unknown" | fields]

      {"{ #{Enum.join(fields, "; ")} }", remaining}
    else
      {"unknown", remaining}
    end
  end

  defp valid_properties?(properties, required)
       when is_map(properties) and not is_struct(properties) and map_size(properties) <= 24 do
    short_list?(required, 24) and
      Enum.all?(required, &Map.has_key?(properties, &1)) and
      Enum.all?(properties, fn {name, _} -> match?({:ok, _}, quoted(name, 256)) end)
  end

  defp valid_properties?(_, _), do: false

  defp literal(value) when is_binary(value) do
    case quoted(value, 256) do
      {:ok, text} -> text
      :error -> "unknown"
    end
  end

  defp literal(value) when is_boolean(value) or is_nil(value), do: JSON.encode!(value)

  defp literal(value) when is_integer(value) and abs(value) <= 9_007_199_254_740_991,
    do: Integer.to_string(value)

  defp literal(value) when is_float(value), do: JSON.encode!(value)
  defp literal(_), do: "unknown"

  # JSON quoting plus JS line-separator and HTML delimiter escaping. Never splice
  # schema descriptions, defaults, titles, examples or property names as source.
  defp quoted(value, max) when is_binary(value) and byte_size(value) <= max do
    if String.valid?(value) do
      text =
        value
        |> JSON.encode!()
        |> String.replace("\u2028", "\\u2028")
        |> String.replace("\u2029", "\\u2029")
        |> String.replace("<", "\\u003c")
        |> String.replace(">", "\\u003e")
        |> String.replace("&", "\\u0026")

      {:ok, text}
    else
      :error
    end
  end

  defp quoted(_, _), do: :error

  defp short_list?([], _), do: true
  defp short_list?([_ | tail], remaining) when remaining > 0, do: short_list?(tail, remaining - 1)
  defp short_list?(_, _), do: false
end
