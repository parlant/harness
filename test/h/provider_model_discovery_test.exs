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

    Elixir.ReqLLM.Providers.initialize()

    for spec <- [id, "openai:gpt-6.3-astra"] do
      assert {:ok, model} = Catalog.resolve_model(spec, ctx.config)

      assert {:ok, wire} =
               Elixir.ReqLLM.Providers.OpenAI.attach_stream(
                 model,
                 Elixir.ReqLLM.Context.new([Elixir.ReqLLM.Context.user("Hello")]),
                 [api_key: "fixture", max_retries: 0],
                 nil
               )

      assert wire.host == "api.openai.com"
      assert wire.path == "/v1/responses"
      refute List.keymember?(wire.headers, "x-openai-internal-codex-responses-lite", 0)

      assert %{"model" => wire_id, "stream" => true} =
               JSON.decode!(IO.iodata_to_binary(wire.body))

      assert wire_id == model.id
    end

    send(third_worker, {:listing, {:error, :invalid_response}})
    assert_receive {:fetch, _fourth_worker}, 1_000
    assert ReqLLM.context_window(id, ctx.config) == 123_000

    # Restart with refresh disabled to ensure the result really comes from disk.
    stop_supervised!(ModelDiscovery)
    start_supervised!({ModelDiscovery, data_dir: ctx.dir, name: ctx.name})
    assert ReqLLM.context_window(id, ctx.config) == 123_000
  end

  test "an authoritative empty listing clears last-good data, including after restart", ctx do
    id = "gpt-6.99-example"

    File.write!(
      Path.join(ctx.dir, "provider-model-cache.json"),
      JSON.encode!(%{version: 1, providers: %{openai: %{id => %{context: 123_000}}}})
    )

    fetch = fn
      :openai, _ -> {:ok, []}
      _, _ -> {:error, :not_configured}
    end

    start_supervised!(
      {ModelDiscovery, data_dir: ctx.dir, name: ctx.name, auto: true, fetch: fetch}
    )

    eventually(fn ->
      File.read!(Path.join(ctx.dir, "provider-model-cache.json")) |> JSON.decode!() ==
        %{"version" => 1, "providers" => %{}}
    end)

    stop_supervised!(ModelDiscovery)
    start_supervised!({ModelDiscovery, data_dir: ctx.dir, name: ctx.name})
    assert ModelDiscovery.snapshot(ctx.name) == {%{}, %{}}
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
          "openai" => %{"gpt-6.99-example" => %{"input_price" => 2.5, "output_price" => 4}},
          "google" => %{
            "gemini-4-neon" => %{"output" => 262_144},
            "gemini-2.5-pro" => %{"input_price" => 900, "output_price" => 901}
          }
        }
      })
    )

    assert :ok = ModelDiscovery.check_config(ctx.dir)
    eventually(fn -> ReqLLM.context_window(id, ctx.config) == 250_000 end)

    assert {:ok, %LLMDB.Model{name: "Astra local"} = codex} =
             Catalog.resolve_model(id, ctx.config)

    assert Elixir.ReqLLM.Providers.OpenAICodex.ResponsesLite.enabled?(codex)

    assert %{price_per_million_tokens: %{input: 2.5, output: 4}} =
             Enum.find(ReqLLM.list_models(ctx.config), &(&1.id == "openai:gpt-6.99-example"))

    assert {:ok, model} = Catalog.resolve_model("openai:gpt-6.99-example", ctx.config)

    assert {:ok, %{total: 6.5}} =
             Elixir.ReqLLM.Billing.calculate(
               %{input_tokens: 1_000_000, output_tokens: 1_000_000},
               model
             )

    assert {:ok, %LLMDB.Model{limits: %{output: 65_536}}} =
             Catalog.resolve_model("google:gemini-4-neon", ctx.config)

    gemini = "google:gemini-2.5-pro"
    assert {:ok, model} = Catalog.resolve_model(gemini, ctx.config)
    google_config = %{ctx.config | provider: :google}

    assert %{price_per_million_tokens: %{input: input, output: output}} =
             Enum.find(ReqLLM.list_models(google_config), &(&1.id == gemini))

    assert %{input: ^input, output: ^output} = model.cost
    assert input < 900 and output < 901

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

  test "uses provider-advertised Claude thinking modes in inference without a new build", ctx do
    Elixir.ReqLLM.Providers.initialize()
    opts = [data_dir: ctx.dir, name: ctx.name, auto: true]

    fetch = fn
      :anthropic, _ ->
        {:ok,
         [
           %{"id" => "claude-sonnet-9-9", "context" => 500_000, "thinking_types" => ["adaptive"]},
           %{"id" => "claude-haiku-9-9", "context" => 200_000},
           %{"id" => "claude-haiku-9-8", "thinking_types" => ["disabled", "between_tools"]}
         ]}

      _, _ ->
        {:error, :not_configured}
    end

    start_supervised!({ModelDiscovery, Keyword.put(opts, :fetch, fetch)})
    id = "anthropic:claude-sonnet-9-9"

    eventually(fn ->
      {cached, _overrides} = ModelDiscovery.snapshot(ctx.name)
      get_in(cached, [:anthropic, "claude-sonnet-9-9", "context"]) == 500_000
    end)

    for {model_id, adaptive?} <- [
          {id, true},
          {"anthropic:claude-haiku-9-9", false},
          {"anthropic:claude-haiku-9-8", false}
        ] do
      request =
        H.Context.build_request(
          [%{id: 1, kind: "user", data: %{text: "Hello"}}],
          %{model: model_id, thinking: "high"}
        )

      owner = self()

      stream = fn model, context, opts ->
        send(owner, {:inference, model, context, opts})

        {:ok,
         [
           Elixir.ReqLLM.StreamEvent.new(:text_delta, "Done"),
           Elixir.ReqLLM.StreamEvent.new(:finish, %{finish_reason: :stop})
         ]}
      end

      config = Map.merge(ctx.config, %{stream_fn: stream, credentials_opts: [api_key: "fixture"]})

      assert {:ok, %{content: [%{text: "Done"}]}} =
               ReqLLM.stream_turn(config, request, fn _ -> :ok end)

      assert_received {:inference, model, context, opts}
      assert opts[:max_retries] == 0

      assert {:ok, wire} =
               Elixir.ReqLLM.Providers.Anthropic.attach_stream(model, context, opts, nil)

      body = wire.body |> IO.iodata_to_binary() |> JSON.decode!()

      if adaptive? do
        assert %{"thinking" => %{"type" => "adaptive"}, "output_config" => %{"effort" => "high"}} =
                 body
      else
        refute Map.has_key?(body, "thinking")
        refute Map.has_key?(body, "output_config")
      end
    end
  end

  test "retries an unchanged listing after a transient local cache failure", ctx do
    path = Path.join(ctx.dir, "provider-model-cache.json")
    File.mkdir!(path)

    fetch = fn
      :openai, _ -> {:ok, [%{"id" => "gpt-6.99-example", "context" => 120_000}]}
      _, _ -> {:error, :not_configured}
    end

    start_supervised!(
      {ModelDiscovery,
       data_dir: ctx.dir, name: ctx.name, fetch: fetch, auto: true, refresh_interval_ms: 20}
    )

    eventually(fn -> ReqLLM.context_window("openai:gpt-6.99-example", ctx.config) == 120_000 end)
    File.rmdir!(path)
    eventually(fn -> File.regular?(path) end)
  end

  test "keeps metadata bounded and ignores a malformed disk cache", ctx do
    file = Path.join(ctx.dir, "provider-model-cache.json")
    File.write!(file, ~s({"version":1,"providers":{"openrouter":{"model":{"context":-1}}}}))
    pid = start_supervised!({ModelDiscovery, data_dir: ctx.dir, name: ctx.name})
    assert ModelDiscovery.snapshot(ctx.name) == {%{}, %{}}
    assert ModelDiscovery.snapshot(:nonexistent_model_discovery_table) == {%{}, %{}}
    assert :ok = GenServer.stop(pid)
  end

  test "recovers when async fetch worker crashes and stops owned Task.Supervisor cleanly", ctx do
    calls = :atomics.new(1, [])

    fetch = fn
      :openai, _ ->
        case :atomics.add_get(calls, 1, 1) do
          1 -> Process.exit(self(), :kill)
          _ -> {:ok, [%{"id" => "gpt-6.99-after-crash", "context" => 256_000}]}
        end

      _, _ ->
        {:error, :not_configured}
    end

    pid =
      start_supervised!(
        {ModelDiscovery,
         data_dir: ctx.dir, name: ctx.name, fetch: fetch, auto: true, refresh_interval_ms: 20}
      )

    eventually(fn ->
      {discovered, _} = ModelDiscovery.snapshot(ctx.name)
      get_in(discovered, [:openai, "gpt-6.99-after-crash", "context"]) == 256_000
    end)

    assert :ok = GenServer.stop(pid)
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
