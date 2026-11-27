defmodule H.Provider.StockCatalogTest do
  use ExUnit.Case, async: true

  alias H.Provider.{Fake, ReqLLM}
  alias H.Provider.ReqLLM.Catalog

  defmodule StockProvider do
    def list_all_stock_models(config), do: config.result
  end

  describe "list_all_stock_models/1" do
    test "enumerates each curated stock provider independent of model selection and overrides" do
      base = %{credentials_opts: [env: %{}]}
      models = Catalog.list_all_stock_models(base)

      config = %{
        provider: :openai,
        models: [],
        credentials_opts: [env: %{"OPENAI_API_KEY" => "fixture-key"}],
        compatible_providers: %{"custom" => %{models: %{}}}
      }

      # Only Codex availability may change with credential state.
      assert Enum.map(Catalog.list_all_stock_models(config), &Map.delete(&1, :unavailable_reason)) ==
               Enum.map(models, &Map.delete(&1, :unavailable_reason))

      for provider <- [
            :openai,
            :openai_codex,
            :anthropic,
            :google_vertex,
            :google,
            :deepseek,
            :openrouter,
            :ollama
          ] do
        expected = ReqLLM.list_models(Map.put(base, :provider, provider)) |> Enum.sort_by(& &1.id)
        assert Enum.filter(models, &(&1.provider == Atom.to_string(provider))) == expected
      end

      assert Enum.count(models, &(&1.provider == "openrouter")) in 1..11
      assert length(models) < 100
      assert Enum.map(models, & &1.id) == Enum.sort(Enum.map(models, & &1.id))
      assert length(Enum.uniq_by(models, & &1.id)) == length(models)

      assert Enum.any?(
               models,
               &(&1.id == "google:gemini-4-neon" and &1.max_output_tokens == 65_536)
             )

      assert Enum.any?(
               models,
               &(&1.id == "openai_codex:gpt-6.2-sol" and
                   &1.unavailable_reason == "Codex sign-in required (/login)")
             )

      assert is_binary(JSON.encode!(models))

      # The existing picker and default keep their configured-provider semantics.
      picker_config = %{credentials_opts: [env: %{"OPENAI_API_KEY" => "fixture-key"}]}
      assert Enum.all?(ReqLLM.list_models(picker_config), &(&1.provider == "openai"))
      assert ReqLLM.default_model(picker_config) == "openai:gpt-5.4"
    end

    test "marks an unavailable account store without exposing its error" do
      models = Catalog.list_all_stock_models(%{accounts: :missing_stock_catalog_accounts})

      assert Enum.any?(
               models,
               &(&1.provider == "openai_codex" and
                   &1.unavailable_reason == "Codex account store unavailable")
             )
    end

    test "daemon returns empty for unsupported adapters and forwards callback success and failure" do
      assert {:ok, []} = H.Daemon.list_all_stock_models(provider: Fake)

      assert {:ok, [%{id: "fixture:model"}]} =
               H.Daemon.list_all_stock_models(
                 provider: StockProvider,
                 provider_config: %{result: {:ok, [%{id: "fixture:model"}]}}
               )

      assert {:error, :unavailable} =
               H.Daemon.list_all_stock_models(
                 provider: StockProvider,
                 provider_config: %{result: {:error, :unavailable}}
               )
    end
  end
end
