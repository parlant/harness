defmodule H.CodeMode.Catalogue.Snapshot do
  @moduledoc false

  alias H.CodeMode.Catalogue.{Builtins, Ranker}

  @reserved_names ~w(read write edit bash search_history subagent wait_signal workspace code discover)
  @reserved_ids ~w(fs.read fs.write fs.edit exec.bash history.search agents.wait agents.start agents.await signals.wait workspace.get workspace.open_pane workspace.close_pane workspace.arrange)
  @max_metadata_bytes 8_388_608
  # Bump when rendering/search contracts change incompatibly with issued cursors.
  @presentation_version 4
  @metadata_keys [:id, :summary, :aliases, :tags, :version]
  @callbacks [name: 0, description: 0, parameters_schema: 0, replay: 0, mutating?: 0, execute: 2]

  @type t :: %__MODULE__{records: [map()], revision: String.t(), by_id: map()}
  @enforce_keys [:records, :revision, :by_id]
  defstruct [:records, :revision, :by_id]

  def build(%__MODULE__{} = snapshot), do: {:ok, snapshot}

  def build(scope) do
    with {:ok, entries} <- entries(scope),
         :ok <- unique_ids(entries),
         {:ok, records} <- definitions(entries) do
      records = Enum.sort_by(records, & &1.definition["id"])

      {:ok,
       %__MODULE__{
         records: records,
         revision: digest([@presentation_version, Enum.map(records, & &1.definition)]),
         by_id: Map.new(records, &{&1.definition["id"], &1})
       }}
    end
  end

  # Hashing is only a deterministic public-data fingerprint, not an authority token.
  def digest(data) do
    data
    |> canonical()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def plain?(data), do: walk(data, 0, 20_000) != :invalid

  defp entries(names) when is_list(names) do
    if valid_names?(names),
      do: {:ok, Enum.filter(Builtins.entries(), &(&1.name in names))},
      else: {:ok, []}
  end

  defp entries(%{capabilities: names, tools: tools}) when is_map(tools) do
    if valid_names?(names) and map_size(tools) <= 10_000 do
      names = MapSet.new(names)

      tools
      |> Enum.filter(fn {name, _} -> MapSet.member?(names, name) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce_while({:ok, []}, fn {name, module}, {:ok, acc} ->
        case entry(name, module) do
          {:ok, nil} -> {:cont, {:ok, acc}}
          {:ok, entries} when is_list(entries) -> {:cont, {:ok, entries ++ acc}}
          {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
          error -> {:halt, error}
        end
      end)
    else
      {:ok, []}
    end
  end

  defp entries(_), do: {:ok, []}

  defp entry(name, module) when is_binary(name) and is_atom(module) do
    builtins = Enum.filter(Builtins.entries(), &(&1.name == name and &1.module == module))

    cond do
      builtins != [] -> {:ok, builtins}
      name in @reserved_names or module in [H.Tools.Code, H.Tools.Discover] -> {:ok, nil}
      not Code.ensure_loaded?(module) -> {:ok, nil}
      not function_exported?(module, :code_mode, 0) -> {:ok, nil}
      not tool?(module) -> {:ok, nil}
      true -> extension(name, module)
    end
  end

  defp entry(_, _), do: {:ok, nil}

  # Trusted host extensions are executable code, not a sandbox. Only metadata
  # callbacks run here; callback failures never become public diagnostics.
  defp extension(name, module) do
    metadata = normalize_metadata(module.code_mode())

    if module.name() == name and valid_metadata?(metadata) do
      if metadata.id in @reserved_ids or
           hd(String.split(metadata.id, ".")) in ["code", "discover", "workspace"] do
        {:error, "catalogue metadata invalid"}
      else
        {:ok,
         Map.merge(metadata, %{
           name: name,
           module: module,
           base: %{},
           effect: "extension_tool",
           signature: metadata.id <> "(arguments: object)"
         })}
      end
    else
      {:error, "catalogue metadata invalid"}
    end
  rescue
    _ -> {:error, "catalogue metadata invalid"}
  catch
    _, _ -> {:error, "catalogue metadata invalid"}
  end

  defp tool?(module) do
    H.Tool in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour)) and
      Enum.all?(@callbacks, fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  defp normalize_metadata(metadata) when is_map(metadata) and not is_struct(metadata) do
    metadata |> Map.put_new(:aliases, []) |> Map.put_new(:tags, [])
  end

  defp normalize_metadata(metadata), do: metadata

  defp valid_metadata?(metadata) when is_map(metadata) do
    Enum.sort(Map.keys(metadata)) == Enum.sort(@metadata_keys) and
      text?(metadata.id, 128) and
      Regex.match?(~r/^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$/, metadata.id) and
      byte_size(hd(String.split(metadata.id, "."))) <= 64 and
      text?(metadata.summary, 1024) and texts?(metadata.aliases, 32, 128) and
      texts?(metadata.tags, 32, 64) and is_integer(metadata.version) and
      metadata.version in 1..1_000_000
  end

  defp valid_metadata?(_), do: false

  defp unique_ids(entries) do
    ids = Enum.map(entries, & &1.id)

    if length(ids) == MapSet.size(MapSet.new(ids)),
      do: :ok,
      else: {:error, "duplicate catalogue IDs"}
  end

  defp definitions(entries) do
    entries
    |> Enum.reduce_while({:ok, [], 0}, fn entry, {:ok, acc, bytes} ->
      case definition(entry) do
        {:ok, definition} ->
          used = bytes + byte_size(JSON.encode!(definition))

          if used <= @max_metadata_bytes do
            record = %{entry: entry, definition: definition, index: Ranker.index(definition)}
            {:cont, {:ok, [record | acc], used}}
          else
            {:halt, {:error, "catalogue metadata budget exceeded"}}
          end

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, records, _bytes} -> {:ok, records}
      error -> error
    end
  end

  defp definition(entry) do
    definition = Builtins.definition(entry)

    if valid_definition?(definition),
      do: {:ok, definition},
      else: {:error, "catalogue metadata invalid"}
  rescue
    _ -> {:error, "catalogue metadata invalid"}
  catch
    _, _ -> {:error, "catalogue metadata invalid"}
  end

  defp valid_definition?(definition) do
    schema = definition["input_schema"]

    plain?(definition) and byte_size(JSON.encode!(definition)) <= 49_152 and
      text?(definition["description"], 16_384) and is_boolean(definition["mutating"]) and
      definition["replay_policy"] in ["safe", "unsafe"] and is_map(schema) and
      schema["type"] == "object" and is_map(Map.get(schema, "properties", %{})) and
      local_schema?(schema) and valid_schema?(schema)
  end

  # No external references or module-backed JSV schemas: discovery is local and
  # must not resolve URLs or invoke unrelated modules while inspecting metadata.
  defp local_schema?(map) when is_map(map) do
    Enum.all?(map, fn
      {key, value} when key in ["$ref", "$dynamicRef", "$recursiveRef"] ->
        is_binary(value) and String.starts_with?(value, "#")

      {"$schema", value} ->
        value in [
          "https://json-schema.org/draft/2020-12/schema",
          "http://json-schema.org/draft-07/schema#"
        ]

      {"x-jsv-" <> _, _} ->
        false

      {_, value} ->
        local_schema?(value)
    end)
  end

  defp local_schema?(list) when is_list(list), do: Enum.all?(list, &local_schema?/1)
  defp local_schema?(_), do: true

  defp valid_schema?(schema) do
    # JSV is already the tool contract validator; building does not execute tools.
    JSV.build!(schema)
    true
  end

  defp valid_names?(names), do: texts?(names, 10_000, 128)

  defp texts?(list, count, bytes) when is_list(list) and length(list) <= count do
    Enum.all?(list, &text?(&1, bytes))
  end

  defp texts?(_, _, _), do: false

  defp text?(text, bytes) when is_binary(text),
    do: byte_size(text) in 1..bytes and String.valid?(text)

  defp text?(_, _), do: false

  defp walk(_, depth, budget) when depth > 24 or budget <= 0, do: :invalid

  defp walk(value, _, budget) when is_nil(value) or is_boolean(value) or is_number(value),
    do: budget - 1

  defp walk(value, _, budget) when is_binary(value) do
    if byte_size(value) <= 49_152 and String.valid?(value), do: budget - 1, else: :invalid
  end

  defp walk(value, depth, budget) when is_list(value) do
    walk_list(value, depth + 1, budget - 1)
  end

  defp walk(value, depth, budget) when is_map(value) and not is_struct(value) do
    if map_size(value) <= 1024 and Enum.all?(Map.keys(value), &is_binary/1),
      do: walk_list(Enum.flat_map(value, fn {k, v} -> [k, v] end), depth + 1, budget - 1),
      else: :invalid
  end

  defp walk(_, _, _), do: :invalid
  defp walk_list([], _, budget), do: budget

  defp walk_list([item | rest], depth, budget) do
    case walk(item, depth, budget) do
      :invalid -> :invalid
      remaining -> walk_list(rest, depth, remaining)
    end
  end

  defp walk_list(_, _, _), do: :invalid

  defp canonical(map) when is_map(map),
    do: map |> Enum.sort() |> Enum.map(fn {k, v} -> {k, canonical(v)} end)

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value
end
