defmodule H.Provider.ReqLLMTest do
  use ExUnit.Case, async: true

  alias H.Context
  alias H.Provider.ReqLLM, as: Adapter
  alias H.Provider.ReqLLM.Catalog
  alias ReqLLM.{StreamChunk, StreamEvent, StreamResponse}
  alias ReqLLM.StreamResponse.MetadataHandle

  describe "stream_turn/3" do
    test "projects StreamResponse chunks, tool calls, usage, and closes stream_resp" do
      test_pid = self()
      closed_ref = make_ref()

      request =
        Context.build_request(
          [%{id: 1, kind: "user", data: %{text: "Read mix.exs"}}],
          %{model: "anthropic:claude-sonnet-4-5", system_prompt: "Sys", thinking: "high"},
          [%{name: "read", description: "Read", parameters_schema: %{"type" => "object"}}]
        )

      stream_fn = fn model, %ReqLLM.Context{} = ctx, opts ->
        send(test_pid, {:stream_called, model, ctx, opts})

        {:ok, metadata_handle} =
          MetadataHandle.start_link(fn ->
            %{
              finish_reason: :tool_calls,
              usage: %{input_tokens: 12, output_tokens: 8, total_tokens: 20}
            }
          end)

        chunks = [
          StreamChunk.thinking("Checking...", %{thought_signature: "tsig-1"}),
          StreamChunk.text("Opening file. "),
          StreamChunk.tool_call("read", %{}, %{id: "call_1", index: 0, start: true}),
          StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: ~s({"path":"mix.exs"})}})
        ]

        {:ok,
         %StreamResponse{
           stream: chunks,
           metadata_handle: metadata_handle,
           cancel: fn ->
             send(test_pid, {:closed, closed_ref})
             :ok
           end,
           model: model,
           context: ctx
         }}
      end

      collector = start_supervised!({Agent, fn -> [] end})
      emit = fn ev -> Agent.update(collector, &(&1 ++ [ev])) end

      assert {:ok, response} =
               Adapter.stream_turn(
                 %{
                   stream_fn: stream_fn,
                   credentials_opts: [api_key: "sk-test-123"]
                 },
                 request,
                 emit
               )

      assert_receive {:stream_called, %LLMDB.Model{provider: :anthropic}, %ReqLLM.Context{}, opts}
      assert opts[:api_key] == "sk-test-123"
      assert opts[:reasoning_effort] == :high
      assert [%ReqLLM.Tool{name: "read"}] = opts[:tools]
      assert_receive {:closed, ^closed_ref}

      events = Agent.get(collector, & &1)
      assert Enum.any?(events, &match?(%{type: :start, provider: "anthropic"}, &1))

      assert Enum.any?(
               events,
               &match?(
                 %{
                   type: :thinking_delta,
                   text: "Checking...",
                   metadata: %{thought_signature: "tsig-1"}
                 },
                 &1
               )
             )

      assert Enum.any?(events, &match?(%{type: :text_delta, text: "Opening file. "}, &1))

      assert Enum.any?(
               events,
               &match?(
                 %{type: :tool_call_delta, id: "call_1", args_delta: ~s({"path":"mix.exs"})},
                 &1
               )
             )

      assert Enum.any?(
               events,
               &match?(%{type: :usage, usage: %{input_tokens: 12, output_tokens: 8}}, &1)
             )

      assert response.finish_reason == "tool_calls"

      assert response.content == [
               %{
                 type: "thinking",
                 text: "Checking...",
                 signature: "tsig-1",
                 metadata: %{thought_signature: "tsig-1"}
               },
               %{type: "text", text: "Opening file. "}
             ]

      assert response.tool_calls == [
               %{id: "call_1", name: "read", arguments: %{"path" => "mix.exs"}}
             ]

      assert response.usage.total_tokens == 20
    end

    test "threads stable opaque cache identities through supported stock transports" do
      for {model_id, key_name, session_name} <- [
            {"openai:gpt-5.4", :prompt_cache_key, nil},
            {"openai_codex:gpt-6.2-sol", :prompt_cache_key, :session_id},
            {"openrouter:openai/gpt-5.4", :openrouter_prompt_cache_key, :openrouter_session_id}
          ] do
        request =
          Context.build_request([], %{model: model_id})
          |> Map.merge(%{session_id: "local-session", conversation_id: 1})

        # Observe the real request options with a fake transport, without network I/O.
        owner = self()

        config = %{
          skip_credentials: true,
          stream_fn: fn _model, _context, opts ->
            send(owner, {:cache_opts, opts})
            {:ok, [StreamEvent.new(:text_delta, "ok")]}
          end
        }

        for identity <- [
              %{session_id: "local-session", conversation_id: 1},
              %{session_id: "local-session", conversation_id: 1},
              %{session_id: "local-session", conversation_id: 2},
              %{session_id: "different-session", conversation_id: 1}
            ] do
          assert {:ok, _} =
                   Adapter.stream_turn(config, Map.merge(request, identity), fn _ -> :ok end)
        end

        assert_receive {:cache_opts, first}
        assert_receive {:cache_opts, repeated}
        assert_receive {:cache_opts, other_branch}
        assert_receive {:cache_opts, other_session}
        key = (first[:provider_options] || [])[key_name]
        assert is_binary(key) and String.starts_with?(key, "h-v1-")
        assert byte_size(key) <= 64
        refute key =~ "local-session"
        assert repeated[:provider_options][key_name] == key
        refute other_branch[:provider_options][key_name] == key
        refute other_session[:provider_options][key_name] == key
        if session_name, do: assert(first[:provider_options][session_name] == key)

        # Operator-provided routing keys are respected, not silently overwritten.
        override = Keyword.put([], key_name, "owner-key")
        config = Map.put(config, :provider_options, override)
        assert {:ok, _} = Adapter.stream_turn(config, request, fn _ -> :ok end)
        assert_receive {:cache_opts, explicit}
        assert explicit[:provider_options][key_name] == "owner-key"

        # A request without trusted worker identity does not acquire a key.
        assert {:ok, _} =
                 Adapter.stream_turn(
                   config |> Map.delete(:provider_options),
                   Map.drop(request, [:session_id, :conversation_id]),
                   fn _ -> :ok end
                 )

        assert_receive {:cache_opts, absent}
        refute Keyword.has_key?(absent[:provider_options] || [], key_name)
      end
    end

    test "OpenAI sends the derived cache key in its Responses request" do
      owner = self()
      ReqLLM.Providers.initialize()

      request =
        Context.build_request([], %{model: "openai:gpt-5.4"})
        |> Map.merge(%{session_id: "private-local-session", conversation_id: 2})

      stream_fn = fn model, context, opts ->
        assert {:ok, wire} = ReqLLM.Providers.OpenAI.attach_stream(model, context, opts, nil)
        body = JSON.decode!(IO.iodata_to_binary(wire.body))
        assert String.starts_with?(body["prompt_cache_key"], "h-v1-")
        assert byte_size(body["prompt_cache_key"]) <= 64
        refute IO.iodata_to_binary(wire.body) =~ "private-local-session"
        send(owner, :openai_cache_key_on_wire)
        {:ok, [StreamEvent.new(:text_delta, "ok")]}
      end

      assert {:ok, _} =
               Adapter.stream_turn(
                 %{credentials_opts: [api_key: "fixture-openai-key"], stream_fn: stream_fn},
                 request,
                 fn _ -> :ok end
               )

      assert_receive :openai_cache_key_on_wire
    end

    test "Codex sends the opaque identity on the wire without revealing the local session id" do
      owner = self()
      local_sid = "private-local-session"

      request =
        Context.build_request([], %{model: "openai_codex:gpt-6.2-sol"})
        |> Map.merge(%{session_id: local_sid, conversation_id: 4})

      stream_fn = fn model, context, opts ->
        assert {:ok, wire} = ReqLLM.Providers.OpenAICodex.attach_stream(model, context, opts, nil)
        body = JSON.decode!(IO.iodata_to_binary(wire.body))
        key = body["prompt_cache_key"]
        assert String.starts_with?(key, "h-v1-")
        assert byte_size(key) <= 64
        assert {"session-id", key} in wire.headers
        refute IO.iodata_to_binary(wire.body) =~ local_sid
        send(owner, :identity_on_wire)
        {:ok, [StreamEvent.new(:text_delta, "ok")]}
      end

      assert {:ok, _} =
               Adapter.stream_turn(
                 %{
                   credentials: %{access_token: "fixture-token", account_id: "fixture-account"},
                   stream_fn: stream_fn
                 },
                 request,
                 fn _ -> :ok end
               )

      assert_receive :identity_on_wire
    end

    test "a quiet OpenAI stream gets a five-minute idle budget and returns a retryable timeout" do
      request = Context.build_request([], %{model: "openai:gpt-5.4"})
      owner = self()

      stream_fn = fn model, ctx, opts ->
        send(owner, {:budgets, opts[:receive_timeout], opts[:max_retries]})
        {:ok, metadata} = MetadataHandle.start_link(fn -> %{} end)

        {:ok,
         %StreamResponse{
           model: model,
           context: ctx,
           metadata_handle: metadata,
           stream:
             Stream.map([:timeout], fn cause ->
               raise %ReqLLM.Error.API.Stream{reason: "Stream failed: :timeout", cause: cause}
             end),
           cancel: fn -> send(owner, :closed) end
         }}
      end

      assert {:error, %{code: "provider_timeout", retryable: true}} =
               Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)

      assert_received {:budgets, 300_000, 0}
      assert_received :closed
    end

    test "reports wrapped HTTP rejections without serializing response headers" do
      request = Context.build_request([], %{model: "openai:gpt-5.4"})

      stream_fn = fn model, ctx, _opts ->
        {:ok, metadata} = MetadataHandle.start_link(fn -> %{} end)

        failure = %ReqLLM.Error.API.Request{
          status: 400,
          provider_code: "string_above_max_length",
          reason: "call_id is too long",
          headers: [{"set-cookie", "fixture-private-cookie"}],
          retryable: false
        }

        {:ok,
         %StreamResponse{
           model: model,
           context: ctx,
           metadata_handle: metadata,
           stream:
             Stream.map([failure], fn cause ->
               raise %ReqLLM.Error.API.Stream{
                 reason: "Stream failed: #{inspect(cause)}",
                 cause: cause
               }
             end),
           cancel: fn -> :ok end
         }}
      end

      assert {:error,
              %{
                code: "string_above_max_length",
                message: "API request failed (400): call_id is too long",
                retryable: false
              }} = Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)
    end

    test "normalizes stream-wrapped Finch and Mint transport timeouts and transient errors as retryable" do
      request = Context.build_request([], %{model: "openai:gpt-5.4"})

      run_stream_cause = fn cause ->
        stream_fn = fn model, ctx, _opts ->
          {:ok, metadata} = MetadataHandle.start_link(fn -> %{} end)

          {:ok,
           %StreamResponse{
             model: model,
             context: ctx,
             metadata_handle: metadata,
             stream:
               Stream.map([cause], fn c ->
                 raise %ReqLLM.Error.API.Stream{
                   reason: "Stream failed: #{inspect(c)}",
                   cause: c
                 }
               end),
             cancel: fn -> :ok end
           }}
        end

        Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)
      end

      connect_timeout = %Finch.TransportError{
        reason: :timeout,
        source: %Mint.TransportError{reason: :timeout},
        phase: :connect
      }

      assert {:error,
              %{
                code: "provider_timeout",
                message: "Timed out connecting to provider",
                retryable: true
              }} = run_stream_cause.(connect_timeout)

      plain_timeout = %Finch.TransportError{
        reason: :timeout,
        source: %Mint.TransportError{reason: :timeout}
      }

      assert {:error,
              %{
                code: "provider_timeout",
                message: "Timed out waiting for the provider stream",
                retryable: true
              }} = run_stream_cause.(plain_timeout)

      assert {:error, %{code: "provider_timeout", retryable: true}} =
               run_stream_cause.({:http_task_failed, plain_timeout})

      for cause <- [
            %Finch.TransportError{reason: :closed, source: %Mint.TransportError{reason: :closed}},
            %Mint.TransportError{reason: :econnrefused},
            %Req.TransportError{reason: :econnreset},
            %Finch.Error{reason: :disconnected}
          ] do
        assert {:error, %{code: "provider_transport_error", message: msg, retryable: true}} =
                 run_stream_cause.(cause)

        refute msg =~ "Stream failed:"
      end

      tls_error = %Finch.TransportError{
        reason: {:tls_alert, {:certificate_expired, ~c"certificate expired"}},
        source: %Mint.TransportError{
          reason: {:tls_alert, {:certificate_expired, ~c"certificate expired"}}
        }
      }

      assert {:error, %{code: "provider_transport_error", retryable: false}} =
               run_stream_cause.(tls_error)

      # Direct transport errors from start_stream are normalized identically.
      direct_fn = fn _model, _ctx, _opts -> {:error, connect_timeout} end

      assert {:error,
              %{
                code: "provider_timeout",
                message: "Timed out connecting to provider",
                retryable: true
              }} = Adapter.stream_turn(%{stream_fn: direct_fn}, request, fn _ -> :ok end)
    end

    test "injects google_vertex provider_options from H.Credentials" do
      test_pid = self()

      request =
        Context.build_request(
          [%{id: 1, kind: "user", data: %{text: "Hi"}}],
          %{model: "google_vertex:gemini-2.5-flash"}
        )

      stream_fn = fn model, _ctx, opts ->
        send(test_pid, {:vertex_opts, opts})

        {:ok,
         [
           StreamEvent.new(:start, %{model: %{id: model.id, provider: model.provider}}),
           StreamEvent.new(:text_delta, "Hi!"),
           StreamEvent.new(:finish, %{finish_reason: :stop})
         ]}
      end

      assert {:ok, %{content: [%{type: "text", text: "Hi!"}], finish_reason: "stop"}} =
               Adapter.stream_turn(
                 %{
                   stream_fn: stream_fn,
                   credentials_opts: [
                     fetcher: fn -> {:ok, "ya29.vertex-tok"} end,
                     cache: false,
                     project_id: "gcp-proj",
                     region: "us-east5"
                   ]
                 },
                 request,
                 fn _ -> :ok end
               )

      assert_receive {:vertex_opts, opts}

      assert opts[:provider_options] == [
               access_token: "ya29.vertex-tok",
               project_id: "gcp-proj",
               region: "us-east5"
             ]
    end

    @tag :tmp_dir
    test "builds a Codex OAuth stream request and preserves reasoning for the next turn", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "providers.json")

      File.write!(
        path,
        JSON.encode!(%{
          version: 1,
          default_model: "openai_codex:gpt-6.1-sol",
          openai_codex: %{
            access_token: "fake-oauth",
            account_id: "account-test",
            expires_at_ms: 1000,
            transport: "websocket"
          }
        })
      )

      File.chmod!(path, 0o600)

      config = %{data_dir: dir, credentials_opts: [env: %{}, now_fn: fn -> 100 end]}
      assert Adapter.default_model(config) == "openai_codex:gpt-6.1-sol"

      models = H.Daemon.list_models(data_dir: dir, provider_config: Map.delete(config, :data_dir))
      assert [%{id: "openai_codex:gpt-6.1-sol"} | _] = models
      assert Enum.all?(models, &(&1.provider == "openai_codex"))

      detail = %ReqLLM.Message.ReasoningDetails{
        provider: :openai_codex,
        format: "openai-responses-v1",
        encrypted?: true,
        signature: "opaque-reasoning-item",
        index: 0,
        provider_data: %{"id" => "rs_demo"}
      }

      stream_fn = fn model, ctx, opts ->
        assert %LLMDB.Model{provider: :openai_codex, id: "gpt-6.1-sol"} = model
        assert opts[:provider_options][:openai_stream_transport] == :websocket
        assert {:ok, wire} = ReqLLM.Providers.OpenAICodex.attach_stream(model, ctx, opts, nil)
        assert wire.host == "chatgpt.com"
        assert wire.path == "/backend-api/codex/responses"
        assert {"authorization", "Bearer fake-oauth"} in wire.headers
        assert {"chatgpt-account-id", "account-test"} in wire.headers

        assert {:ok, websocket} =
                 ReqLLM.Providers.OpenAICodex.attach_websocket_stream(model, ctx, opts)

        assert websocket.url == "wss://chatgpt.com/backend-api/codex/responses"
        assert {"authorization", "Bearer fake-oauth"} in websocket.headers

        assert %{"model" => "gpt-6.1-sol", "store" => false, "stream" => true} =
                 JSON.decode!(IO.iodata_to_binary(wire.body))

        {:ok, handle} =
          MetadataHandle.start_link(fn ->
            %{finish_reason: :stop, reasoning_details: [detail]}
          end)

        {:ok,
         %StreamResponse{
           model: model,
           stream: [StreamChunk.text("Done")],
           metadata_handle: handle,
           context: ctx,
           cancel: fn -> :ok end
         }}
      end

      request =
        Context.build_request([%{id: 1, kind: "user", data: %{text: "Hi"}}], %{
          model: "openai-codex:gpt-6.1-sol",
          thinking: "high"
        })

      assert {:ok,
              %{
                content: [%{text: "Done"}],
                reasoning_details: [%{signature: "opaque-reasoning-item"}]
              }} =
               Adapter.stream_turn(
                 Map.put(config, :stream_fn, stream_fn),
                 request,
                 fn _ -> :ok end
               )
    end

    test "builds Codex Responses Lite requests with OAuth and function tools" do
      for {provider, id} <- [
            {"openai_codex", "gpt-6.2-sol"},
            {"openai-codex", "gpt-6.2-astra"},
            {"openai_codex", "gpt-6.3-astra"}
          ] do
        owner = self()

        request =
          Context.build_request(
            [%{id: 1, kind: "user", data: %{text: "Read a file"}}],
            %{model: "#{provider}:#{id}", system_prompt: "Be brief", thinking: "high"},
            [
              %{
                name: "read",
                description: "Read a file",
                parameters_schema: %{"type" => "object"}
              }
            ]
          )

        config = %{
          credentials: %{access_token: "fixture-oauth", account_id: "fixture-account"},
          stream_fn: fn model, ctx, opts ->
            send(owner, {:codex_request, model, ctx, opts})
            {:ok, [%StreamEvent{type: :text_delta, data: "Done"}]}
          end
        }

        assert {:ok, %{content: [%{text: "Done"}]}} =
                 Adapter.stream_turn(config, request, fn _ -> :ok end)

        assert_receive {:codex_request, %LLMDB.Model{provider: :openai_codex, id: ^id} = model,
                        ctx, opts}

        codex = ReqLLM.Providers.OpenAICodex
        assert {:ok, sse} = codex.attach_stream(model, ctx, opts, nil)
        assert sse.host == "chatgpt.com"
        assert sse.path == "/backend-api/codex/responses"
        assert {:ok, websocket} = codex.attach_websocket_stream(model, ctx, opts)
        assert websocket.url == "wss://chatgpt.com/backend-api/codex/responses"

        for headers <- [sse.headers, websocket.headers] do
          assert {"authorization", "Bearer fixture-oauth"} in headers
          assert {"chatgpt-account-id", "fixture-account"} in headers
          assert {"x-openai-internal-codex-responses-lite", "true"} in headers
        end

        sse_body = JSON.decode!(IO.iodata_to_binary(sse.body))
        assert [websocket_message] = websocket.initial_messages
        assert JSON.decode!(websocket_message) == Map.put(sse_body, "type", "response.create")

        assert sse_body["model"] == id
        assert sse_body["store"] == false
        assert sse_body["stream"] == true
        assert sse_body["parallel_tool_calls"] == false
        assert sse_body["reasoning"] == %{"effort" => "high", "context" => "all_turns"}

        assert [
                 %{
                   "type" => "additional_tools",
                   "role" => "developer",
                   "tools" => [%{"type" => "function", "name" => "read"}]
                 },
                 %{
                   "type" => "message",
                   "role" => "developer",
                   "content" => [%{"type" => "input_text", "text" => "Be brief"}]
                 },
                 %{
                   "role" => "user",
                   "content" => [%{"type" => "input_text", "text" => "Read a file"}]
                 }
               ] = sse_body["input"]

        refute Map.has_key?(sse_body, "tools")
        refute Map.has_key?(sse_body, "instructions")
      end
    end

    test "Google and Vertex keep implicit caching independent of conversation identity" do
      for {model, provider, credentials, cache_name} <- [
            {"google:gemini-4-neon", ReqLLM.Providers.Google, [api_key: "fixture-google-key"],
             "cachedContents/fixture-cache"},
            {"google_vertex:gemini-4-neon", ReqLLM.Providers.GoogleVertex,
             [
               access_token: "fixture-vertex-token",
               project_id: "test-project",
               region: "us-east5"
             ], "projects/test-project/locations/us-east5/cachedContents/fixture-cache"}
          ] do
        request =
          Context.build_request([], %{model: model})
          |> Map.merge(%{session_id: "private-session", conversation_id: 2})

        owner = self()

        stream_fn = fn resolved_model, context, opts ->
          assert opts[:max_retries] == 0
          assert {:ok, wire} = provider.attach_stream(resolved_model, context, opts, nil)
          send(owner, {:google_wire, JSON.decode!(IO.iodata_to_binary(wire.body))})
          {:ok, [StreamEvent.new(:text_delta, "ok")]}
        end

        config = %{stream_fn: stream_fn, credentials_opts: credentials}
        assert {:ok, _} = Adapter.stream_turn(config, request, fn _ -> :ok end)
        assert_receive {:google_wire, body}
        refute Map.has_key?(body, "cachedContent")
        refute Map.has_key?(body, "cacheControl")
        refute Map.has_key?(body, "prompt_cache_key")
        refute JSON.encode!(body) =~ "private-session"

        # An explicit cached-content resource is a separately created provider
        # object, not a routing key derived from our session identity.
        explicit = Map.put(config, :provider_options, cached_content: cache_name)
        assert {:ok, _} = Adapter.stream_turn(explicit, request, fn _ -> :ok end)
        assert_receive {:google_wire, cached_body}
        assert cached_body["cachedContent"] == cache_name
      end
    end

    test "explicit Google cache policy is forwarded without generating a synthetic identity" do
      request =
        Context.build_request([], %{model: "google:gemini-4-neon"})
        |> Map.merge(%{session_id: "private-session", conversation_id: 2})

      owner = self()

      stream_fn = fn model, context, opts ->
        assert {:ok, wire} = ReqLLM.Providers.Google.attach_stream(model, context, opts, nil)
        send(owner, {:cache_policy_body, JSON.decode!(IO.iodata_to_binary(wire.body))})
        {:ok, [StreamEvent.new(:text_delta, "ok")]}
      end

      config = %{
        stream_fn: stream_fn,
        credentials_opts: [api_key: "fixture-google-key"],
        provider_options: [google_cache_control: %{mode: "OFF"}]
      }

      assert {:ok, _} = Adapter.stream_turn(config, request, fn _ -> :ok end)
      assert_receive {:cache_policy_body, body}
      assert body["cacheControl"] == %{"mode" => "OFF"}
      refute Map.has_key?(body, "cachedContent")
      refute JSON.encode!(body) =~ "private-session"
    end

    test "builds Gemini 4 Neon Developer API requests with xhigh thinking and synchronous output cap" do
      for {thinking, expected_level} <- [{"high", "high"}, {"xhigh", "xhigh"}] do
        owner = self()

        request =
          Context.build_request(
            [%{id: 1, kind: "user", data: %{text: "Hi"}}],
            %{model: "google:gemini-4-neon", thinking: thinking},
            [
              %{
                name: "read",
                description: "Read",
                parameters_schema: %{
                  "type" => "object",
                  "properties" => %{"path" => %{"type" => "string"}}
                }
              }
            ]
          )

        stream_fn = fn model, ctx, opts ->
          send(owner, {:google_request, model, ctx, opts})

          {:ok,
           [
             StreamEvent.new(:text_delta, "Done"),
             StreamEvent.new(:finish, %{finish_reason: :stop})
           ]}
        end

        assert {:ok, %{content: [%{text: "Done"}]}} =
                 Adapter.stream_turn(
                   %{stream_fn: stream_fn, credentials_opts: [api_key: "fixture-google-key"]},
                   request,
                   fn _ -> :ok end
                 )

        assert_receive {:google_request,
                        %LLMDB.Model{
                          provider: :google,
                          id: "gemini-4-neon",
                          limits: %{context: 1_048_576, output: 65_536}
                        } = model, ctx, opts}

        assert {:ok, wire} = ReqLLM.Providers.Google.attach_stream(model, ctx, opts, nil)
        assert wire.host == "generativelanguage.googleapis.com"
        assert wire.path == "/v1beta/models/gemini-4-neon:streamGenerateContent"
        assert wire.query == "alt=sse"
        headers = Map.new(wire.headers, fn {k, v} -> {String.downcase(k), v} end)
        assert headers["x-goog-api-key"] == "fixture-google-key"

        assert %{
                 "contents" => [%{"role" => "user", "parts" => [%{"text" => "Hi"}]}],
                 "tools" => [%{"functionDeclarations" => [%{"name" => "read"}]}],
                 "generationConfig" => %{
                   "maxOutputTokens" => 65_536,
                   "thinkingConfig" => %{"thinkingLevel" => ^expected_level}
                 }
               } = JSON.decode!(IO.iodata_to_binary(wire.body))

        assert {:ok, cost} =
                 ReqLLM.Usage.Cost.breakdown(
                   %{input_tokens: 1_000_000, output_tokens: 1_000_000},
                   model
                 )

        assert cost.total_cost == 18.0
      end
    end

    test "builds Gemini 4 requests against both Vertex endpoints, never AI Studio" do
      for id <- ~w(gemini-4-neon gemini-4-hydrogen gemini-4-argon gemini-4-carbon),
          mode <- [:adc, :key] do
        thinking = if id in ~w(gemini-4-neon gemini-4-hydrogen), do: "xhigh", else: "high"

        request =
          Context.build_request(
            [%{id: 1, kind: "user", data: %{text: "Hi"}}],
            %{model: "google-vertex:" <> id, thinking: thinking},
            [
              %{
                name: "read",
                description: "Read",
                parameters_schema: %{
                  "type" => "object",
                  "properties" => %{"path" => %{"type" => "string"}}
                }
              }
            ]
          )

        {assembler, credentials_opts, host, path, auth} =
          case mode do
            :adc ->
              {ReqLLM.Providers.GoogleVertex,
               [
                 access_token: "test-adc-token",
                 project_id: "test-project",
                 region: "us-east5",
                 env: %{}
               ], "us-east5-aiplatform.googleapis.com",
               "/v1/projects/test-project/locations/us-east5/publishers/google/models/",
               {"authorization", "Bearer test-adc-token"}}

            :key ->
              {H.Provider.VertexExpress, [env: %{"GOOGLE_VERTEX_API_KEY" => "test-vertex-key"}],
               "aiplatform.googleapis.com", "/v1/publishers/google/models/",
               {"x-goog-api-key", "test-vertex-key"}}
          end

        stream_fn = fn model, ctx, opts ->
          assert %LLMDB.Model{provider: :google_vertex, id: ^id, limits: %{output: 65536}} = model
          assert {:ok, wire} = assembler.attach_stream(model, ctx, opts, nil)
          assert wire.host == host
          assert wire.path == path <> id <> ":streamGenerateContent"
          headers = Map.new(wire.headers, fn {k, v} -> {String.downcase(k), v} end)
          assert Map.get(headers, elem(auth, 0)) == elem(auth, 1)

          if mode == :key do
            refute Map.has_key?(headers, "authorization")
            assert wire.query == "alt=sse"
          end

          assert %{
                   "contents" => [%{"role" => "user", "parts" => [%{"text" => "Hi"}]}],
                   "tools" => [%{"functionDeclarations" => [%{"name" => "read"}]}],
                   "generationConfig" => %{
                     "maxOutputTokens" => 65536,
                     "thinkingConfig" => %{"thinkingLevel" => ^thinking}
                   }
                 } = JSON.decode!(IO.iodata_to_binary(wire.body))

          {:ok,
           [
             StreamEvent.new(:text_delta, "Done"),
             StreamEvent.new(:finish, %{finish_reason: :stop})
           ]}
        end

        assert {:ok, %{content: [%{text: "Done"}]}} =
                 Adapter.stream_turn(
                   %{stream_fn: stream_fn, credentials_opts: credentials_opts},
                   request,
                   fn _ -> :ok end
                 )
      end
    end

    test "handles cancelled streams and closes StreamResponse" do
      test_pid = self()
      closed_ref = make_ref()

      request = %{
        model: %{provider: :openai, id: "gpt-4o-mini"},
        messages: [%{role: "user", content: [%{type: "text", text: "Cancel me"}]}],
        tools: []
      }

      stream_fn = fn model, ctx, _opts ->
        {:ok, metadata_handle} =
          MetadataHandle.start_link(fn ->
            %{finish_reason: :cancelled, usage: %{input_tokens: 5, output_tokens: 2}}
          end)

        {:ok,
         %StreamResponse{
           stream: [StreamChunk.text("Half")],
           metadata_handle: metadata_handle,
           cancel: fn ->
             send(test_pid, {:closed, closed_ref})
             :ok
           end,
           model: model,
           context: ctx
         }}
      end

      assert {:cancelled, %{partial_content: [%{type: "text", text: "Half"}], usage: usage}} =
               Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)

      assert usage.input_tokens == 5
      assert_receive {:closed, ^closed_ref}
    end

    test "normalizes and redacts errors and closes StreamResponse" do
      test_pid = self()
      closed_ref = make_ref()

      request = %{
        model: %{provider: :anthropic, id: "claude-sonnet-4-5"},
        messages: [%{role: "user", content: [%{type: "text", text: "Fail"}]}],
        tools: []
      }

      stream_fn = fn model, ctx, _opts ->
        {:ok, metadata_handle} =
          MetadataHandle.start_link(fn ->
            %{
              error:
                ReqLLM.Error.API.Request.exception(
                  status: 429,
                  reason: "Rate limit for Bearer secret-tok-999",
                  retryable: true
                )
            }
          end)

        {:ok,
         %StreamResponse{
           stream: [],
           metadata_handle: metadata_handle,
           cancel: fn ->
             send(test_pid, {:closed, closed_ref})
             :ok
           end,
           model: model,
           context: ctx
         }}
      end

      assert {:error, %{code: "http_429", message: msg, retryable: true}} =
               Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)

      refute msg =~ "secret-tok-999"
      assert msg =~ "[REDACTED]"
      assert_receive {:closed, ^closed_ref}
    end

    test "explains HTTP 429 spending limits and preserves Retry-After without credentials" do
      request = %{model: %{provider: :google, id: "gemini-2.5-flash"}, messages: [], tools: []}

      date =
        Calendar.strftime(
          DateTime.add(DateTime.utc_now(), 120, :second),
          "%a, %d %b %Y %H:%M:%S GMT"
        )

      for {header, expected} <- [{"15", 15_000}, {date, :date}, {"invalid", nil}] do
        stream_fn = fn _, _, _ ->
          {:error,
           ReqLLM.Error.API.Request.exception(
             status: 429,
             provider_code: "RESOURCE_EXHAUSTED",
             reason: "Monthly spending cap reached for Bearer private-key",
             headers: [{"retry-after", header}],
             retryable: false
           )}
        end

        assert {:error, error} =
                 Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)

        assert error.code == "RESOURCE_EXHAUSTED"
        assert error.retryable
        assert error.message =~ "HTTP 429"
        assert error.message =~ "Monthly spending cap"
        assert error.message =~ "retries cannot remove the restriction"
        refute error.message =~ "private-key"

        if expected == :date do
          assert error.retry_after_ms in 118_000..120_000
        else
          assert error[:retry_after_ms] == expected
        end
      end
    end

    test "closes StreamResponse when worker exits mid-stream on abort" do
      test_pid = self()
      closed_ref = make_ref()
      gate_ref = make_ref()

      request = %{
        model: %{provider: :openai, id: "gpt-4o-mini"},
        messages: [%{role: "user", content: [%{type: "text", text: "Kill mid-stream"}]}],
        tools: []
      }

      stream_fn = fn model, ctx, _opts ->
        {:ok, metadata_handle} = MetadataHandle.start_link(fn -> %{} end)

        gated_stream =
          Stream.resource(
            fn -> :start end,
            fn
              :start ->
                {[StreamChunk.text("chunk1")], :gate}

              :gate ->
                send(test_pid, {:stream_gated, gate_ref})

                receive do
                  :never -> {:halt, :done}
                end
            end,
            fn _ -> :ok end
          )

        {:ok,
         %StreamResponse{
           stream: gated_stream,
           metadata_handle: metadata_handle,
           cancel: fn ->
             send(test_pid, {:closed_on_kill, closed_ref})
             :ok
           end,
           model: model,
           context: ctx
         }}
      end

      {worker_pid, monitor_ref} =
        spawn_monitor(fn ->
          Adapter.stream_turn(%{stream_fn: stream_fn}, request, fn _ -> :ok end)
        end)

      assert_receive {:stream_gated, ^gate_ref}, 1_000
      # Untrappable :kill still closes StreamResponse via monitor watcher
      Process.exit(worker_pid, :kill)
      assert_receive {:DOWN, ^monitor_ref, :process, ^worker_pid, :killed}, 1_000
      assert_receive {:closed_on_kill, ^closed_ref}, 1_000
    end

    test "rejects empty content_filter and empty stop responses instead of returning silent empty turns" do
      request =
        Context.build_request(
          [%{id: 1, kind: "user", data: %{text: "Inspect env"}}],
          %{model: "google:gemini-4-carbon"}
        )

      # 1. Google Vertex PROHIBITED_CONTENT / content_filter with 0 output tokens -> non-retryable error
      filter_stream_fn = fn model, ctx, _opts ->
        {:ok, metadata_handle} =
          MetadataHandle.start_link(fn ->
            %{
              finish_reason: :content_filter,
              usage: %{input_tokens: 100, output_tokens: 0, total_tokens: 100}
            }
          end)

        {:ok,
         %StreamResponse{
           stream: [
             StreamChunk.meta(%{
               finish_reason: "content_filter",
               finish_reason_raw: "PROHIBITED_CONTENT",
               finish_message: "The model output could not be generated.",
               terminal?: true
             })
           ],
           metadata_handle: metadata_handle,
           cancel: fn -> :ok end,
           model: model,
           context: ctx
         }}
      end

      assert {:error,
              %{
                code: "content_filter",
                message: "PROHIBITED_CONTENT: The model output could not be generated.",
                retryable: false
              }} =
               Adapter.stream_turn(
                 %{stream_fn: filter_stream_fn, credentials_opts: [api_key: "fixture-key"]},
                 request,
                 fn _ -> :ok end
               )

      # 2. Spurious empty stop (0 output tokens, no text, no tool_calls) -> retryable empty_response!
      empty_stop_fn = fn model, ctx, _opts ->
        {:ok, metadata_handle} =
          MetadataHandle.start_link(fn ->
            %{
              finish_reason: :stop,
              usage: %{input_tokens: 100, output_tokens: 0, total_tokens: 100}
            }
          end)

        {:ok,
         %StreamResponse{
           stream: [StreamChunk.thinking("internal thought only")],
           metadata_handle: metadata_handle,
           cancel: fn -> :ok end,
           model: model,
           context: ctx
         }}
      end

      assert {:error,
              %{
                code: "empty_response",
                message: "Provider returned an empty response with no text or tool calls",
                retryable: true
              }} =
               Adapter.stream_turn(
                 %{stream_fn: empty_stop_fn, credentials_opts: [api_key: "fixture-key"]},
                 request,
                 fn _ -> :ok end
               )

      # 3. Partial text cut off mid-stream by content_filter still preserves the partial text
      partial_filter_fn = fn model, ctx, _opts ->
        {:ok, metadata_handle} =
          MetadataHandle.start_link(fn ->
            %{
              finish_reason: :content_filter,
              provider_meta: %{finish_reason_raw: "SAFETY"},
              usage: %{input_tokens: 100, output_tokens: 5}
            }
          end)

        {:ok,
         %StreamResponse{
           stream: [StreamChunk.text("Visible prefix before filter")],
           metadata_handle: metadata_handle,
           cancel: fn -> :ok end,
           model: model,
           context: ctx
         }}
      end

      assert {:ok,
              %{
                content: [%{type: "text", text: "Visible prefix before filter"}],
                finish_reason: "content_filter"
              }} =
               Adapter.stream_turn(
                 %{stream_fn: partial_filter_fn, credentials_opts: [api_key: "fixture-key"]},
                 request,
                 fn _ -> :ok end
               )
    end
  end

  describe "resolve_model/1" do
    test "resolves models from the current offline catalog" do
      for provider <- [:google, :google_vertex] do
        assert {:ok,
                %LLMDB.Model{
                  provider: ^provider,
                  id: "gemini-helium",
                  limits: %{context: 1_048_576, output: 65_536}
                }} = Catalog.resolve_model("#{provider}:gemini-helium")
      end

      assert {:ok, %LLMDB.Model{provider: :openai, id: "gpt-6.3-astra"}} =
               Catalog.resolve_model("openai:gpt-6.3-astra")
    end
  end

  describe "list_models/1" do
    test "returns curated JSON-serializable catalog maps from LLMDB" do
      models = Adapter.list_models(%{provider: :anthropic})

      assert models != []
      assert length(models) <= 10
      first = hd(models)

      assert Map.keys(first) |> Enum.sort() == [
               :context_window,
               :id,
               :max_output_tokens,
               :name,
               :price_per_million_tokens,
               :provider,
               :supports_images,
               :supports_reasoning,
               :supports_tools
             ]

      assert first.id == "anthropic:claude-sonnet-5-5"
      assert first.provider == "anthropic"
      assert first.supports_tools == true
      assert first.supports_reasoning == true
      assert %{input: input, output: output} = first.price_per_million_tokens
      assert input >= 0 and output >= 0
      assert is_binary(JSON.encode!(models))
    end

    test "projects known stock token prices including free rates, but excludes sentinel values" do
      models = [
        %LLMDB.Model{id: "free", provider: :openrouter, cost: %{input: 0, output: 0}},
        %LLMDB.Model{id: "unknown", provider: :openrouter, cost: %{input: -1, output: -1}},
        %LLMDB.Model{id: "unpriced", provider: :openrouter}
      ]

      assert [free, unknown, unpriced] = Adapter.list_models(%{models: models})
      assert free.price_per_million_tokens == %{input: 0, output: 0}
      refute Map.has_key?(unknown, :price_per_million_tokens)
      refute Map.has_key?(unpriced, :price_per_million_tokens)
      assert JSON.decode!(JSON.encode!([free, unknown, unpriced])) |> length() == 3
    end

    test "lists bundled GPT-6.2 Codex models with Codex limits and capabilities" do
      assert [
               %{id: "openai_codex:gpt-6.1-sol"},
               %{
                 id: "openai_codex:gpt-6.2-sol",
                 provider: "openai_codex",
                 context_window: 500_000,
                 max_output_tokens: 128_000,
                 supports_tools: true,
                 supports_reasoning: true
               },
               %{
                 id: "openai_codex:gpt-6.2-astra",
                 provider: "openai_codex",
                 context_window: 272_000,
                 max_output_tokens: 128_000,
                 supports_tools: true,
                 supports_reasoning: true
               }
               | _
             ] = Adapter.list_models(%{provider: "openai-codex", credentials_opts: [env: %{}]})
    end

    test "lists all four Gemini 4 models for Google and Vertex with synchronous output caps" do
      for {provider, prefix} <- [{"google", "google"}, {"google-vertex", "google_vertex"}] do
        models = Adapter.list_models(%{provider: provider})

        assert Enum.map(Enum.take(models, 4), & &1.id) ==
                 Enum.map(
                   ~w(gemini-4-neon gemini-4-hydrogen gemini-4-carbon gemini-4-argon),
                   &"#{prefix}:#{&1}"
                 )

        assert Enum.all?(
                 Enum.take(models, 4),
                 &(&1.context_window == 1_048_576 and &1.max_output_tokens == 65_536 and
                     &1.supports_tools and &1.supports_reasoning)
               )
      end

      assert Adapter.context_window("google:gemini-4-neon") == 1_048_576
    end

    test "lists Auto once alongside other OpenRouter models without changing the default" do
      opts = [env: %{"OPENROUTER_API_KEY" => "fixture-key"}]
      models = Adapter.list_models(%{credentials_opts: opts})
      auto = Enum.filter(models, &(&1.id == "openrouter:openrouter/auto"))

      assert [model] = auto
      assert model.provider == "openrouter"
      assert model.name == "OpenRouter Auto"
      assert model.supports_tools
      assert model.context_window == nil
      assert model.max_output_tokens == nil
      refute Map.has_key?(model, :price_per_million_tokens)
      assert Enum.any?(models, &(&1.provider == "openrouter" and &1.id != model.id))
      assert hd(models).id == Adapter.default_model(%{credentials_opts: opts})
      refute Adapter.default_model(%{credentials_opts: opts}) == model.id
      assert Adapter.default_model(%{default_model: model.id, credentials_opts: opts}) == model.id

      assert Adapter.default_model(%{
               models: [%LLMDB.Model{id: "openrouter/auto", provider: :openrouter}]
             }) == model.id

      assert Adapter.context_window(model.id) == nil
      assert {:ok, resolved} = H.Provider.ReqLLM.Catalog.resolve_model(model.id)
      assert resolved.id == "openrouter/auto"
      assert resolved.provider_model_id == "openrouter/auto"
      assert resolved.cost == nil
      assert resolved.pricing == nil
      assert resolved.limits == nil
      assert resolved.execution.text.wire_protocol == "openai_chat"

      assert [^model] =
               Adapter.list_models(%{provider: "openrouter"})
               |> Enum.filter(&(&1.id == model.id))
    end

    test "filters model list to configured providers and selects default_model/1" do
      models =
        Adapter.list_models(%{
          credentials_opts: [env: %{"OPENAI_API_KEY" => "sk-test-openai"}]
        })

      assert Enum.all?(models, &(&1.provider == "openai"))
      assert hd(models).id == "openai:gpt-5.4"

      assert Adapter.default_model(%{
               credentials_opts: [env: %{"OPENAI_API_KEY" => "sk-test-openai"}]
             }) == "openai:gpt-5.4"
    end
  end
end
