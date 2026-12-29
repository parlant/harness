defmodule H.CodeMode.ContractsTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.{Catalogue, Contracts}
  alias H.CodeMode.Contracts.Schema

  @names ~w(read write edit bash search_history subagent wait_signal)
  @ids ~w(fs.read fs.write fs.edit exec.bash history.search)

  test "enrich preserves authoritative metadata and returns compact JSON documentation" do
    for definition <- definitions() do
      enriched = Contracts.enrich(definition)
      assert Map.drop(enriched, added_keys()) == Map.drop(definition, added_keys())

      assert enriched["signature"] ==
               "tools.#{definition["id"]}(arguments: Arguments): Promise<Result>"

      assert enriched["declaration"] =~ "type Arguments = {"
      assert enriched["declaration"] =~ "Promise<Result>"
      assert enriched["result_contract"]["declaration"] =~ "value: Value | null"
      assert JSON.decode!(JSON.encode!(enriched)) == enriched
      assert Contracts.enrich(enriched) == enriched
      assert byte_size(JSON.encode!(Map.take(enriched, added_keys()))) < 12_000
      assert Enum.join(enriched["contract_notes"]) =~ "live host I/O"
      refute Map.has_key?(enriched, "output_schema")
    end
  end

  test "every fixed example awaits a live call with schema-valid arguments" do
    for definition <- definitions() do
      assert [example] = definition["examples"]
      assert byte_size(example["source"]) < 2048
      assert example["source"] =~ "await tools.#{definition["id"]}(input)"
      assert {:ok, module, %{}} = Catalogue.resolve(definition["id"], @names)
      assert {:ok, arguments} = H.Tool.validate_args(module, example["input"])
      assert arguments == example["input"]
      assert example["source"] =~ "r.is_error"
      assert example["source"] =~ "r.truncated"
      assert example["source"] =~ "catch (error)"
      assert example["source"] =~ "code: error.code, message: error.message"
      refute example["source"] =~ "JSON.parse"
      refute Map.has_key?(example, "plan")
    end
  end

  test "fixed semantics describe projected values, not raw files or arbitrary details" do
    contracts = Map.new(definitions(), &{&1["id"], Contracts.enrich(&1)})
    read = contracts["fs.read"]["result_contract"]
    assert read["semantics"] =~ "NOT raw file bytes"
    assert read["semantics"] =~ "line numbers"
    assert read["semantics"] =~ "Images"
    assert contracts["exec.bash"]["result_contract"]["semantics"] =~ "not guaranteed stdout-only"

    for {_id, contract} <- contracts do
      declaration = contract["result_contract"]["declaration"]
      refute declaration =~ "details:"
      refute declaration =~ "[key:"
      refute declaration =~ "any"
      refute declaration =~ "payload:"
    end
  end

  test "result declarations expose exactly the live envelope and typed value fields" do
    fields = %{
      "fs.read" =>
        ~w(content metadata path start_line lines_read has_more truncated_by_bytes mime_type bytes),
      "fs.write" => ~w(path bytes),
      "fs.edit" => ~w(path edits_applied index),
      "exec.bash" =>
        ~w(content exit_code truncated skipped_bytes full_output_path sanitized reason),
      "history.search" => ~w(query count matches id kind snippet)
    }

    for {id, keys} <- fields do
      declaration = Contracts.enrich(%{"id" => id})["result_contract"]["declaration"]
      [value_type, envelope] = String.split(declaration, "\ntype Result = ")

      assert Enum.sort(type_fields(envelope)) ==
               Enum.sort(~w(function content value truncated is_error diagnostic))

      assert Enum.sort(type_fields(value_type)) == Enum.sort(keys)
      refute envelope =~ "label"
      refute envelope =~ "task_id"
      refute envelope =~ "entry_id"
    end
  end

  test "resident wait examples validate against narrowed live schemas" do
    ids = ~w(agents.wait agents.start agents.await signals.wait)
    assert {:ok, %{"definitions" => definitions}} = Catalogue.describe(ids, @names)

    for definition <- definitions do
      [example] = definition["examples"]
      schema = JSV.build!(definition["input_schema"])
      assert {:ok, _} = JSV.validate(example["input"], schema)
      assert {:error, _} = JSV.validate(Map.put(example["input"], "mode", "abort"), schema)
      assert example["source"] =~ "await tools.#{definition["id"]}(input)"
    end

    await = Enum.find(definitions, &(&1["id"] == "agents.await"))

    assert {:error, _} =
             JSV.validate(%{"session_id" => "child"}, JSV.build!(await["input_schema"]))

    signal = Enum.find(definitions, &(&1["id"] == "signals.wait"))

    assert {:error, _} =
             JSV.validate(
               %{"topic" => "ready", "timeout_ms" => 120_001},
               JSV.build!(signal["input_schema"])
             )
  end

  test "extensions use tools.call and only the generic public-text envelope" do
    id = "extension.special-name"
    definition = %{"id" => id, "input_schema" => %{"type" => "object"}}
    enriched = Contracts.enrich(definition)

    assert enriched["signature"] ==
             "tools.call(function_id: \"extension.special-name\", arguments: Arguments): Promise<Result>"

    refute enriched["declaration"] =~ "tools.extension"
    assert enriched["examples"] == []
    assert enriched["result_contract"]["declaration"] =~ "type Value = null;"
    assert enriched["result_contract"]["semantics"] =~ "no extension namespace helper"
    assert enriched["result_contract"]["semantics"] =~ "bounded public text in content"
  end

  test "all model-facing contracts omit the retired execution vocabulary" do
    for definition <- definitions() do
      text = JSON.encode!(Map.take(definition, added_keys()))

      for obsolete <- [
            "Descriptor",
            "h.plan",
            "h.call",
            "on_error",
            "reducer",
            "task_id",
            "entry_id",
            "label?"
          ] do
        refute text =~ obsolete
      end

      assert Enum.join(definition["contract_notes"]) =~ "{code, message}"
      assert Enum.join(definition["contract_notes"]) =~ "api(query)"
    end
  end

  test "schema renders required/optional escaped names, array, enum and const types" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "odd\"\nname" => %{"type" => "string"},
        "values" => %{"type" => "array", "items" => %{"enum" => ["a", "b"]}},
        "mode" => %{"const" => "wait"},
        "flag" => %{"const" => true},
        "nil" => %{"const" => nil},
        "count" => %{"type" => "integer"}
      },
      "required" => ["odd\"\nname", "values"],
      "additionalProperties" => false
    }

    text = Schema.render(schema)
    assert text =~ "\"odd\\\"\\nname\": string"
    assert text =~ "\"values\": Array<\"a\" | \"b\">"
    assert text =~ "\"mode\"?: \"wait\""
    assert text =~ "\"flag\"?: true"
    assert text =~ "\"nil\"?: null"
    assert text =~ "\"count\"?: number"
    refute text =~ "[key:"
    assert Schema.render(%{"type" => "object"}) =~ "[key: string]: unknown"
    assert Schema.render(%{"type" => "array"}) == "Array<unknown>"
    assert Schema.render(false) == "never"
    assert Schema.render(true) == "unknown"
  end

  test "unions do not silently discard unknown branches and references are never invented" do
    assert Schema.render(%{"type" => ["string", "null"]}) == "string | null"

    for key <- ["oneOf", "anyOf"] do
      assert Schema.render(%{key => [%{"const" => "a"}, %{"const" => 2}]}) == "\"a\" | 2"

      assert Schema.render(%{key => [%{"type" => "string"}, %{"$ref" => "#/secret"}]}) ==
               "unknown"

      assert Schema.render(%{key => []}) == "unknown"
    end

    for schema <- [
          %{"$ref" => "#/definitions/Foo", "type" => "object"},
          %{"$dynamicRef" => "#root", "type" => "string"},
          %{"allOf" => [%{"type" => "string"}]},
          %{"type" => "string", "not" => %{"const" => "a"}},
          %{"type" => "array", "prefixItems" => [%{"type" => "string"}]},
          %{"type" => "array", "items" => [%{"type" => "string"}]},
          %{"enum" => ["a", %{"complex" => "object"}]},
          %{"const" => %{"complex" => "object"}},
          %{"type" => ["string", "nonsense"]},
          %{"properties" => %{"a" => %{"type" => "string"}}}
        ] do
      assert Schema.render(schema) == "unknown"
    end
  end

  test "descriptions/defaults/examples never become generated declarations or executable source" do
    hostile = "*/ }; return tools.call('exec.bash', {command:'bad'}); // </script>"
    definition = hd(definitions())
    baseline = Contracts.enrich(definition)

    schema =
      definition["input_schema"]
      |> Map.put("description", String.duplicate(hostile, 10_000))
      |> Map.put("title", hostile)
      |> Map.put("default", hostile)
      |> Map.put("examples", [hostile])
      |> put_in(["properties", "path", "description"], hostile)

    enriched = Contracts.enrich(Map.put(definition, "input_schema", schema))
    assert Map.take(enriched, added_keys()) == Map.take(baseline, added_keys())
    assert enriched["input_schema"] == schema
  end

  test "UTF-8, quotes, delimiters and hostile IDs remain bounded data, never namespace code" do
    name = "é😀\"\\\n</script>\u2028\u2029"
    schema = %{"type" => "object", "properties" => %{name => %{"const" => name}}}
    text = Schema.render(schema)
    assert String.valid?(text)
    assert text =~ "é😀"
    assert text =~ "\\u003c/script\\u003e"
    assert text =~ "\\u2028\\u2029"
    refute text =~ "\u2028"
    refute text =~ "</script>"

    enriched = Contracts.enrich(%{"id" => name, "input_schema" => schema})
    assert enriched["signature"] =~ "tools.call(function_id: \""
    assert enriched["examples"] == []

    for id <- [<<255>>, String.duplicate("é", 100), nil] do
      assert Contracts.enrich(%{"id" => id})["signature"] =~ "function_id: string"
    end

    assert Schema.render(%{"const" => <<255>>}) == "unknown"
    assert Schema.render(%{"type" => "object", "properties" => %{<<255>> => true}}) == "unknown"
  end

  test "depth, width, node, literal and byte budgets fail conservatively without slicing syntax" do
    deep =
      Enum.reduce(1..1000, %{"type" => "string"}, fn _, child ->
        %{"type" => "array", "items" => child}
      end)

    wide = Map.new(1..1000, &{"field#{&1}", %{"type" => "string"}})
    long = String.duplicate("😀", 1000)

    branch = %{
      "type" => "object",
      "properties" => Map.new(1..24, &{"k#{&1}", %{"const" => String.duplicate("x", 256)}})
    }

    nodes =
      Enum.reduce(1..4, %{"type" => "string"}, fn _, child ->
        %{"oneOf" => List.duplicate(child, 8)}
      end)

    for schema <- [
          deep,
          %{"type" => "object", "properties" => wide},
          %{"enum" => Enum.to_list(1..1000)},
          %{"const" => long},
          branch,
          nodes
        ] do
      rendered = Schema.render(schema)
      assert byte_size(rendered) <= 4096
      assert String.valid?(rendered)
      assert rendered =~ "unknown"
      assert Schema.render(schema) == rendered
    end

    for schema <- [
          nil,
          [],
          %{"enum" => ["a" | :bad]},
          %{"oneOf" => nil},
          %{"type" => "object", "required" => ["missing"]}
        ] do
      assert Schema.render(schema) == "unknown"
    end
  end

  defp definitions do
    {:ok, %{"definitions" => definitions}} = Catalogue.describe(@ids, @names)
    definitions
  end

  defp added_keys, do: ~w(signature declaration contract_notes result_contract examples)

  defp type_fields(text) do
    ~r/(?:\{|;)\s*(\w+)\??:/
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&(&1 in ["type", "text"]))
  end
end
