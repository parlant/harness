defmodule H.CodeMode.CataloguePageTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue

  @names ~w(read write edit bash search_history subagent wait_signal)

  test "deterministic continuation covers exactly the authorized IDs" do
    assert {:ok, first} = Catalogue.overview(@names, limit: 2)
    assert first["truncated"]
    assert is_binary(first["next_cursor"])
    pages = collect_pages(first, @names)
    assert Enum.map(pages, & &1["id"]) == Catalogue.function_ids(@names)
    assert Catalogue.overview(@names) == Catalogue.overview(Enum.reverse(@names))
  end

  test "cursors reject malformed data, changed authority, queries and operations" do
    assert {:ok, first} = Catalogue.search("file", @names, limit: 1)
    cursor = first["next_cursor"]
    assert {:ok, second} = Catalogue.search("file", @names, limit: 1, cursor: cursor)
    refute first["results"] == second["results"]

    for bad <- [
          "oops",
          "",
          <<255>>,
          self(),
          String.duplicate("x", 513),
          Base.url_encode64("[]", padding: false)
        ] do
      assert {:error, "invalid or stale catalogue cursor"} =
               Catalogue.search("file", @names, cursor: bad)
    end

    assert {:error, _} = Catalogue.search("file", ["read"], cursor: cursor)
    assert {:error, _} = Catalogue.search("wait", @names, cursor: cursor)
    assert {:error, _} = Catalogue.search("file", @names, namespace: "fs", cursor: cursor)
    assert {:error, _} = Catalogue.overview(@names, cursor: cursor)
  end

  test "description pages contain complete schemas, never silently truncated properties" do
    ids = ["fs.read", "fs.write", "fs.edit"]
    assert {:ok, first} = Catalogue.describe(ids, @names, limit: 1)
    assert first["truncated"]
    assert [%{"id" => "fs.read", "input_schema" => schema}] = first["definitions"]
    assert schema == H.Tools.Read.parameters_schema()
    assert {:ok, second} = Catalogue.describe(ids, @names, cursor: first["next_cursor"])
    assert Enum.map(second["definitions"], & &1["id"]) == ["fs.write", "fs.edit"]
    refute second["truncated"]
    assert is_nil(second["next_cursor"])

    assert {:error, "response budget too small for a complete item"} =
             Catalogue.describe(ids, @names, max_bytes: 512)

    budget = byte_size(JSON.encode!(first)) + 16
    assert {:ok, bounded} = Catalogue.describe(ids, @names, max_bytes: budget)
    assert byte_size(JSON.encode!(bounded)) <= budget
    assert bounded["truncated"]
    assert bounded["next_cursor"] != nil
  end

  test "all successful responses enforce the encoded byte budget" do
    for budget <- [512, 800, 1500, 3000, 65_536] do
      for result <- [
            Catalogue.search("file", @names, max_bytes: budget),
            Catalogue.overview(@names, max_bytes: budget),
            Catalogue.namespace("fs", @names, max_bytes: budget),
            Catalogue.describe(["fs.read", "fs.write"], @names, max_bytes: budget)
          ] do
        case result do
          {:ok, response} -> assert byte_size(JSON.encode!(response)) <= budget
          {:error, message} -> assert message == "response budget too small for a complete item"
        end
      end
    end

    for opts <- [
          [max_bytes: 0],
          [max_bytes: 131_073],
          [cursor: 1],
          [limit: 1, limit: 2],
          [{:limit, 1} | :tail]
        ] do
      assert {:error, _} = Catalogue.overview(@names, opts)
    end
  end

  test "batch is heterogeneous, bounded, and prohibits nesting/authority injection" do
    requests = [
      %{"op" => "overview", "limit" => 1},
      %{"op" => "search", "query" => "read"},
      %{"op" => "describe", "ids" => ["fs.read"]},
      %{"op" => "namespace", "name" => "fs"}
    ]

    assert {:ok, response} = Catalogue.batch(requests, @names)
    assert Enum.map(response["results"], & &1["index"]) == [0, 1, 2, 3]
    refute response["truncated"]
    assert response["next_index"] == nil
    assert {:ok, expected} = Catalogue.describe(["fs.read"], @names)
    assert Enum.at(response["results"], 2)["result"] == expected

    assert {:ok, bounded} = Catalogue.batch(requests, @names, max_bytes: 1500)
    assert byte_size(JSON.encode!(bounded)) <= 1500
    assert bounded["truncated"]
    assert bounded["next_index"] == length(bounded["results"])

    for requests <- [
          [],
          List.duplicate(%{"op" => "overview"}, 9),
          [%{"op" => "batch", "requests" => []}],
          [%{"op" => "search", "query" => "read", "capabilities" => ["read"]}],
          [%{"op" => "describe", "ids" => ["fs.write"]}]
        ] do
      assert {:error, _} = Catalogue.batch(requests, ["read"])
    end
  end

  test "snapshots reuse validated bindings for lookup and do not imply later authority" do
    assert {:ok, snapshot} = Catalogue.snapshot(@names)
    assert Catalogue.search("file", snapshot) == Catalogue.search("file", @names)
    assert Catalogue.resolve("fs.read", snapshot) == Catalogue.resolve("fs.read", @names)
    assert Catalogue.fingerprint("fs.read", snapshot) == Catalogue.fingerprint("fs.read", @names)
    assert {:error, _} = Catalogue.resolve("fs.read", [])
  end

  defp collect_pages(page, names) do
    case page["next_cursor"] do
      nil ->
        page["results"]

      cursor ->
        assert {:ok, next} = Catalogue.overview(names, limit: 2, cursor: cursor)
        page["results"] ++ collect_pages(next, names)
    end
  end
end
