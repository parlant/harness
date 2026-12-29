defmodule H.Tools.DiscoverTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue
  alias H.Tools.Discover

  test "tool contract and schema describe the five bounded operations" do
    assert Discover.name() == "discover"
    assert Discover.replay() == :safe
    refute Discover.mutating?()

    for args <- [
          %{"op" => "search", "query" => "read"},
          %{"op" => "search", "query" => "read", "limit" => 20},
          %{"op" => "describe", "ids" => ["fs.read"]},
          %{"op" => "describe", "ids" => ["fs.read"], "limit" => 1},
          %{"op" => "overview", "limit" => 2},
          %{"op" => "namespace", "namespace" => "fs"},
          %{"op" => "search", "query" => "read", "namespace" => "fs", "cursor" => "opaque"},
          %{"op" => "batch", "requests" => [%{"op" => "overview"}]}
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
          %{"op" => "describe", "ids" => ["fs.read"], "namespace" => "fs"},
          %{"op" => "namespace", "name" => "fs"},
          %{"op" => "overview", "query" => "read"},
          %{"op" => "overview", "max_bytes" => 512},
          %{"op" => "batch", "requests" => []},
          %{"op" => "batch", "requests" => List.duplicate(%{"op" => "overview"}, 9)},
          %{
            "op" => "batch",
            "requests" => [%{"op" => "batch", "requests" => [%{"op" => "overview"}]}]
          },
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

  test "runtime tool bindings are authoritative and string keys cannot override them" do
    args = %{"op" => "overview"}
    scope = %{capabilities: ["read"], tools: %{"read" => H.Tools.Read}}
    context = %{code_mode_capabilities: scope.capabilities, code_mode_tools: scope.tools}
    assert {:ok, expected} = Catalogue.overview(scope)
    assert {:ok, %{details: ^expected}} = Discover.execute(args, context)

    for tools <- [%{}, %{"read" => H.Tools.Write}, nil] do
      denied = Map.put(context, :code_mode_tools, tools)
      assert {:ok, %{details: %{"results" => []}}} = Discover.execute(args, denied)
    end

    denied = Map.merge(context, %{"code_mode_tools" => scope.tools, code_mode_tools: %{}})
    assert {:ok, %{details: %{"results" => []}}} = Discover.execute(args, denied)
  end

  test "overview namespace search describe and batch use the same catalogue scope" do
    scope = %{
      capabilities: ["read", "write"],
      tools: %{"read" => H.Tools.Read, "write" => H.Tools.Write}
    }

    context = %{code_mode_capabilities: scope.capabilities, code_mode_tools: scope.tools}

    requests = [
      %{"op" => "overview", "limit" => 1},
      %{"op" => "namespace", "namespace" => "fs", "limit" => 1},
      %{"op" => "search", "query" => "ｒｅａｄ", "namespace" => "fs"},
      %{"op" => "describe", "ids" => ["fs.read", "fs.write"], "limit" => 1}
    ]

    catalogue_requests =
      List.replace_at(requests, 1, %{"op" => "namespace", "name" => "fs", "limit" => 1})

    assert {:ok, expected} = Catalogue.batch(catalogue_requests, scope)

    assert {:ok, %{details: ^expected, content: [%{"text" => text}]}} =
             Discover.execute(%{"op" => "batch", "requests" => requests}, context)

    assert byte_size(text) <= 65_536

    for request <- requests do
      assert {:ok, %{details: result}} = Discover.execute(request, context)
      assert is_binary(result["revision"])

      if result["truncated"] do
        assert {:ok, %{details: next}} =
                 Discover.execute(Map.put(request, "cursor", result["next_cursor"]), context)

        assert next["revision"] == result["revision"]
        refute next == result
      end
    end
  end

  test "execute enforces counts, byte bounds and operation fields without schema validation" do
    invalid = [
      %{"op" => "search", "query" => String.duplicate("é", 513)},
      %{"op" => "namespace", "namespace" => <<255>>},
      %{"op" => "overview", "cursor" => String.duplicate("x", 513)},
      %{"op" => "overview", "cursor" => nil},
      %{"op" => "overview", "limit" => "1"},
      %{"op" => "namespace", "namespace" => "fs", "ids" => ["fs.read"]},
      %{"op" => "describe", "ids" => List.duplicate("fs.read", 21)},
      %{"op" => "batch", "requests" => [%{"op" => "overview", "tools" => ["read"]}]},
      %{"op" => "batch", "requests" => [%{"op" => "batch", "requests" => []}]},
      %{"op" => "batch", "requests" => List.duplicate(%{"op" => "overview"}, 9)}
    ]

    for request <- invalid do
      assert {:error, %{diagnostic: "invalid_request"}} =
               Discover.execute(request, %{code_mode_capabilities: ["read"]})
    end
  end
end
