defmodule H.ProviderModelDiscoveryTest do
  use ExUnit.Case, async: true

  alias H.Provider.{ModelDiscovery, ReqLLM}
  alias H.Provider.ReqLLM.Catalog

  setup do
    unique = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "h-discovery-#{unique}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    name = :"h_test_model_discovery_#{unique}"
    %{dir: dir, name: name, config: %{provider: :openai, model_discovery: name}}
  end

  test "discovers a new model in the running daemon without changing its default, retaining it offline",
       ctx do
    parent = self()
    model_id = "gpt-6.99-example"

    fetch = fn
      :openai, _ ->
        send(parent, {:fetch, self()})

        receive do
          {:listing, listing} -> listing
        end

      _, _ ->
        {:error, :not_configured}
    end

    start_supervised!(
      {ModelDiscovery,
       data_dir: ctx.dir, name: ctx.name, auto: true, fetch: fetch, refresh_interval_ms: 10}
    )

    assert_receive {:fetch, worker}
    refute Enum.any?(ReqLLM.list_models(ctx.config), &(&1.id == "openai:#{model_id}"))
    default = ReqLLM.default_model(ctx.config)
    send(worker, {:listing, {:ok, [%{"id" => model_id, "context" => 123_000}]}})

    assert_receive {:fetch, second_worker}, 1_000
    send(second_worker, {:listing, {:error, :offline}})
    assert_receive {:fetch, third_worker}, 1_000
    send(third_worker, {:listing, {:ok, []}})
    assert_receive {:fetch, _}, 1_000

    id = "openai:#{model_id}"
    assert ReqLLM.default_model(ctx.config) == default

    assert %{context_window: 123_000, supports_tools: true} =
             Enum.find(ReqLLM.list_models(ctx.config), &(&1.id == id))

    assert {:ok, all} = ReqLLM.list_all_stock_models(ctx.config)
    assert Enum.any?(all, &(&1.id == id))
    assert ReqLLM.context_window(id, ctx.config) == 123_000

    assert {:ok, %LLMDB.Model{provider: :openai, id: ^model_id, extra: extra}} =
             Catalog.resolve_model(id, ctx.config)

    assert Catalog.get_nested(extra, [:wire, :protocol]) == "openai_responses"

    # Restart with refresh disabled to ensure the result really comes from disk.
    stop_supervised!(ModelDiscovery)
    start_supervised!({ModelDiscovery, data_dir: ctx.dir, name: ctx.name})
    assert ReqLLM.context_window(id, ctx.config) == 123_000
  end

  test "hot-reloads owner metadata for bundled or new models and rejects invalid settings", ctx do
    start_supervised!({ModelDiscovery, data_dir: ctx.dir, name: ctx.name, config_interval_ms: 10})
    file = Path.join(ctx.dir, "models.json")
    id = "openai_codex:gpt-6.3-astra"
    assert ReqLLM.context_window(id, ctx.config) == 272_000

    File.write!(
      file,
      JSON.encode!(%{
        "version" => 1,
        "refresh" => false,
        "models" => %{
          "openai_codex" => %{"gpt-6.3-astra" => %{"context" => 250_000, "name" => "Astra local"}},
          "openai" => %{"gpt-6.99-example" => %{"input_price" => 2.5}}
        }
      })
    )

    assert :ok = ModelDiscovery.check_config(ctx.dir)
    eventually(fn -> ReqLLM.context_window(id, ctx.config) == 250_000 end)

    assert {:ok, %LLMDB.Model{name: "Astra local"} = codex} =
             Catalog.resolve_model(id, ctx.config)

    assert Elixir.ReqLLM.Providers.OpenAICodex.ResponsesLite.enabled?(codex)

    assert %{price_per_million_tokens: %{input: 2.5}} =
             Enum.find(ReqLLM.list_models(ctx.config), &(&1.id == "openai:gpt-6.99-example"))

    File.write!(
      file,
      ~s({"version":1,"models":{"openai":{"gpt-test":{"url":"https://invalid.example"}}}})
    )

    assert {:error, :invalid_models_json} = ModelDiscovery.check_config(ctx.dir)
    eventually(fn -> :sys.get_state(ctx.name).invalid_config? end)
    assert ReqLLM.context_window(id, ctx.config) == 250_000

    File.rm!(file)
    eventually(fn -> ReqLLM.context_window(id, ctx.config) == 272_000 end)
  end

  test "keeps metadata bounded and ignores a malformed disk cache", ctx do
    file = Path.join(ctx.dir, "provider-model-cache.json")
    File.write!(file, ~s({"version":1,"providers":{"openrouter":{"model":{"context":-1}}}}))
    start_supervised!({ModelDiscovery, data_dir: ctx.dir, name: ctx.name})
    assert ModelDiscovery.snapshot(ctx.name) == {%{}, %{}}
  end

  defp eventually(fun, left \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, left) do
    if not fun.() do
      Process.sleep(10)
      eventually(fun, left - 1)
    end
  end
end
