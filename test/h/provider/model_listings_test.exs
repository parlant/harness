defmodule H.Provider.ModelListingsTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  alias H.Accounts
  alias H.Accounts.Vault
  alias H.Provider.ModelListings

  @key "fixture-test-key"

  test "HTTP options work with the real Finch adapter against loopback" do
    assert {:ok, _} = Application.ensure_all_started(:req)

    server =
      start_supervised!(
        {Bandit,
         ip: {127, 0, 0, 1},
         port: 0,
         plug: fn conn, _ -> send_resp(conn, 200, ~s({"data":[]})) end}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    request =
      :openai
      |> ModelListings.request(@key)
      |> Req.merge(url: "http://127.0.0.1:#{port}/v1/models")

    assert {:ok, %Req.Response{status: 200, body: ~s({"data":[]})}} = Req.get(request)
  end

  describe "providers/0" do
    test "enumerates only official feeds" do
      assert ModelListings.providers() == [
               :openai,
               :anthropic,
               :google,
               :openrouter,
               :openai_codex
             ]
    end
  end

  describe "fetch/2" do
    test "OpenAI allows only recognized first-party streaming Responses families" do
      config =
        keyed(fn conn ->
          assert_request(conn, "api.openai.com", "/v1/models")
          assert get_req_header(conn, "authorization") == ["Bearer #{@key}"]
          assert conn.query_params == %{}

          ids = ~w(gpt-6.3-astra gpt-5.3-codex gpt-4o-mini-2024-07-18 o4-mini gpt-6.3-astra
          gpt-5-nonsense gpt-5-chat-latest gpt-4 o1-mini o3-pro gpt-audio gpt-realtime
          gpt-4o-mini-transcribe text-embedding-3-small ft:gpt-5.4:private gpt-5.3-codex-spark)

          Req.Test.json(conn, %{
            data:
              Enum.map(
                ids,
                &%{id: &1, object: "model", owned_by: "openai", name: @key, base_url: "untrusted"}
              ) ++
                [
                  %{id: "gpt-5.8", owned_by: "private-org"},
                  %{id: "gpt-5.7", shutdown_date: "2027-01-01"}
                ]
          })
        end)

      assert ModelListings.fetch(:openai, Map.put(config, :base_url, "https://elsewhere.invalid")) ==
               {:ok,
                Enum.map(
                  ~w(gpt-6.3-astra gpt-5.3-codex gpt-4o-mini-2024-07-18 o4-mini),
                  &%{"id" => &1}
                )}
    end

    @tag :tmp_dir
    test "uses stock vault and environment keys, never explicit inference credentials", %{
      tmp_dir: dir
    } do
      File.chmod!(dir, 0o700)
      accounts = start_supervised!({Accounts, data_dir: dir, sources: []})

      for {source, key} <- [{"first", "fixture-first"}, {"work", "fixture-vault"}] do
        assert {:ok, _} =
                 Accounts.put_api_key(accounts, %{
                   "provider" => "openai",
                   "source" => source,
                   "api_key" => key
                 })
      end

      assert {:ok, _} =
               Accounts.use_api_key(accounts, %{"provider" => "openai", "source" => "work"})

      env = %{"OPENAI_API_KEY" => "fixture-env", "GOOGLE_API_KEY" => "fixture-google"}
      owner = self()

      config = %{
        accounts: accounts,
        credentials_opts: [env: env],
        model_listings_plug: fn conn ->
          send(
            owner,
            {:credential, get_req_header(conn, "authorization"),
             get_req_header(conn, "x-goog-api-key")}
          )

          Req.Test.json(conn, %{data: [], models: []})
        end
      }

      assert ModelListings.fetch(:openai, config) == {:ok, []}
      assert_received {:credential, ["Bearer fixture-vault"], []}
      assert ModelListings.fetch(:google, config) == {:ok, []}
      assert_received {:credential, [], ["fixture-google"]}

      explicit =
        Map.merge(config, %{
          provider: :openai,
          credentials: %{api_key: "fixture-private-gateway"},
          credentials_opts: [env: env, api_key: @key]
        })

      assert ModelListings.fetch(:openai, explicit) == {:ok, []}
      assert_received {:credential, ["Bearer fixture-vault"], []}
      assert ModelListings.fetch(:google, explicit) == {:ok, []}
      assert_received {:credential, [], ["fixture-google"]}
      assert ModelListings.fetch(:anthropic, explicit) == {:error, :not_configured}

      unscoped = Map.drop(explicit, [:provider])
      assert ModelListings.fetch(:openai, unscoped) == {:ok, []}
      assert_received {:credential, ["Bearer fixture-vault"], []}
      assert ModelListings.fetch(:anthropic, config) == {:error, :not_configured}

      assert ModelListings.fetch(:openai, %{config | accounts: :missing_listing_accounts}) ==
               {:error, :credentials_unavailable}

      refute_received {:credential, _, _}
    end

    test "Anthropic paginates fixed endpoint and projects only typed, active rows" do
      config =
        keyed(fn conn ->
          assert_request(conn, "api.anthropic.com", "/v1/models")
          assert get_req_header(conn, "x-api-key") == [@key]
          assert get_req_header(conn, "anthropic-version") == ["2023-06-01"]
          assert conn.query_params["lifecycle"] == ["active"]
          assert conn.query_params["limit"] == "100"

          case conn.query_params["after_id"] do
            nil ->
              Req.Test.json(conn, %{
                has_more: true,
                last_id: "claude-sonnet-5-5",
                data: [
                  %{
                    id: "claude-sonnet-5-5",
                    lifecycle: "active",
                    display_name: " Claude Sonnet 5.5 ",
                    max_input_tokens: 1_000_000,
                    max_tokens: 64_000,
                    capabilities: %{
                      thinking: %{
                        supported: true,
                        types: %{adaptive: %{supported: true}, enabled: %{supported: false}}
                      },
                      image_input: %{supported: false},
                      server_tools: %{supported: true}
                    },
                    auth: @key,
                    url: "https://elsewhere.invalid"
                  },
                  %{id: "claude-opus-4-8", lifecycle: "retired"},
                  %{id: "claude-internal-9"}
                ]
              })

            "claude-sonnet-5-5" ->
              Req.Test.json(conn, %{
                has_more: false,
                data: [
                  %{id: "claude-sonnet-5-5", display_name: "duplicate"},
                  %{
                    id: "claude-haiku-5-5",
                    display_name: "echo #{@key}",
                    max_input_tokens: -1,
                    max_tokens: "4096",
                    capabilities: %{thinking: true}
                  },
                  nil
                ]
              })
          end
        end)

      assert ModelListings.fetch(:anthropic, config) ==
               {:ok,
                [
                  %{
                    "id" => "claude-sonnet-5-5",
                    "name" => "Claude Sonnet 5.5",
                    "context" => 1_000_000,
                    "output" => 64_000,
                    "reasoning" => true,
                    "thinking_types" => ["adaptive"],
                    "images" => false
                  },
                  %{"id" => "claude-haiku-5-5"}
                ]}
    end

    test "Gemini uses the key header, opaque page token and synchronous-generation family checks" do
      config =
        keyed(fn conn ->
          assert_request(conn, "generativelanguage.googleapis.com", "/v1beta/models")
          assert get_req_header(conn, "x-goog-api-key") == [@key]
          assert conn.query_params["pageSize"] == "100"
          refute Map.has_key?(conn.query_params, "key")

          case conn.query_params["pageToken"] do
            nil ->
              Req.Test.json(conn, %{
                nextPageToken: "opaque&key=fake/+=",
                models: [
                  %{
                    name: "models/gemini-4-neon",
                    displayName: "Gemini 4 Neon",
                    inputTokenLimit: 1_048_576,
                    outputTokenLimit: 65_536,
                    thinking: true,
                    supportedGenerationMethods: ["generateContent"],
                    description: "Ignore me"
                  },
                  %{
                    name: "models/gemini-3-pro-image-preview",
                    supportedGenerationMethods: ["generateContent"]
                  },
                  %{
                    name: "models/gemini-2.5-flash-preview-tts",
                    supportedGenerationMethods: ["generateContent"]
                  },
                  %{
                    name: "models/gemini-4-carbon",
                    supportedGenerationMethods: ["bidiGenerateContent"]
                  },
                  %{name: "models/gemini-4-argon", supportedGenerationMethods: "generateContent"},
                  %{
                    name: "elsewhere/gemini-4-hydrogen",
                    supportedGenerationMethods: ["generateContent"]
                  }
                ]
              })

            "opaque&key=fake/+=" ->
              refute Map.has_key?(conn.query_params, "fake")

              Req.Test.json(conn, %{
                models: [
                  %{
                    name: "models/gemini-3.8-flash",
                    displayName: String.duplicate("é", 81),
                    inputTokenLimit: 10_000_001,
                    outputTokenLimit: 65_536.5,
                    thinking: "unknown",
                    supportedGenerationMethods: ["generateContent"]
                  }
                ]
              })
          end
        end)

      assert ModelListings.fetch(:google, config) ==
               {:ok,
                [
                  %{
                    "id" => "gemini-4-neon",
                    "name" => "Gemini 4 Neon",
                    "context" => 1_048_576,
                    "output" => 65_536,
                    "reasoning" => true
                  },
                  %{"id" => "gemini-3.8-flash"}
                ]}
    end

    test "OpenRouter requires text-only output and explicit tools, and never sends its key" do
      architecture = %{input_modalities: ["text", "image"], output_modalities: ["text"]}

      good = %{
        id: "vendor/new-chat",
        name: " Vendor: New Chat ",
        architecture: architecture,
        supported_parameters: ["tools", "reasoning"],
        context_length: 500_000,
        top_provider: %{context_length: 272_000, max_completion_tokens: 128_000},
        pricing: %{
          prompt: "0.000002",
          completion: 0.00001,
          input_cache_read: "0",
          input_cache_write: "-1",
          web_search: "0.01"
        },
        endpoint: "https://elsewhere.invalid"
      }

      plug = fn conn ->
        assert_request(conn, "openrouter.ai", "/api/v1/models")
        assert_public_request(conn)

        Req.Test.json(conn, %{
          data: [
            good,
            %{
              good
              | id: "vendor/other:free",
                name: "\u202Espoof",
                architecture: %{architecture | input_modalities: ["text"]},
                supported_parameters: ["tools"],
                pricing: %{prompt: "0.1", overrides: [%{prompt: "0.01"}]}
            },
            %{good | id: "vendor/batch:batch"},
            %{good | id: "vendor/no-tools", supported_parameters: ["reasoning"]},
            %{good | id: "vendor/unknown", architecture: %{}},
            %{
              good
              | id: "vendor/not-chat",
                architecture: %{architecture | output_modalities: ["image", "text"]}
            },
            %{good | id: "openrouter/auto"}
          ]
        })
      end

      config = %{
        credentials_opts: [env: %{"OPENROUTER_API_KEY" => @key}],
        model_listings_plug: plug
      }

      assert ModelListings.fetch(:openrouter, config) ==
               {:ok,
                [
                  %{
                    "id" => "vendor/new-chat",
                    "name" => "Vendor: New Chat",
                    "context" => 272_000,
                    "output" => 128_000,
                    "tools" => true,
                    "reasoning" => true,
                    "images" => true,
                    "input_price" => 2.0,
                    "output_price" => 10.0,
                    "cache_read_price" => 0.0
                  },
                  %{
                    "id" => "vendor/other:free",
                    "context" => 272_000,
                    "output" => 128_000,
                    "tools" => true,
                    "images" => false
                  }
                ]}
    end

    test "Codex consumes the public GitHub feed, requiring displayed and supported entries and explicit Lite" do
      good = %{
        slug: "gpt-6.3-astra",
        display_name: "GPT-6.3 Astra",
        visibility: "list",
        supported_in_api: true,
        context_window: 272_000,
        max_context_window: 872_000,
        use_responses_lite: true,
        input_modalities: ["text", "image"],
        model_messages: %{instructions: "drop this"}
      }

      config =
        public(fn conn ->
          assert_request(
            conn,
            "raw.githubusercontent.com",
            "/openai/codex/main/codex-rs/models-manager/models.json"
          )

          assert_public_request(conn)

          send_resp(
            conn,
            200,
            JSON.encode!(%{
              models: [
                good,
                %{
                  good
                  | slug: "gpt-5.5",
                    display_name: "GPT-5.5",
                    use_responses_lite: false,
                    input_modalities: ["text"]
                },
                %{good | slug: "gpt-6.2-sol", visibility: "hide"},
                %{good | slug: "gpt-6-luna", supported_in_api: false},
                %{good | slug: "gpt-6.1-sol", context_window: "500000"},
                %{good | slug: "gpt-6.1-terra", use_responses_lite: "true"},
                %{good | slug: "gpt-6.2-astra"} |> Map.delete(:use_responses_lite)
              ]
            })
          )
        end)

      assert ModelListings.fetch(:openai_codex, config) ==
               {:ok,
                [
                  %{
                    "id" => "gpt-6.3-astra",
                    "name" => "GPT-6.3 Astra",
                    "context" => 272_000,
                    "responses_lite" => true,
                    "images" => true
                  },
                  %{
                    "id" => "gpt-5.5",
                    "name" => "GPT-5.5",
                    "context" => 272_000,
                    "responses_lite" => false,
                    "images" => false
                  }
                ]}
    end

    @tag :tmp_dir
    test "managed Codex reads sign-in status without refreshing expired tokens", %{tmp_dir: dir} do
      File.chmod!(dir, 0o700)
      {:ok, vault, %{}} = Vault.open(dir, ["work"])

      assert :ok =
               Vault.write(vault, "work", %{
                 "access_token" => "fixture-access",
                 "refresh_token" => "fixture-refresh",
                 "account_id" => "fixture-account",
                 "subject" => "fixture-subject",
                 "expires_at_ms" => 1
               })

      owner = self()

      accounts =
        start_supervised!(
          {Accounts,
           data_dir: dir, sources: ["work"], http: fn _ -> send(owner, :refresh_attempt) end}
        )

      config = %{
        accounts: accounts,
        credentials_opts: [env: %{}],
        model_listings_plug: fn conn ->
          assert_public_request(conn)
          Req.Test.json(conn, %{models: []})
        end
      }

      assert ModelListings.fetch(:openai_codex, config) == {:ok, []}

      assert ModelListings.fetch(
               :openai_codex,
               Map.put(config, :codex_account_policy, %{sources: ["other"]})
             ) == {:error, :not_configured}

      assert ModelListings.fetch(:openai_codex, %{
               config
               | accounts: nil,
                 credentials_opts: [env: %{"OPENAI_CODEX_ACCESS_TOKEN" => @key}]
             }) == {:ok, []}

      refute_received :refresh_attempt
    end

    test "bare, skipped and fake-stream configs do not access accounts or network" do
      owner = self()

      plug = fn conn ->
        send(owner, :request)
        send_resp(conn, 500, "")
      end

      config = %{credentials_opts: [env: %{}], model_listings_plug: plug}

      for provider <- ModelListings.providers() do
        assert ModelListings.fetch(provider, config) == {:error, :not_configured}

        for fence <- [%{skip_credentials: true}, %{stream_fn: fn _, _, _ -> raise "unused" end}] do
          fenced =
            config
            |> Map.merge(fence)
            |> Map.put(:accounts, self())
            |> Map.put(:public_model_listings, true)

          assert ModelListings.fetch(provider, fenced) == {:error, :not_configured}
        end
      end

      assert ModelListings.fetch("openai", config) == {:error, :unsupported_provider}
      refute_received :request
      refute_received {:"$gen_call", _, _}

      assert ModelListings.fetch(
               :openrouter,
               public(fn conn ->
                 assert_public_request(conn)
                 Req.Test.json(conn, %{data: []})
               end)
             ) == {:ok, []}
    end

    test "redirects and transient failures never cause another request or expose their bodies" do
      owner = self()

      for {status, error} <- [
            {302, :http_error},
            {401, :unauthorized},
            {403, :unauthorized},
            {429, :rate_limited},
            {500, :http_error}
          ] do
        config =
          keyed(fn conn ->
            send(owner, :request)

            conn
            |> put_resp_header("location", "https://elsewhere.invalid/?key=#{@key}")
            |> send_resp(status, "echo #{@key}")
          end)

        assert ModelListings.fetch(:openai, config) == {:error, error}
        assert_received :request
        refute_received :request
      end

      assert ModelListings.fetch(:openai, keyed(&Req.Test.transport_error(&1, :timeout))) ==
               {:error, :transport_error}
    end

    test "malformed envelopes fail and oversized streams stop instead of decoding a prefix" do
      for body <- ["not JSON", "[1]", ~s({"data":{}}), ~s({"error":"#{@key}"})] do
        assert ModelListings.fetch(:openai, keyed(&send_resp(&1, 200, body))) ==
                 {:error, :invalid_response}
      end

      config =
        keyed(fn conn ->
          conn = send_chunked(conn, 200)
          {:ok, conn} = chunk(conn, ~s({"data":[]}))
          {:ok, conn} = chunk(conn, :binary.copy(" ", 4 * 1024 * 1024))
          conn
        end)

      assert ModelListings.fetch(:openai, config) == {:error, :response_too_large}

      compressed =
        keyed(fn conn ->
          conn
          |> put_resp_header("content-encoding", "gzip")
          |> send_resp(200, :zlib.gzip(~s({"data":[]})))
        end)

      assert ModelListings.fetch(:openai, compressed) == {:error, :invalid_response}
    end

    test "a repeated cursor and a pagination overrun fail the entire fetch" do
      owner = self()

      loop =
        keyed(fn conn ->
          send(owner, :loop_page)
          Req.Test.json(conn, %{models: [], nextPageToken: "repeat"})
        end)

      assert ModelListings.fetch(:google, loop) == {:error, :invalid_response}
      assert_received :loop_page
      assert_received :loop_page
      refute_received :loop_page

      many =
        keyed(fn conn ->
          n = String.to_integer(conn.query_params["pageToken"] || "0")
          send(owner, {:page, n})
          Req.Test.json(conn, %{models: [], nextPageToken: Integer.to_string(n + 1)})
        end)

      assert ModelListings.fetch(:google, many) == {:error, :too_many_pages}
      for n <- 0..5, do: assert_received({:page, ^n})
      refute_received {:page, _}
    end
  end

  defp keyed(plug) do
    env = %{"OPENAI_API_KEY" => @key, "ANTHROPIC_API_KEY" => @key, "GOOGLE_API_KEY" => @key}
    %{credentials_opts: [env: env], model_listings_plug: plug}
  end

  defp public(plug),
    do: %{public_model_listings: true, credentials_opts: [env: %{}], model_listings_plug: plug}

  defp assert_request(conn, host, path) do
    assert conn.method == "GET"
    assert conn.scheme == :https
    assert conn.host == host
    assert conn.request_path == path
    assert get_req_header(conn, "accept-encoding") == ["identity"]
  end

  defp assert_public_request(conn) do
    for header <- ~w(authorization x-api-key x-goog-api-key cookie),
        do: assert(get_req_header(conn, header) == [])

    assert conn.query_params == %{}
  end
end
