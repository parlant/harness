defmodule H.Tools.DiscoverTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue
  alias H.Tools.Discover

  test "tool contract and schema describe search/describe only" do
    assert Discover.name() == "discover"
    assert Discover.replay() == :safe
    refute Discover.mutating?()

    for args <- [
          %{"op" => "search", "query" => "read"},
          %{"op" => "search", "query" => "read", "limit" => 20},
          %{"op" => "describe", "ids" => ["fs.read"]}
        ] do
      assert {:ok, ^args} = H.Tool.validate_args(Discover, args)
    end

    for args <- [
          %{},
          %{"op" => "search"},
          %{"op" => "describe"},
          %{"op" => "exec", "query" => "read"},
          %{"op" => "search", "query" => "read", "ids" => ["fs.read"]},
          %{"op" => "describe", "ids" => []},
          %{"op" => "describe", "ids" => ["fs.read"], "limit" => 1},
          %{"op" => "search", "query" => "read", "limit" => 21}
        ] do
      assert {:error, _} = H.Tool.validate_args(Discover, args)
    end
  end

  test "only explicit atom-keyed context capabilities authorize discovery" do
    args = %{"op" => "search", "query" => "read"}

    for context <- [
          %{},
          nil,
          %{tools: ["read"]},
          %{"code_mode_capabilities" => ["read"]},
          %{code_mode_capabilities: nil},
          %{code_mode_capabilities: [:read]},
          %{code_mode_capabilities: ["read", :write]},
          %{code_mode_capabilities: ["read" | :tail]}
        ] do
      assert {:error, %{diagnostic: "unavailable", is_error: true, details: %{}}} =
               Discover.execute(args, context)
    end

    assert {:ok, %{details: %{"results" => []}}} =
             Discover.execute(args, %{code_mode_capabilities: []})

    assert {:ok, %{details: %{"results" => []}}} =
             Discover.execute(args, %{code_mode_capabilities: ["code", "discover"]})
  end

  test "search and describe share catalogue output without touching runtime callbacks" do
    context = %{
      code_mode_capabilities: ["read", "search_history"],
      scan_entries: fn _ -> flunk("must not scan history") end
    }

    assert {:ok, search} = Catalogue.search("history", context.code_mode_capabilities, limit: 1)

    assert {:ok, output} =
             Discover.execute(%{"op" => "search", "query" => "history", "limit" => 1}, context)

    assert output.details == search
    refute output.is_error
    assert output.diagnostic == nil
    assert [%{"type" => "text", "text" => text}] = output.content
    assert JSON.decode!(text) == search

    assert {:ok, described} = Catalogue.describe(["fs.read"], context.code_mode_capabilities)

    assert {:ok, %{details: ^described}} =
             Discover.execute(%{"op" => "describe", "ids" => ["fs.read"]}, context)

    assert {:error, %{diagnostic: "invalid_request"} = denied} =
             Discover.execute(%{"op" => "describe", "ids" => ["fs.write"]}, context)

    assert {:error, ^denied} =
             Discover.execute(%{"op" => "describe", "ids" => ["not-real"]}, context)

    assert denied.details == %{}
  end

  test "execute independently rejects invalid shapes and authority injection without echoing values" do
    for args <- [
          nil,
          [],
          %{},
          %{op: "search", query: "read"},
          %{"op" => "search", "query" => <<255>>},
          %{"op" => "search", "query" => "read", "limit" => 0},
          %{"op" => "describe", "ids" => ["fs.read"], "query" => "secret-do-not-echo"},
          %{"op" => "search", "query" => "read", "code_mode_capabilities" => ["read", "write"]},
          %{"op" => "search", "query" => self()},
          %{"op" => "describe", "ids" => [self()]}
        ] do
      assert {:error, output} = Discover.execute(args, %{code_mode_capabilities: ["read"]})
      assert output.is_error
      assert output.diagnostic == "invalid_request"
      refute JSON.encode!(output) =~ "secret-do-not-echo"
    end
  end
end
