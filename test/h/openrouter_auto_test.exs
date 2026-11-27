defmodule H.Provider.OpenRouterAutoTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias H.Provider.ReqLLM, as: Adapter

  describe "stream_turn/3" do
    test "sends Auto, tools and credentials to OpenRouter's chat endpoint without estimating cost" do
      {:ok, _} = Application.ensure_all_started(:bandit)
      {:ok, _} = Application.ensure_all_started(:finch)
      start_supervised!({Finch, ReqLLM.Application.get_finch_config()})
      start_supervised!({Task.Supervisor, name: ReqLLM.TaskSupervisor})
      owner = self()

      server =
        start_supervised!(
          {Bandit,
           ip: {127, 0, 0, 1},
           port: 0,
           plug: {__MODULE__, owner},
           thousand_island_options: [num_acceptors: 1, shutdown_timeout: 200]}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)

      for {app, key, value} <- [
            {:harness, __MODULE__, port},
            {:req_llm, :finch_request_adapter, __MODULE__}
          ] do
        previous = Application.fetch_env(app, key)
        Application.put_env(app, key, value)

        on_exit(fn ->
          case previous do
            {:ok, value} -> Application.put_env(app, key, value)
            :error -> Application.delete_env(app, key)
          end
        end)
      end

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
      assert response.usage.input_tokens == 12
      assert response.usage.output_tokens == 4
      refute Map.has_key?(response.usage, :total_cost)
      refute Map.has_key?(response.usage, :cost)
      assert response.usage.pricing.status == :unknown

      assert_receive {:request, "POST", "/api/v1/chat/completions",
                      ["Bearer fixture-openrouter-key"], body}

      assert body["model"] == "openrouter/auto"
      assert body["stream"] == true
      refute Map.has_key?(body, "plugins")
      refute Map.has_key?(body, "models")
      assert [%{"role" => "user", "content" => "Read the file"}] = body["messages"]
      assert [%{"function" => %{"name" => "read"}}] = body["tools"]
      assert_receive {:event, %{type: :start, provider: "openrouter", model: "openrouter/auto"}}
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

  def call(%Finch.Request{} = wire) do
    %{wire | scheme: :http, host: "127.0.0.1", port: Application.fetch_env!(:harness, __MODULE__)}
  end

  def init(owner), do: owner

  def call(conn, owner) do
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
        "usage" => %{
          "prompt_tokens" => 12,
          "completion_tokens" => 4,
          "total_tokens" => 16,
          "cost" => 0.42
        }
      }
    ]

    response =
      Enum.map_join(chunks, "", &("data: " <> JSON.encode!(&1) <> "\n\n")) <> "data: [DONE]\n\n"

    conn |> put_resp_content_type("text/event-stream") |> send_resp(200, response)
  end
end
