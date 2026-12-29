defmodule H.CodeMode.CatalogueCompactTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue

  @names ~w(read write edit bash search_history subagent wait_signal)

  test "namespaces count only authorized functions and page in sorted order" do
    assert {:ok, page} = Catalogue.namespaces(@names, limit: 20)

    assert page["results"] == [
             %{"namespace" => "agents", "count" => 3},
             %{"namespace" => "exec", "count" => 1},
             %{"namespace" => "fs", "count" => 3},
             %{"namespace" => "history", "count" => 1},
             %{"namespace" => "signals", "count" => 1}
           ]

    assert {:ok, %{"results" => [%{"namespace" => "fs", "count" => 1}]}} =
             Catalogue.namespaces(["read"])

    assert {:ok, %{"results" => []}} = Catalogue.namespaces([])
    assert {:ok, first} = Catalogue.namespaces(@names, limit: 2)
    assert first["truncated"]
    assert {:ok, second} = Catalogue.namespaces(@names, cursor: first["next_cursor"])
    assert first["results"] ++ second["results"] == page["results"]
    assert {:error, _} = Catalogue.namespaces(["read"], cursor: first["next_cursor"])
    assert {:error, _} = Catalogue.overview(@names, cursor: first["next_cursor"])

    assert {:ok, %{"results" => [%{"result" => ^page}]}} =
             Catalogue.batch([%{"op" => "namespaces", "limit" => 20}], @names)
  end

  test "include is a top-match count, preserves ranking, and never leaks full contracts or scores" do
    snapshot = enriched_snapshot()
    assert {:ok, plain} = Catalogue.search("file", snapshot, limit: 20)
    assert {:ok, included} = Catalogue.search("file", snapshot, limit: 20, include: 2)
    assert Enum.map(plain["results"], & &1["id"]) == Enum.map(included["results"], & &1["id"])
    assert Enum.count(included["results"], &Map.has_key?(&1, "declaration")) == 2

    for card <- included["results"] do
      refute Map.has_key?(card, "score")
      refute Map.has_key?(card, "input_schema")
      refute Map.has_key?(card, "examples")
      refute Map.has_key?(card, "result_contract")
    end

    for card <- Enum.take(included["results"], 2) do
      assert {:ok, %{"definitions" => [definition]}} = Catalogue.describe([card["id"]], snapshot)

      assert {card["signature"], false} ==
               Catalogue.Page.compact_text(definition["signature"], 512, 64)

      assert {card["declaration"], false} ==
               Catalogue.Page.compact_text(definition["declaration"], 2048, 256)

      assert {card["result_semantics"], false} ==
               Catalogue.Page.compact_text(definition["result_contract"]["semantics"], 512, 64)

      refute card["compact_truncated"]
    end

    assert {:ok, first} = Catalogue.search("file", snapshot, limit: 1, include: 1)

    assert {:ok, second} =
             Catalogue.search("file", snapshot,
               limit: 1,
               include: 1,
               cursor: first["next_cursor"]
             )

    refute Map.has_key?(hd(second["results"]), "declaration")

    assert {:error, _} =
             Catalogue.search("file", snapshot, include: 2, cursor: first["next_cursor"])

    assert {:ok, %{"results" => [%{"result" => ^included}]}} =
             Catalogue.batch(
               [%{"op" => "search", "query" => "file", "include" => 2, "limit" => 20}],
               snapshot
             )

    for include <- [-1, 3, 1.0, nil, "1", true] do
      assert {:error, _} = Catalogue.search("file", snapshot, include: include)
    end

    assert {:error, _} = Catalogue.overview(snapshot, include: 1)
  end

  test "compact text caps UTF-8 bytes and words and explicitly marks shortened hints" do
    for {text, bytes, words} <- [
          {String.duplicate("λ", 1000), 512, 64},
          {String.duplicate("字", 1000), 2048, 256},
          {String.duplicate("word ", 100), 512, 64}
        ] do
      assert {bounded, true} = Catalogue.Page.compact_text(text, bytes, words)
      assert byte_size(bounded) <= bytes
      assert length(String.split(bounded)) <= words
      assert String.valid?(bounded)
    end

    assert {:ok, page} = Catalogue.search("fs.read", enriched_snapshot(), include: 1)
    card = hd(page["results"])
    assert byte_size(card["signature"]) <= 512
    assert byte_size(card["declaration"]) <= 2048
    assert byte_size(card["result_semantics"]) <= 512
  end

  test "batch reserves wrapper bytes and reduces its first page instead of discarding it" do
    requests = [%{"op" => "overview", "limit" => 20}]
    assert {:ok, full} = Catalogue.batch(requests, @names)
    assert {:ok, standalone} = Catalogue.overview(@names, limit: 20)
    budget = byte_size(JSON.encode!(standalone))
    assert byte_size(JSON.encode!(full)) > budget
    assert {:ok, fitted} = Catalogue.batch(requests, @names, max_bytes: budget)
    assert byte_size(JSON.encode!(fitted)) <= budget
    assert [%{"index" => 0, "result" => inner}] = fitted["results"]
    assert inner["results"] != []
    assert inner["truncated"]
    assert is_binary(inner["next_cursor"])
    # All operations were returned; the inner cursor continues this operation.
    refute fitted["truncated"]
    assert fitted["next_index"] == nil
    assert {:ok, remainder} = Catalogue.overview(@names, limit: 20, cursor: inner["next_cursor"])
    assert inner["results"] ++ remainder["results"] == standalone["results"]
  end

  test "invalid later requests are rejected even when earlier responses exhaust the budget" do
    for invalid <- [
          %{"op" => "search"},
          %{"op" => "search", "query" => ""},
          %{"op" => "search", "query" => "file", "include" => 3},
          %{"op" => "search", "query" => "file", "namespace" => "fs.*"},
          %{"op" => "describe"},
          %{"op" => "describe", "ids" => []},
          %{"op" => "describe", "ids" => ["unavailable"]},
          %{"op" => "namespace"},
          %{"op" => "namespace", "name" => "bad.*"},
          %{"op" => "overview", "limit" => 0},
          %{"op" => "overview", "cursor" => "bad"},
          %{"op" => "namespaces", "include" => 1}
        ] do
      assert {:error, reason} =
               Catalogue.batch([%{"op" => "describe", "ids" => ["fs.read"]}, invalid], @names,
                 max_bytes: 512
               )

      refute reason =~ "budget"
    end

    assert {:ok, first} = Catalogue.overview(["read", "write"], limit: 1)

    assert {:error, "invalid or stale catalogue cursor"} =
             Catalogue.batch(
               [
                 %{"op" => "describe", "ids" => ["fs.read"]},
                 %{"op" => "overview", "cursor" => first["next_cursor"]}
               ],
               @names,
               max_bytes: 512
             )
  end

  test "fingerprints ignore enrichment prose but fence execution field changes" do
    snapshot = enriched_snapshot()
    assert {:ok, expected} = Catalogue.fingerprint("fs.read", snapshot)

    rewritten =
      enriched_snapshot(fn definition ->
        Map.merge(definition, %{
          "summary" => "New prose",
          "description" => "New documentation",
          "signature" => "New signature display",
          "declaration" => "New display",
          "examples" => [],
          "result_contract" => %{"semantics" => "New semantics prose"},
          "contract_notes" => ["New notes"]
        })
      end)

    assert {:ok, ^expected} = Catalogue.fingerprint("fs.read", rewritten)

    for {field, value} <- [
          {"version", 2},
          {"input_schema", %{"type" => "object"}},
          {"mutating", true},
          {"replay_policy", "unsafe"}
        ] do
      changed = enriched_snapshot(&Map.put(&1, field, value))
      assert {:ok, fingerprint} = Catalogue.fingerprint("fs.read", changed)
      refute fingerprint == expected
    end
  end

  test "schema annotations do not fence but property names, defaults and validation do" do
    schema = %{
      "type" => "object",
      "description" => "Old description",
      "properties" => %{
        "description" => %{
          "type" => "string",
          "description" => "Old field docs",
          "default" => "old"
        },
        "title" => %{"type" => "string"}
      },
      "allOf" => [%{"description" => "Old branch docs", "required" => ["description"]}],
      "$defs" => %{"description" => %{"type" => "string", "title" => "Old title"}},
      "default" => %{"description" => "literal data"}
    }

    original = enriched_snapshot(&Map.put(&1, "input_schema", schema))
    assert {:ok, fingerprint} = Catalogue.fingerprint("fs.read", original)

    documented =
      schema
      |> Map.put("description", "New docs")
      |> put_in(["properties", "description", "description"], "New field docs")
      |> put_in(["$defs", "description", "title"], "New title")
      |> Map.put("allOf", [%{"description" => "New branch docs", "required" => ["description"]}])

    assert {:ok, ^fingerprint} =
             Catalogue.fingerprint(
               "fs.read",
               enriched_snapshot(&Map.put(&1, "input_schema", documented))
             )

    for changed <- [
          put_in(schema, ["properties", "description", "type"], "integer"),
          put_in(schema, ["properties", "description", "default"], "new"),
          put_in(schema, ["default", "description"], "changed literal data"),
          update_in(schema, ["properties"], &Map.delete(&1, "title"))
        ] do
      assert {:ok, other} =
               Catalogue.fingerprint(
                 "fs.read",
                 enriched_snapshot(&Map.put(&1, "input_schema", changed))
               )

      refute fingerprint == other
    end
  end

  defp enriched_snapshot(transform \\ &Function.identity/1) do
    {:ok, snapshot} = Catalogue.snapshot(@names)

    records =
      Enum.map(snapshot.records, fn record ->
        definition =
          Map.merge(record.definition, %{
            "signature" => "tools.call(arguments: Arguments): Promise<Result>",
            "declaration" => "type Arguments = { path: string };",
            "result_contract" => %{
              "semantics" => "Public content only; inspect errors and truncation.",
              "notes" => ["Not compact"]
            },
            "examples" => [%{"source" => "not compact"}]
          })

        %{record | definition: transform.(definition)}
      end)

    %{snapshot | records: records, by_id: Map.new(records, &{&1.definition["id"], &1})}
  end
end
