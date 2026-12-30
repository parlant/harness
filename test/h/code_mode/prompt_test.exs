defmodule H.CodeMode.PromptTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.{Catalogue, Prompt}
  alias H.Harness.CodeMode

  @scope %{capabilities: ["read"], tools: %{"read" => H.Tools.Read}}
  @denied ~w(fs.write fs.edit exec.bash history.search agents.wait signals.wait)

  describe "render/2" do
    test "defaults to authorized cards and namespaces, not inline contracts" do
      text = Prompt.render(@scope)
      assert {:ok, overview} = Catalogue.overview(@scope)
      assert text =~ overview["revision"]
      assert text =~ "fs.read"
      assert text =~ "Authorized namespace directory (all authorized functions, paginated):"
      assert text =~ ~s("namespace":"fs")
      assert text =~ ~s("count":1)
      assert text =~ "live async JavaScript tool calls"
      assert text =~ "tools.call(id, args)"
      assert text =~ "tools.fs.read({path: input.path})"
      assert text =~ "api returns the discovery response"
      assert text =~ "Await api(query)"
      assert text =~ "same arguments as discover"
      assert text =~ "{function, content, value, truncated, is_error, diagnostic}"
      assert text =~ "failures reject with {code, message}"

      for obsolete <- ["h.plan", "h.call", "Descriptor", "reducer", "task_id", "entry_id"] do
        refute text =~ obsolete
      end

      assert text =~ "regenerated for every model turn"
      assert text =~ "Discovery requires no WASM"
      refute text =~ "input_schema"
      for id <- @denied, do: refute(text =~ id)
      assert byte_size(text) <= 16_384
    end

    test "whole contracts fit both the inline estimate and global byte bound" do
      base = Prompt.render(@scope)
      assert Prompt.render(@scope, code_mode_inline_budget: 1) == base
      assert Prompt.render(@scope, code_mode_inline_budget: -1) == base

      for budget <- [100, 1_000, 4_000, 1_000_000] do
        text = Prompt.render(@scope, code_mode_inline_budget: budget)
        assert byte_size(text) - byte_size(base) <= budget
        assert byte_size(text) <= 16_384
        assert String.valid?(text)
        for id <- @denied, do: refute(text =~ id)
      end

      text = Prompt.render(@scope, code_mode_inline_budget: 12_000)
      assert text =~ "input_schema"
      assert text =~ "Selected complete contracts"
    end

    test "Unicode metadata stays intact under budgets, with no tool execution" do
      scope = %{
        capabilities: ["unicode_fixture"],
        tools: %{"unicode_fixture" => H.Test.DiscoveryUnicodeTool}
      }

      base = Prompt.render(scope)
      assert base =~ "é漢🙂"

      for budget <- [0, 100, 2_000, 1_000_000] do
        text = Prompt.render(scope, code_mode_inline_budget: budget)
        assert String.valid?(text)
        assert byte_size(text) <= 16_384
        assert byte_size(text) - byte_size(base) <= budget
        refute text =~ "Elixir.H.Test"
      end

      assert Prompt.render(scope, code_mode_inline_budget: 1_000_000) =~ "input_schema"
    end

    test "the global cap selects only complete definitions across the full built-in inventory" do
      modules = [
        H.Tools.Read,
        H.Tools.Write,
        H.Tools.Edit,
        H.Tools.Bash,
        H.Tools.SearchHistory,
        H.Tools.Subagent,
        H.Tools.WaitSignal,
        H.Test.DiscoveryUnicodeTool
      ]

      tools = Map.new(modules, &{&1.name(), &1})
      scope = %{capabilities: Map.keys(tools), tools: tools}
      text = Prompt.render(scope, code_mode_inline_budget: 1_000_000)
      assert String.valid?(text)
      assert byte_size(text) <= 16_384
      assert text =~ "Selected complete contracts"

      [_, contracts] =
        String.split(
          text,
          "Selected complete contracts (approximate budget: one UTF-8 byte per estimated token):\n"
        )

      definitions = contracts |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      assert definitions != []

      for definition <- definitions do
        assert definition["input_schema"]["type"] == "object"
        assert definition["id"] in Catalogue.function_ids(scope)
      end
    end

    test "namespace directory covers the entire authorized snapshot, not just the first card page" do
      snapshot = many_namespaces_snapshot(25)
      assert {:ok, cards} = Catalogue.overview(snapshot, limit: 20)
      refute Enum.any?(cards["results"], &String.starts_with?(&1["id"], "space_"))

      text = Prompt.render(snapshot)
      directory = directory(text)
      assert length(directory["results"]) == 20
      assert %{"namespace" => "first", "count" => 25} in directory["results"]
      assert %{"namespace" => "space_01", "count" => 1} in directory["results"]
      assert directory["truncated"]
      assert is_binary(directory["next_cursor"])
      assert text =~ "discover op namespaces"
      assert byte_size(text) <= 16_384

      assert {:ok, next} =
               Catalogue.namespaces(snapshot, cursor: directory["next_cursor"], limit: 20)

      assert %{"namespace" => "space_25", "count" => 1} in next["results"]
    end

    test "large namespace directories and inline contracts stay bounded" do
      text = Prompt.render(many_namespaces_snapshot(200), code_mode_inline_budget: 1_000_000)
      assert byte_size(text) <= 16_384
      assert String.valid?(text)
      assert directory(text)["truncated"]
    end

    test "snapshot reuse does not revisit runtime metadata bindings" do
      assert {:ok, snapshot} = Catalogue.snapshot(@scope)
      records = Enum.map(snapshot.records, &put_in(&1, [:entry, :module], MissingRuntimeModule))

      snapshot = %{
        snapshot
        | records: records,
          by_id: Map.new(records, &{&1.definition["id"], &1})
      }

      text = Prompt.render(snapshot, code_mode_inline_budget: 12_000)
      assert text =~ "fs.read"
      assert text =~ "input_schema"
      refute text =~ "MissingRuntimeModule"
    end

    test "model guidance appears only for authorized executable subagents" do
      scope = %{
        capabilities: ["subagent"],
        tools: %{"subagent" => H.Tools.Subagent}
      }

      hint =
        " Available tool-capable models with lower published input and output prices: fake:small."

      text = Prompt.render(scope, subagent_model_hint: hint)
      assert text =~ hint
      assert text =~ "agents.start"
      assert byte_size(text) <= 16_384

      refute Prompt.render(@scope, subagent_model_hint: hint) =~ hint
      refute Prompt.render(scope, purpose: :compaction, subagent_model_hint: hint) =~ hint
      refute Prompt.render(scope, execution_available: false, subagent_model_hint: hint) =~ hint
    end

    test "exposure is a trusted option, not scope metadata" do
      assert Prompt.render(@scope, code_mode_exposure: :on) =~ "Exposed mode: on"
      assert Prompt.render(@scope, code_mode_exposure: :only) =~ "Exposed mode: only"
      assert Prompt.render(@scope, code_mode_exposure: :only) =~ "partial adapters"
      assert Prompt.render(@scope, code_mode_exposure: "only") =~ "Exposed mode: only"
      assert Prompt.render(Map.put(@scope, "code_mode_exposure", "only")) =~ "Exposed mode: on"
    end
  end

  test "only exposure retains direct controls for durable parking and broader modes" do
    modules = CodeMode.tools()
    tools = Map.new(modules, &{&1.name(), &1})
    scope = %{capabilities: Map.keys(tools), tools: tools}
    specs = Enum.map(modules, &%{name: &1.name()})

    offered =
      H.Session.CodeMode.offered_specs(specs, "code_mode",
        code_mode_scope: scope,
        code_mode_exposure: :only
      )

    assert %{name: "subagent"} in offered
    assert %{name: "wait_signal"} in offered
    refute %{name: "read"} in offered
    text = Prompt.render(scope, code_mode_exposure: :only)
    assert text =~ "agents.wait"
    assert text =~ "signals.wait"
  end

  describe "prepare_context/2" do
    test "legacy callers and agent-controlled module selections cannot grant inventory" do
      projection = %{
        purpose: :generation,
        agent: %{"tools" => ["read"], "code_mode_scope" => @scope},
        request: %{tools: [H.Tools.Read]}
      }

      for opts <- [
            [],
            [tools: [H.Tools.Read]],
            [code_mode_scope: %{"capabilities" => ["read"], "tools" => @scope.tools}]
          ] do
        assert {:ok, %{append_system: text}} = CodeMode.prepare_context(projection, opts)
        refute text =~ "fs.read"
        for id <- @denied, do: refute(text =~ id)
      end
    end

    test "every invocation regenerates inventory from current trusted scope" do
      assert {:ok, %{append_system: first}} =
               CodeMode.prepare_context(%{}, code_mode_scope: @scope)

      assert first =~ "fs.read"
      empty = %{capabilities: [], tools: @scope.tools}

      assert {:ok, %{append_system: second}} =
               CodeMode.prepare_context(%{}, code_mode_scope: empty)

      refute second =~ "fs.read"
      assert {:ok, overview} = Catalogue.overview(empty)
      assert second =~ overview["revision"]
      refute first =~ overview["revision"]
    end

    test "an empty offered tool list never advertises execution even in generation" do
      assert {:ok, %{append_system: text}} =
               CodeMode.prepare_context(%{purpose: :generation, request: %{tools: []}},
                 code_mode_scope: @scope
               )

      assert text =~ "no execution tools are offered"
      assert text =~ "fs.read"
      refute text =~ "tools.call"
      refute text =~ "Await api"
    end

    test "compaction retains a bounded read-only inventory without execution advertisement" do
      opts = [
        code_mode_scope: @scope,
        code_mode_inline_budget: 1_000_000,
        code_mode_exposure: :only
      ]

      projection = %{purpose: :compaction, request: %{tools: []}}
      assert {:ok, %{append_system: text}} = CodeMode.prepare_context(projection, opts)
      assert text =~ "read-only context for this compaction"
      assert text =~ "fs.read"
      refute text =~ "tools.call"
      refute text =~ "Await api"
      refute text =~ "Use discover"
      refute text =~ "discover op"
      refute text =~ "Use code"
      refute text =~ "input_schema"
      assert byte_size(text) <= 16_384

      assert {:ok, request} =
               H.Harness.apply_prepare_context(
                 CodeMode,
                 projection,
                 %{messages: [], tools: []},
                 opts
               )

      assert request.tools == []
      assert [%{role: "system", content: [%{text: ^text}]}] = request.messages
    end
  end

  defp directory(text) do
    [_, rest] =
      String.split(
        text,
        "Authorized namespace directory (all authorized functions, paginated):\n"
      )

    rest |> String.split("\n", parts: 2) |> hd() |> JSON.decode!()
  end

  # Reuse real validated definitions in an ephemeral synthetic corpus; no new
  # runtime modules or catalogue implementation are needed for pagination tests.
  defp many_namespaces_snapshot(count) do
    assert {:ok, snapshot} = Catalogue.snapshot(@scope)
    [record] = snapshot.records

    ids =
      for index <- 1..count,
          prefix <- ["first", "space_#{String.pad_leading(to_string(index), 2, "0")}"],
          do: "#{prefix}.item_#{index}"

    records =
      ids
      |> Enum.sort()
      |> Enum.map(fn id -> %{record | definition: Map.put(record.definition, "id", id)} end)

    %{snapshot | records: records, by_id: Map.new(records, &{&1.definition["id"], &1})}
  end
end
