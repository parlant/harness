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
      assert text =~ "Namespaces on this page: [\"fs\"]"
      assert text =~ "prepare → execute → reduce"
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
        assert byte_size(text) - byte_size(base) <= budget * 4
        assert byte_size(text) <= 16_384
        assert String.valid?(text)
        for id <- @denied, do: refute(text =~ id)
      end

      text = Prompt.render(@scope, code_mode_inline_budget: 4_000)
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
        assert byte_size(text) - byte_size(base) <= budget * 4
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
          "Selected complete contracts (estimated token budget, four bytes/token):\n"
        )

      definitions = contracts |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      assert definitions != []

      for definition <- definitions do
        assert definition["input_schema"]["type"] == "object"
        assert definition["id"] in Catalogue.function_ids(scope)
      end
    end

    test "exposure is a trusted option, not scope metadata" do
      assert Prompt.render(@scope, code_mode_exposure: :on) =~ "Exposed mode: on"
      assert Prompt.render(@scope, code_mode_exposure: :only) =~ "Exposed mode: only"
      assert Prompt.render(@scope, code_mode_exposure: "only") =~ "Exposed mode: only"
      assert Prompt.render(Map.put(@scope, "code_mode_exposure", "only")) =~ "Exposed mode: on"
    end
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
      refute text =~ "h.call"
      refute text =~ "h.plan"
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
      refute text =~ "h.call"
      refute text =~ "h.plan"
      refute text =~ "Use discover"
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
end
