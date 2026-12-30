defmodule H.SubagentModelGuidanceTest do
  use ExUnit.Case, async: true

  alias H.Session.Subagents.ModelGuidance
  alias H.Tools.Subagent

  defmodule CatalogProvider do
    @moduledoc false

    def list_models(%{models: models}), do: models
  end

  defp model(id, input, output, extra \\ %{}) do
    Map.merge(
      %{
        id: id,
        supports_tools: true,
        price_per_million_tokens: %{input: input, output: output}
      },
      extra
    )
  end

  test "offers only verified cheaper available tool models, without changing unrelated tools" do
    models = [
      model("fake:large", 10, 30),
      model("fake:small", 1, 4),
      model("fake:mid", 5, 10),
      model("fake:output-expensive", 1, 50),
      model("fake:unavailable", 0, 0, %{unavailable_reason: "Sign-in required"}),
      model("fake:no-tools", 0, 0, %{supports_tools: false}),
      %{id: "fake:unknown-price", supports_tools: true}
    ]

    specs = [
      %{name: "subagent", description: Subagent.description()},
      %{name: "read", description: "Read a file"}
    ]

    [subagent, read] =
      ModelGuidance.enrich(specs, "fake:large", CatalogProvider, %{models: models})

    assert subagent.description =~ "lower published input and output prices"
    assert subagent.description =~ "fake:small, fake:mid"
    refute subagent.description =~ "fake:output-expensive"
    refute subagent.description =~ "fake:unavailable"
    refute subagent.description =~ "fake:no-tools"
    refute subagent.description =~ "fake:unknown-price"
    assert read == Enum.at(specs, 1)
    assert byte_size(subagent.description) <= 1_800
  end

  test "discovers bounded model IDs with prices and honest capability indicators" do
    models = [
      model("fake:small", 1, 4, %{supports_reasoning: true, context_window: 128_000}),
      model("fake:unavailable", 0, 0, %{unavailable_reason: "Sign-in required"}),
      model("fake:no-tools", 0, 0, %{supports_tools: false}),
      %{id: "other:unknown", supports_tools: true}
    ]

    text = ModelGuidance.list(CatalogProvider, %{models: models}, "fake")

    assert text =~
             "fake:small | USD/1M in=1 out=4 | proficiency=unrated | reasoning=yes | context=128000 tokens"

    refute text =~ "fake:unavailable"
    refute text =~ "fake:no-tools"
    refute text =~ "other:unknown"
    assert text =~ "Proficiency is not benchmarked"

    assert ModelGuidance.list(CatalogProvider, %{models: models}, "other") =~
             "other:unknown | USD/1M in=unknown out=unknown | proficiency=unrated"
  end

  test "unknown and reversed IDs return same-provider candidates, without guessing a model" do
    models = [model("fake:large", 10, 30), model("fake:small", 1, 4)]

    assert {:error, "invalid_model", message} =
             ModelGuidance.validate("small:fake", CatalogProvider, %{models: models})

    assert message =~ "provider:model ID (not model:provider)"
    assert message =~ "Similar available IDs: fake:small"
    assert message =~ "The child was not started"
    assert :ok = ModelGuidance.validate("fake:small", CatalogProvider, %{models: models})
  end

  test "unlisted ReqLLM IDs are allowed only if the underlying adapter resolves them" do
    config = %{models: []}
    assert :ok = ModelGuidance.validate("openai_codex:gpt-6-astra", H.Provider.ReqLLM, config)

    assert {:error, "invalid_model", message} =
             ModelGuidance.validate("gpt-6-astra:openai_codex", H.Provider.ReqLLM, config)

    assert message =~ "provider:model"
  end

  test "unknown parent pricing describes alternatives without claiming savings" do
    [subagent] =
      ModelGuidance.enrich(
        [%{name: "subagent", description: Subagent.description()}],
        "fake:unknown",
        CatalogProvider,
        %{models: [model("fake:small", 1, 4)]}
      )

    assert subagent.description =~ "not verified cheaper than the parent"
    assert subagent.description =~ "fake:small"
  end

  test "without subagent exposure never consults the model catalog" do
    assert [%{name: "read"}] ==
             ModelGuidance.enrich([%{name: "read"}], "fake:large", CatalogProvider, %{})
  end
end
