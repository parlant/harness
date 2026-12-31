defmodule H.Provider.OpenRouterAutoTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias H.Provider.ReqLLM, as: Adapter

  describe "stream_turn/3" do
    test "sends Auto, tools and credentials and preserves the reported model and cost" do
      local_server(%{"cost" => 0.42})
      owner = self()

      request = %{
        model: "openrouter:openrouter/auto",
        messages: [%{role: "user", content: [%{type: "text", text: "Read the file"}]}],
        tools: [%{name: "read", description: "Read", parameters_schema: %{"type" => "object"}}]
      }

      config = %{credentials_opts: [env: %{"OPENROUTER_API_KEY" => "fixture-openrouter-key"}]}
      assert {:ok, response} = Adapter.stream_turn(config, request, &send(owner, {:event, &1}))
      assert response.content == [%{type: "text", text: "Hello"}]

      assert response.tool_calls == [
               %{id: "call_1", name: "read", arguments: %{"path" => "mix.exs"}}
             ]

      assert response.finish_reason == "tool_calls"
      assert response.provider_meta.openrouter_returned_model == "vendor/routed-model"
      assert response.provider_meta.openrouter_reported_cost == 0.42

      assert %{
               input_tokens: 12,
               output_tokens: 4,
               total_cost: 0.42,
               cost: 0.42,
               pricing: %{status: :reported, currency: "USD", total: 0.42}
             } = response.usage

      assert_receive {:event, %{type: :usage, usage: %{cost: 0.42}}}

      assert {usage_doc, _} =
               H.Document.accumulate_usage(H.Document.initial("usage"), response.usage)

      assert usage_doc["cost"] == 0.42

      assert_receive {:request, "POST", "/v1/chat/completions", ["Bearer fixture-openrouter-key"],
                      body}

      assert body["model"] == "openrouter/auto"
      assert body["stream"] == true
      assert body["stream_options"] == %{"include_usage" => true}
      assert body["usage"] == %{"include" => true}
      refute Map.has_key?(body, "plugins")
      refute Map.has_key?(body, "models")
      assert [%{"role" => "user", "content" => "Read the file"}] = body["messages"]
      assert [%{"function" => %{"name" => "read"}}] = body["tools"]
      assert_receive {:event, %{type: :start, provider: "openrouter", model: "openrouter/auto"}}
    end

    test "threads cache identity into OpenRouter's actual request body" do
      local_server(%{})
      sid = "private-local-session"

      config = %{credentials_opts: [env: %{"OPENROUTER_API_KEY" => "fixture-openrouter-key"}]}
      request = %{model: "openrouter:openrouter/auto", session_id: sid, conversation_id: 1}

      assert {:ok, _} = Adapter.stream_turn(config, request, fn _ -> :ok end)
      assert_receive {:request, "POST", "/v1/chat/completions", _, body}
      assert String.starts_with?(body["prompt_cache_key"], "h-v1-")
      assert byte_size(body["prompt_cache_key"]) <= 64
      assert body["session_id"] == body["prompt_cache_key"]
      refute JSON.encode!(body) =~ sid
    end

    test "keeps Auto cost unknown when OpenRouter does not report it" do
      local_server(%{})

      config = %{credentials_opts: [env: %{"OPENROUTER_API_KEY" => "fixture-openrouter-key"}]}

      assert {:ok, response} =
               Adapter.stream_turn(config, %{model: "openrouter:openrouter/auto"}, fn _ -> :ok end)

      assert response.provider_meta.openrouter_returned_model == "vendor/routed-model"
      refute Map.has_key?(response.provider_meta, :openrouter_reported_cost)
      assert response.usage.input_tokens == 12
      assert response.usage.output_tokens == 4
      refute Map.has_key?(response.usage, :total_cost)
      refute Map.has_key?(response.usage, :cost)
      assert response.usage.pricing == %{status: :unknown}

      assert {usage_doc, _} =
               H.Document.accumulate_usage(H.Document.initial("usage"), response.usage)

      assert usage_doc["cost"] == 0.0
      assert_receive {:request, "POST", "/v1/chat/completions", _, _}
    end

    @tag :tmp_dir
    test "uses the active stored OpenRouter key and disables transport retries", %{tmp_dir: dir} do
      File.chmod!(dir, 0o700)
      accounts = start_supervised!({H.Accounts, data_dir: dir, sources: []})

      assert {:ok, _} =
               H.Accounts.put_api_key(accounts, %{
                 "provider" => "openrouter",
                 "source" => "personal",
                 "api_key" => "fixture-stored-key"
               })

      owner = self()

      config = %{
        accounts: accounts,
        credentials_opts: [env: %{"OPENROUTER_API_KEY" => "fixture-env-key"}],
        stream_fn: fn model, _context, opts ->
          send(owner, {:dispatch, model, opts})
          {:ok, [ReqLLM.StreamEvent.new(:text_delta, "ok")]}
        end
      }

      assert {:ok, _} =
               Adapter.stream_turn(config, %{model: "openrouter:openrouter/auto"}, fn _ -> :ok end)

      assert_receive {:dispatch, %LLMDB.Model{provider: :openrouter, id: "openrouter/auto"}, opts}
      assert opts[:api_key] == "fixture-stored-key"
      assert opts[:max_retries] == 0

      assert Enum.any?(
               Adapter.list_models(%{accounts: accounts, credentials_opts: [env: %{}]}),
               &(&1.id == "openrouter:openrouter/auto")
             )
    end

    test "reports missing credentials without dispatching" do
      config = %{
        credentials_opts: [env: %{}],
        stream_fn: fn _, _, _ -> flunk("unexpected dispatch") end
      }

      assert {:error, %{code: "missing_provider_credential", retryable: false}} =
               Adapter.stream_turn(config, %{model: "openrouter:openrouter/auto"}, fn _ -> :ok end)
    end
  end

  defp local_server(extra_usage) do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:finch)
    ReqLLM.Providers.initialize()
    start_supervised!({Finch, ReqLLM.Application.get_finch_config()})
    start_supervised!({Task.Supervisor, name: ReqLLM.TaskSupervisor})

    server =
      start_supervised!(
        {Bandit,
         ip: {127, 0, 0, 1},
         port: 0,
         plug: {__MODULE__, {self(), extra_usage}},
         thousand_island_options: [num_acceptors: 1, shutdown_timeout: 200]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    previous = Application.fetch_env(:req_llm, :openrouter)
    Application.put_env(:req_llm, :openrouter, base_url: "http://127.0.0.1:#{port}/v1")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :openrouter, value)
        :error -> Application.delete_env(:req_llm, :openrouter)
      end
    end)
  end

  def init(opts), do: opts

  def call(conn, {owner, extra_usage}) do
    {:ok, body, conn} = read_body(conn)

    send(
      owner,
      {:request, conn.method, conn.request_path, get_req_header(conn, "authorization"),
       JSON.decode!(body)}
    )

    chunks = [
      %{
        "id" => "gen-1",
        "model" => "vendor/routed-model",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{
              "role" => "assistant",
              "content" => "Hello",
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "call_1",
                  "type" => "function",
                  "function" => %{"name" => "read", "arguments" => "{\"path\":\"mix.exs\"}"}
                }
              ]
            },
            "finish_reason" => nil
          }
        ]
      },
      %{
        "id" => "gen-1",
        "model" => "vendor/routed-model",
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "tool_calls"}]
      },
      %{
        "id" => "gen-1",
        "model" => "vendor/routed-model",
        "choices" => [],
        "usage" =>
          Map.merge(
            %{"prompt_tokens" => 12, "completion_tokens" => 4, "total_tokens" => 16},
            extra_usage
          )
      }
    ]

    response =
      Enum.map_join(chunks, "", &("data: " <> JSON.encode!(&1) <> "\n\n")) <> "data: [DONE]\n\n"

    conn |> put_resp_content_type("text/event-stream") |> send_resp(200, response)
  end
end
