defmodule H.CodeMode.CatalogueTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue

  @names ~w(read write edit bash search_history subagent wait_signal)
  @bindings [
    {"fs.read", H.Tools.Read, %{}},
    {"fs.write", H.Tools.Write, %{}},
    {"fs.edit", H.Tools.Edit, %{}},
    {"exec.bash", H.Tools.Bash, %{}},
    {"history.search", H.Tools.SearchHistory, %{}},
    {"agents.wait", H.Tools.Subagent, %{"mode" => "wait", "read_only" => true}},
    {"signals.wait", H.Tools.WaitSignal, %{}}
  ]

  test "only fixed IDs resolve, with explicit underlying tool grants" do
    for {id, module, base} <- @bindings do
      assert {:ok, ^module, ^base} = Catalogue.resolve(id, [module.name()])
      assert {:error, "function unavailable"} = Catalogue.resolve(id, [id])
      assert {:error, "function unavailable"} = Catalogue.resolve(id, [])
    end

    for id <- [
          "read",
          "h.fs.read",
          "fs.read@1",
          "agents.start",
          "Elixir.H.Tools.Read",
          :read,
          nil
        ] do
      assert {:error, "function unavailable"} = Catalogue.resolve(id, @names)
    end
  end

  test "nil, malformed and unrelated capabilities deny, including mixed lists" do
    for names <- [
          nil,
          %{},
          "read",
          [:read],
          ["read", :write],
          ["read" | :tail],
          ["code", "discover"]
        ] do
      assert {:error, "function unavailable"} = Catalogue.resolve("fs.read", names)
      assert {:ok, %{"results" => [], "truncated" => false}} = Catalogue.search("read", names)
      assert {:error, "function unavailable"} = Catalogue.describe(["fs.read"], names)
    end
  end

  test "exact IDs and aliases outrank lexical matches and normalize Unicode" do
    for query <- ["history.search", "SEARCH_HISTORY", "searchHistory", "ｈｉｓｔｏｒｙ．ｓｅａｒｃｈ"] do
      assert first_id(query) == "history.search"
    end

    assert first_id("OPEN FILE") == "fs.read"
    assert first_id("wait_signal") == "signals.wait"
    assert first_id("subagent") == "agents.wait"
    assert first_id("FS.EDIT") == "fs.edit"
    assert Catalogue.search("café", @names) == Catalogue.search("cafe\u0301", @names)
  end

  test "held-out natural-language combinations retrieve the intended capability first" do
    # Task phrases are not exact aliases; test composition of curated vocabulary.
    for {query, id} <- [
          {"inspect image contents", "fs.read"},
          {"save content overwrite", "fs.write"},
          {"modify replacement patch", "fs.edit"},
          {"terminal process command", "exec.bash"},
          {"previous transcript before reset", "history.search"},
          {"delegate child task answer", "agents.wait"},
          {"notification topic timeout", "signals.wait"}
        ] do
      assert first_id(query) == id
    end
  end

  test "authorized corpus only: no schemas, scores, modules or denied counts in cards" do
    assert {:ok, result} = Catalogue.search("file", ["read"], limit: 1)
    assert %{"results" => [%{"id" => "fs.read"} = card], "truncated" => false} = result
    refute Map.has_key?(card, "input_schema")
    refute Map.has_key?(card, "score")
    assert JSON.decode!(JSON.encode!(result)) == result
    refute JSON.encode!(result) =~ "Elixir"
    refute JSON.encode!(result) =~ "fs.write"

    assert {:error, "function unavailable"} =
             Catalogue.describe(["fs.read", "fs.write"], ["read"])

    assert Catalogue.describe(["not_real"], ["read"]) ==
             Catalogue.describe(["fs.write"], ["read"])
  end

  test "search limits, literal hostile input, no-match and deterministic pages" do
    assert {:ok, %{"results" => [_], "truncated" => true}} =
             Catalogue.search("file", @names, limit: 1)

    assert {:ok, %{"results" => [], "truncated" => false}} = Catalogue.search("zyxwvu", @names)
    assert {:ok, %{"results" => []}} = Catalogue.search(".*(credentials|secrets).*", @names)
    assert Catalogue.search("wait", @names) == Catalogue.search("wait", Enum.reverse(@names))

    for query <- [
          nil,
          [],
          %{},
          "",
          "  ",
          ".*",
          <<255>>,
          String.duplicate("x", 1025),
          String.duplicate("x", 129),
          Enum.join(1..33, " ")
        ] do
      assert {:error, message} = Catalogue.search(query, @names)
      assert is_binary(message)
    end

    for opts <- [[limit: 0], [limit: 21], [limit: 1.0], [limit: nil], [other: 1], %{}, [:bad]] do
      assert {:error, _} = Catalogue.search("read", @names, opts)
    end

    for ids <- [[], nil, "fs.read", List.duplicate("fs.read", 21), ["fs.read" | :tail]] do
      assert {:error, _} = Catalogue.describe(ids, @names)
    end
  end

  test "definitions use the actual tool schema and replay/effect facts" do
    for {id, module, _} <- @bindings do
      assert {:ok, %{"revision" => revision, "definitions" => [definition]}} =
               Catalogue.describe([id], @names)

      assert is_binary(revision) and byte_size(revision) == 64
      assert definition["id"] == id
      assert definition["mutating"] == module.mutating?()
      assert definition["replay_policy"] == Atom.to_string(module.replay())
      assert definition["capabilities"] == [module.name()]
      assert definition["execution"] == "explicit_sequential_plan"
      assert definition["effects"] != []
      assert JSON.decode!(JSON.encode!(definition)) == definition
      refute JSON.encode!(definition) =~ "Elixir."

      if id == "agents.wait" do
        schema = definition["input_schema"]
        assert schema["properties"]["mode"]["enum"] == ["wait"]
        assert schema["properties"]["prompt"]["minLength"] == 1
        assert schema["properties"]["read_only"]["const"] == true
        refute Map.has_key?(schema["properties"], "session_id")
        refute Map.has_key?(schema["properties"], "request_id")

        for field <- ~w(model thinking title cwd) do
          assert schema["properties"][field] == module.parameters_schema()["properties"][field]
        end

        assert schema["required"] == ["prompt"]
        assert definition["wait_behavior"] == "coordinator_managed"
      else
        assert definition["input_schema"] == module.parameters_schema()
      end
    end

    assert {:ok, %{"definitions" => [_]}} = Catalogue.describe(["fs.read", "fs.read"], @names)
  end

  defp first_id(query) do
    assert {:ok, %{"results" => [%{"id" => id} | _]}} = Catalogue.search(query, @names)
    id
  end
end
