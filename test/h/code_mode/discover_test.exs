defmodule H.Tools.DiscoverTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue
  alias H.Tools.Discover

  test "tool contract and schema describe the six bounded operations" do
    assert Discover.name() == "discover"
    assert Discover.description() =~ "await api(query) uses these same arguments, including op"
    assert Discover.replay() == :safe
    refute Discover.mutating?()

    for args <- [
          %{"op" => "search", "query" => "read"},
          %{"op" => "search", "query" => "read", "limit" => 20},
          %{"op" => "describe", "ids" => ["fs.read"]},
          %{"op" => "describe", "ids" => ["fs.read"], "limit" => 1},
          %{"op" => "overview", "limit" => 2},
          %{"op" => "namespaces", "limit" => 2},
          %{"op" => "search", "query" => "read", "include" => 2},
          %{
            "op" => "batch",
            "requests" => [%{"op" => "search", "query" => "read", "include" => 1}]
          },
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

  test "live definitions advertise resident wait adapters under current grants" do
    context = %{code_mode_capabilities: ~w(read subagent wait_signal)}

    assert {:ok, %{details: %{"results" => namespaces}}} =
             Discover.execute(%{"op" => "namespaces"}, context)

    assert %{"namespace" => "agents", "count" => 3} in namespaces
    assert %{"namespace" => "signals", "count" => 1} in namespaces

    assert {:ok, %{details: %{"definitions" => [definition]}}} =
             Discover.execute(%{"op" => "describe", "ids" => ["fs.read"]}, context)

    assert definition["execution"] == "async_host_call"
    assert definition["signature"] == "tools.fs.read(arguments: Arguments): Promise<Result>"

    for id <- ["agents.wait", "signals.wait"] do
      assert {:ok, %{details: %{"definitions" => [%{"id" => ^id}]}}} =
               Discover.execute(%{"op" => "describe", "ids" => [id]}, context)
    end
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
      %{"op" => "search", "query" => "ｒｅａｄ", "namespace" => "fs", "include" => 1},
      %{"op" => "namespaces", "limit" => 1},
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

  test "include is a strict search-only field, including inside batch" do
    context = %{code_mode_capabilities: ["read"]}

    invalid =
      for value <- [-1, 3, 1.5, "1", nil, true] do
        %{"op" => "search", "query" => "read", "include" => value}
      end

    invalid =
      invalid ++
        [
          %{"op" => "overview", "include" => 1},
          %{"op" => "namespaces", "include" => 1},
          %{"op" => "namespaces", "namespace" => "fs"},
          %{"op" => "namespace", "namespace" => "fs", "include" => 1},
          %{"op" => "describe", "ids" => ["fs.read"], "include" => 1}
        ]

    # JSON Schema treats 1.0 as an integer; direct execute still requires the
    # normalized integer that the schema validator returns.
    assert {:error, %{diagnostic: "invalid_request"}} =
             Discover.execute(%{"op" => "search", "query" => "read", "include" => 1.0}, context)

    for request <- invalid, args <- [request, %{"op" => "batch", "requests" => [request]}] do
      assert {:error, _} = H.Tool.validate_args(Discover, args)
      assert {:error, %{diagnostic: "invalid_request"}} = Discover.execute(args, context)
    end
  end

  test "namespaces and compact search include use only authorized metadata" do
    context = %{code_mode_capabilities: ["read", "write"]}

    assert {:ok, %{details: %{"results" => [%{"namespace" => "fs", "count" => 2}]}}} =
             Discover.execute(%{"op" => "namespaces"}, context)

    for include <- 0..2 do
      assert {:ok, expected} =
               Catalogue.search("file", context.code_mode_capabilities, include: include)

      args = %{"op" => "search", "query" => "file", "include" => include}

      assert {:ok, %{details: ^expected, content: [%{"text" => text}]}} =
               Discover.execute(args, context)

      assert byte_size(text) <= 65_536
      contracts = Enum.filter(expected["results"], &Map.has_key?(&1, "signature"))
      assert length(contracts) == include

      for contract <- contracts do
        assert is_binary(contract["declaration"])
        assert is_binary(contract["result_semantics"])
        refute Map.has_key?(contract, "input_schema")
      end

      refute text =~ "history.search"
      refute text =~ "exec.bash"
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
