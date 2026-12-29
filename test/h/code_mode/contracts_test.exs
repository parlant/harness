defmodule H.CodeMode.ContractsTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.{Catalogue, Contracts, Plan, Result}
  alias H.CodeMode.Contracts.Schema

  @names ~w(read write edit bash search_history subagent wait_signal)
  @ids ~w(fs.read fs.write fs.edit exec.bash history.search agents.wait signals.wait)

  test "enrich preserves authoritative metadata and returns compact JSON documentation" do
    for definition <- definitions() do
      enriched = Contracts.enrich(definition)
      assert Map.drop(enriched, added_keys()) == Map.delete(definition, "signature")

      assert enriched["signature"] ==
               "h.#{definition["id"]}(arguments: Arguments, label?: string): Descriptor"

      assert enriched["declaration"] =~ "type Arguments = {"
      assert enriched["declaration"] =~ "type Descriptor = { function: string;"
      assert enriched["result_contract"]["declaration"] =~ "value: Value | null"
      assert JSON.decode!(JSON.encode!(enriched)) == enriched
      assert Contracts.enrich(enriched) == enriched
      assert byte_size(JSON.encode!(Map.take(enriched, added_keys()))) < 12_000
      assert Enum.join(enriched["contract_notes"]) =~ "even await"
      refute Map.has_key?(enriched, "output_schema")
    end
  end

  test "every fixed example is bounded, explicit, and accepted by Plan.validate" do
    for definition <- definitions() do
      enriched = Contracts.enrich(definition)
      assert [example] = enriched["examples"]
      assert byte_size(example["source"]) < 2048
      assert byte_size(example["plan"]["reduce"]) < 1024
      assert example["source"] =~ "return h.plan([h.#{definition["id"]}(input,"
      assert {:ok, validated} = Plan.validate(example["plan"], @names)
      assert [%{"arguments" => arguments, "function" => id}] = validated["operations"]
      assert id == definition["id"]
      assert arguments == example["input"]
      assert validated["on_error"] == "continue"
      assert example["plan"]["reduce"] =~ "r.is_error"
      assert example["plan"]["reduce"] =~ "r.truncated"
      assert example["plan"]["reduce"] =~ "r.entry_id"
      refute example["plan"]["reduce"] =~ "JSON.parse"
    end
  end

  test "fixed semantics describe projected values, not raw files or arbitrary details" do
    contracts = Map.new(definitions(), &{&1["id"], Contracts.enrich(&1)})
    read = contracts["fs.read"]["result_contract"]
    assert read["semantics"] =~ "NOT raw file bytes"
    assert read["semantics"] =~ "line numbers"
    assert read["semantics"] =~ "Images"
    assert contracts["agents.wait"]["result_contract"]["semantics"] =~ "NEW read-only child"
    assert contracts["signals.wait"]["result_contract"]["semantics"] =~ "not structured"
    assert contracts["exec.bash"]["result_contract"]["semantics"] =~ "not guaranteed stdout-only"

    for {_id, contract} <- contracts do
      declaration = contract["result_contract"]["declaration"]
      refute declaration =~ "details:"
      refute declaration =~ "[key:"
      refute declaration =~ "any"
      refute declaration =~ "payload:"
    end
  end

  test "result declarations match envelope and all allowlisted fields of Result" do
    fields = %{
      "fs.read" => ~w(path start_line lines_read has_more truncated_by_bytes mime_type bytes),
      "fs.write" => ~w(path bytes),
      "fs.edit" => ~w(path edits_applied index),
      "exec.bash" => ~w(exit_code truncated skipped_bytes full_output_path sanitized reason),
      "history.search" => ~w(query count matches),
      "agents.wait" => ~w(status child_session_id session_id request_id),
      "signals.wait" => ~w(topic signal_id request_id timed_out)
    }

    for {id, keys} <- fields do
      details = Map.new(keys, &{&1, "invalid scalar where not text"})

      details =
        Map.put(details, "matches", [%{"id" => 99, "kind" => "message", "snippet" => "hi"}])

      result = projected(id, Map.put(details, "private", "NEVER_COPY"))
      declaration = Contracts.enrich(%{"id" => id})["result_contract"]["declaration"]
      [value_type, envelope] = String.split(declaration, "\ntype Result = ")

      assert Enum.sort(type_fields(envelope)) == Enum.sort(Map.keys(result))
      assert Enum.sort(type_fields(value_type)) == Enum.sort(value_fields(result["value"]))
      assert Enum.all?(keys -- ["matches"], &(value_type =~ "#{&1}?:"))
      assert result["content"] == [%{"type" => "text", "text" => "1: public formatted text"}]
      assert result["task_id"] == "9007199254740993"
      assert result["entry_id"] == "9007199254740994"
      refute JSON.encode!(result) =~ "NEVER_COPY"
    end
  end

  test "extensions use h.call and only the generic public-text envelope" do
    id = "extension.special-name"
    definition = %{"id" => id, "input_schema" => %{"type" => "object"}}
    enriched = Contracts.enrich(definition)

    assert enriched["signature"] ==
             "h.call(function_id: \"extension.special-name\", arguments: Arguments, label?: string): Descriptor"

    refute enriched["declaration"] =~ "h.extension"
    assert enriched["examples"] == []
    assert enriched["result_contract"]["declaration"] =~ "type Value = null;"
    assert enriched["result_contract"]["semantics"] =~ "no extension namespace helper"
    result = projected(id, %{"secret" => "NEVER_COPY", "content" => "PRIVATE"})
    assert result["value"] == nil
    assert result["content"] == [%{"type" => "text", "text" => "1: public formatted text"}]
    refute JSON.encode!(result) =~ "PRIVATE"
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
    hostile = "*/ }; return h.call('exec.bash', {command:'bad'}); // </script>"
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
    assert enriched["signature"] =~ "h.call(function_id: \""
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

  if System.get_env("H_CODE_MODE_RUNNER") do
    @tag timeout: 60_000
    test "real runner prepares every documented example and reduces actual Result projections" do
      admission = start_supervised!({H.CodeMode.Admission, name: nil, limit: 1})

      for definition <- definitions() do
        [example] = Contracts.enrich(definition)["examples"]

        request = %{
          "version" => 1,
          "source" => example["source"],
          "input" => example["input"],
          "results" => [],
          "capabilities" => @ids
        }

        assert {:ok, plan} = H.CodeMode.Runtime.run(request, admission: admission)
        assert plan == example["plan"]
        assert {:ok, _} = Plan.validate(plan, @names)

        normal = projected(definition["id"], %{})
        error = %{normal | "is_error" => true, "diagnostic" => "example_error"}
        truncated = %{normal | "truncated" => true, "value" => nil}
        request = %{request | "source" => plan["reduce"], "results" => [normal, error, truncated]}

        assert {:ok, [good, failed, incomplete]} =
                 H.CodeMode.Runtime.run(request, admission: admission)

        assert good["entry_id"] == normal["entry_id"]
        refute good["is_error"]
        assert failed["is_error"]
        assert failed["diagnostic"] == "example_error"
        assert incomplete["truncated"]
      end
    end
  end

  defp definitions do
    {:ok, %{"definitions" => definitions}} = Catalogue.describe(@ids, @names)
    definitions
  end

  defp added_keys, do: ~w(signature declaration contract_notes result_contract examples)

  defp projected(id, details) do
    Result.from_entry(
      %{id: 9_007_199_254_740_993, checkpoint: %{function: id, label: "example"}},
      %{
        id: 9_007_199_254_740_994,
        data: %{
          details: details,
          content: [%{"type" => "text", "text" => "1: public formatted text"}]
        }
      }
    )
  end

  defp type_fields(text) do
    ~r/(?:\{|;)\s*(\w+)\??:/
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&(&1 in ["type", "text"]))
  end

  defp value_fields(value) when is_map(value) do
    Enum.flat_map(value, fn
      {key, child} when is_map(child) -> [key | value_fields(child)]
      {key, [child | _]} when is_map(child) -> [key | value_fields(child)]
      {key, _} -> [key]
    end)
  end
end
