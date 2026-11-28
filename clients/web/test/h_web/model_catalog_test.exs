defmodule HWeb.ModelCatalogTest do
  use ExUnit.Case, async: true

  alias HWeb.ModelCatalog

  test "prices distinguish absent, invalid, partial and zero values across transports" do
    assert ModelCatalog.price(%{}) == "Input unknown · output unknown per million tokens"

    assert ModelCatalog.price(%{price_per_million_tokens: %{input: 1.25, output: 0}}) ==
             "Input $1.25 · output $0 per million tokens"

    assert ModelCatalog.price(%{price_per_million_tokens: %{"input" => 0.01, "output" => 2}}) ==
             "Input $0.01 · output $2 per million tokens"

    assert ModelCatalog.price(%{price_per_million_tokens: %{input: -1, output: "0"}}) ==
             "Input unknown · output unknown per million tokens"

    assert ModelCatalog.price(%{price_per_million_tokens: %{"input" => 0}}) ==
             "Input $0 · output unknown per million tokens"
  end

  test "auto is variable even if metadata contains misleading zero or negative sentinel prices" do
    auto = %{
      id: "openrouter:openrouter/auto",
      provider: "openrouter",
      name: "Auto",
      price_per_million_tokens: %{input: 0, output: -1}
    }

    assert ModelCatalog.price(auto) =~ "Variable"
  end

  test "local model marks use a known upstream or a safe fallback" do
    assert ModelCatalog.model_icon(%{id: "openrouter:openai/model", provider: "openrouter"}) ==
             "/assets/images/catalog/openai.svg"

    assert ModelCatalog.model_icon(%{id: "openrouter:unknown/model", provider: "openrouter"}) ==
             nil

    assert ModelCatalog.model_mark(%{id: "x", name: "Example model"}) == "EM"
  end

  test "auto has the exact route understood by the installed provider" do
    assert {:ok, model} = H.Provider.ReqLLM.Catalog.resolve_model("openrouter:openrouter/auto")
    assert model.provider == :openrouter
    assert model.id == "openrouter/auto"
  end
end
