defmodule H.CredentialsTest do
  use ExUnit.Case, async: true

  alias H.Credentials
  alias H.Credentials.{CacheEntry, Redacted}

  describe "resolve/2" do
    test "resolves google_vertex with explicit access_token and default global region" do
      assert {:ok, creds} =
               Credentials.resolve(:google_vertex,
                 access_token: "Bearer ya29.test-token",
                 env: %{"GOOGLE_CLOUD_PROJECT" => "my-gcp-project"}
               )

      assert creds == %{
               access_token: "ya29.test-token",
               project_id: "my-gcp-project",
               region: "global"
             }
    end

    test "resolves google_vertex from string provider name and GOOGLE_CLOUD_REGION" do
      fetcher = fn -> {:ok, ~s({"access_token": "tok-json-1", "expires_in": 1800})} end

      assert {:ok, creds} =
               Credentials.resolve("google_vertex",
                 fetcher: fetcher,
                 cache: false,
                 env: %{
                   "GOOGLE_CLOUD_PROJECT" => "proj-1",
                   "GOOGLE_CLOUD_REGION" => "us-central1"
                 }
               )

      assert creds == %{
               access_token: "tok-json-1",
               project_id: "proj-1",
               region: "us-central1"
             }
    end

    test "caches google_vertex tokens with TTL margin and refreshes when expired" do
      clock = start_supervised!({Agent, fn -> 1_000_000 end})
      calls = start_supervised!({Agent, fn -> 0 end}, id: :fetch_counter)

      cache =
        start_supervised!(
          {Credentials,
           ttl_margin_ms: 60_000,
           default_ttl_ms: 300_000,
           now_fn: fn -> Agent.get(clock, & &1) end}
        )

      fetcher = fn ->
        n = Agent.get_and_update(calls, fn count -> {count + 1, count + 1} end)
        {:ok, %{access_token: "tok-#{n}", expires_in: 120}}
      end

      opts = [
        cache: cache,
        fetcher: fetcher,
        project_id: "proj-cache",
        region: "global"
      ]

      # Initial fetch at t = 1_000_000 (expires_at = 1_120_000, valid until 1_060_000)
      assert {:ok, %{access_token: "tok-1"}} = Credentials.resolve(:google_vertex, opts)
      assert Agent.get(calls, & &1) == 1

      # Within TTL margin (t = 1_050_000): served from cache
      Agent.update(clock, fn _ -> 1_050_000 end)
      assert {:ok, %{access_token: "tok-1"}} = Credentials.resolve(:google_vertex, opts)
      assert Agent.get(calls, & &1) == 1

      # Inside TTL safety margin (t = 1_060_000): refreshed
      Agent.update(clock, fn _ -> 1_060_000 end)
      assert {:ok, %{access_token: "tok-2"}} = Credentials.resolve(:google_vertex, opts)
      assert Agent.get(calls, & &1) == 2

      # Clearing cache forces a fresh fetch
      assert :ok = Credentials.clear_cache(cache)
      assert {:ok, %{access_token: "tok-3"}} = Credentials.resolve(:google_vertex, opts)
      assert Agent.get(calls, & &1) == 3
    end

    test "returns missing env error when GOOGLE_CLOUD_PROJECT is absent" do
      assert {:error, {:missing_env, "GOOGLE_CLOUD_PROJECT"}} =
               Credentials.resolve(:google_vertex,
                 access_token: "tok-ignored",
                 env: %{}
               )
    end

    test "sanitizes secrets from fetcher errors" do
      fetcher = fn ->
        {:error, "helper failed with Bearer secret-abc-123 and access_token=tok-xyz"}
      end

      assert {:error, reason} =
               Credentials.resolve(:google_vertex,
                 fetcher: fetcher,
                 cache: false,
                 project_id: "proj-1"
               )

      refute reason =~ "secret-abc-123"
      refute reason =~ "tok-xyz"
      assert reason =~ "[REDACTED]"
    end

    test "resolves a valid H-owned Codex token and rejects it after expiration" do
      settings = %{
        "openai_codex" => %{
          "access_token" => "stored-token",
          "account_id" => "stored-account",
          "expires_at_ms" => 200
        }
      }

      opts = [settings: settings, env: %{"OPENAI_API_KEY" => "ordinary-api-key"}]

      assert {:ok, %{access_token: "stored-token", account_id: "stored-account"}} =
               Credentials.resolve("openai-codex", opts ++ [now_fn: fn -> 199 end])

      refute Credentials.configured?(:openai_codex, opts ++ [now_fn: fn -> 200 end])

      assert {:error,
              "No valid Codex OAuth token. Set OPENAI_CODEX_ACCESS_TOKEN or update H providers.json."} =
               Credentials.resolve(:openai_codex, opts ++ [now_fn: fn -> 200 end])

      assert {:ok, %{access_token: "override", account_id: nil}} =
               Credentials.resolve(:openai_codex, opts ++ [access_token: "Bearer override"])
    end

    test "resolves scoped Vertex ADC using H settings and explicit overrides" do
      settings = %{"google_vertex" => %{"project_id" => "h-project", "location" => "global"}}

      fetcher = fn opts ->
        assert opts[:credentials_path] == "/fixture/adc.json"
        {:ok, "fake-adc-token"}
      end

      opts = [
        settings: settings,
        env: %{"GOOGLE_APPLICATION_CREDENTIALS" => "/fixture/adc.json"},
        fetcher: fetcher,
        cache: false
      ]

      assert Credentials.configured?(:google_vertex, opts)

      assert {:ok, %{project_id: "h-project", access_token: "fake-adc-token", region: "global"}} =
               Credentials.resolve(:google_vertex, opts)

      assert {:ok, %{project_id: "explicit", access_token: "fake-adc-token", region: "us-east5"}} =
               Credentials.resolve(
                 "google-vertex",
                 opts ++ [project_id: "explicit", region: "us-east5"]
               )
    end

    test "rejects a malformed Vertex location before fetching a token" do
      assert {:error, :invalid_vertex_location} =
               Credentials.resolve(:google_vertex,
                 env: %{},
                 project_id: "test-project",
                 region: "wrong.example.test/",
                 fetcher: fn -> flunk("unexpected ADC request") end
               )
    end

    test "uses Vertex API keys without requiring an ADC project" do
      opts = [settings: %{"google_vertex" => %{"api_key" => "stored-key"}}, env: %{}]
      assert Credentials.configured?(:google_vertex, opts)
      assert {:ok, %{api_key: "stored-key"}} = Credentials.resolve(:google_vertex, opts)

      assert {:ok, %{api_key: "cloud-key"}} =
               Credentials.resolve(
                 :google_vertex,
                 Keyword.put(opts, :env, %{"GOOGLE_CLOUD_API_KEY" => "cloud-key"})
               )

      assert {:ok, %{api_key: "vertex-key"}} =
               Credentials.resolve(
                 :google_vertex,
                 Keyword.put(opts, :env, %{
                   "GOOGLE_VERTEX_API_KEY" => "vertex-key",
                   "GOOGLE_CLOUD_API_KEY" => "cloud-key"
                 })
               )

      assert {:ok, %{access_token: "adc", project_id: "test-project", region: "global"}} =
               Credentials.resolve(
                 :google_vertex,
                 opts ++ [access_token: "adc", project_id: "test-project"]
               )

      refute Credentials.configured?(:google_vertex,
               env: %{"GOOGLE_API_KEY" => "developer-api-key"}
             )
    end

    test "resolves API key providers from env map" do
      env = %{
        "ANTHROPIC_API_KEY" => "sk-ant-1",
        "OPENAI_API_KEY" => "sk-openai-1",
        "OPENROUTER_API_KEY" => "sk-or-1",
        "DEEPSEEK_API_KEY" => "sk-ds-1",
        "GOOGLE_API_KEY" => "AIza-1"
      }

      assert {:ok, %{api_key: "sk-ant-1"}} = Credentials.resolve("anthropic", env: env)
      assert {:ok, %{api_key: "sk-openai-1"}} = Credentials.resolve("openai", env: env)
      assert {:ok, %{api_key: "sk-or-1"}} = Credentials.resolve("openrouter", env: env)
      assert {:ok, %{api_key: "sk-ds-1"}} = Credentials.resolve("deepseek", env: env)
      assert {:ok, %{api_key: "AIza-1"}} = Credentials.resolve("google", env: env)

      assert {:error, {:missing_env, "ANTHROPIC_API_KEY"}} =
               Credentials.resolve("anthropic", env: %{})
    end

    test "returns auth_mode :none for local ollama" do
      assert {:ok, %{auth_mode: :none}} = Credentials.resolve("ollama", env: %{})
      assert {:ok, %{auth_mode: :none}} = Credentials.resolve(:ollama, env: %{})
    end

    test "rejects unknown provider without creating atoms" do
      assert {:error, {:unsupported_provider, "never_seen_provider_xyz"}} =
               Credentials.resolve("never_seen_provider_xyz")
    end

    test "configured_providers/1 returns only providers with credentials in priority order" do
      env = %{
        "OPENAI_API_KEY" => "sk-openai-1",
        "DEEPSEEK_API_KEY" => "sk-ds-1"
      }

      assert Credentials.configured_providers(env: env) == [:openai, :deepseek]
      assert Credentials.configured?(:openai, env: env)
      refute Credentials.configured?(:anthropic, env: env)
    end
  end

  describe "sanitize/1" do
    test "redacts sensitive map keys, bearer tokens, and known key prefixes" do
      dirty = %{
        access_token: "ya29.secret-value-1234",
        api_key: "sk-proj-secret123456",
        nested: %{"token" => "tok-999", ok: "keep-me"},
        message: "Auth header Bearer my.jwt.token failed with sk-ant-abcdef123456"
      }

      clean = Credentials.sanitize(dirty)

      assert clean.access_token == "[REDACTED]"
      assert clean.api_key == "[REDACTED]"
      assert clean.nested["token"] == "[REDACTED]"
      assert clean.nested.ok == "keep-me"
      refute clean.message =~ "my.jwt.token"
      refute clean.message =~ "sk-ant-abcdef123456"
      assert clean.message =~ "[REDACTED]"
    end

    test "redacts OAuth fields and Vertex key headers" do
      assert Credentials.sanitize(%{
               "access" => "access-fixture",
               "refreshToken" => "refresh-fixture"
             }) ==
               %{"access" => "[REDACTED]", "refreshToken" => "[REDACTED]"}

      assert Credentials.sanitize([{"x-goog-api-key", "vertex-fixture"}]) ==
               [{"x-goog-api-key", "[REDACTED]"}]
    end

    test "Inspect for Redacted and CacheEntry hides secret values" do
      redacted = %Redacted{value: "super-secret-key"}
      entry = %CacheEntry{token: "ya29.super-secret-token", expires_at: 999_999}

      refute inspect(redacted) =~ "super-secret-key"
      refute inspect(entry) =~ "ya29.super-secret-token"
      assert inspect(entry) =~ "[REDACTED]"
    end
  end

  describe "async single-flight cache, clear_cache fencing, timeouts, crashes, and GenServer.stop" do
    test "deduplicates concurrent cache-miss callers, fences clear_cache mid-flight, and redacts status" do
      gate = make_ref()
      parent = self()
      calls = :atomics.new(1, [])

      cache = start_supervised!({Credentials, name: nil})

      fetcher = fn ->
        :atomics.add(calls, 1, 1)
        send(parent, {:fetcher_entered, self()})

        receive do
          {:release, ^gate, result} -> result
        end
      end

      opts = [cache: cache, project_id: "proj-1", region: "us-central1", fetcher: fetcher]

      tasks =
        for _ <- 1..5 do
          Task.async(fn -> Credentials.resolve(:google_vertex, opts) end)
        end

      assert_receive {:fetcher_entered, worker_pid}
      refute_receive {:fetcher_entered, _}, 20

      # Clear cache while fetch is in flight: in-flight waiters still get the result,
      # but the cleared generation prevents poisoning the cache for subsequent callers!
      assert :ok = Credentials.clear_cache(cache)
      send(worker_pid, {:release, gate, {:ok, "ya29.secret-single-flight-token"}})

      results = Task.await_many(tasks, 2_000)

      assert Enum.all?(
               results,
               &match?({:ok, %{access_token: "ya29.secret-single-flight-token"}}, &1)
             )

      assert :atomics.get(calls, 1) == 1

      # Because clear_cache bumped generation mid-flight, next call triggers a fresh fetch:
      fast_opts =
        Keyword.put(opts, :fetcher, fn ->
          :atomics.add(calls, 1, 1)
          {:ok, %{access_token: "ya29.second-token", expires_in: 3600}}
        end)

      assert {:ok, %{access_token: "ya29.second-token"}} =
               Credentials.resolve(:google_vertex, fast_opts)

      assert :atomics.get(calls, 1) == 2

      # Cached hit does not invoke fetcher again:
      assert {:ok, %{access_token: "ya29.second-token"}} =
               Credentials.resolve(:google_vertex, fast_opts)

      assert :atomics.get(calls, 1) == 2

      # :sys.get_status redacts cached tokens and log
      status_dump = inspect(:sys.get_status(cache))
      refute status_dump =~ "ya29.second-token"
      refute status_dump =~ "ya29.secret-single-flight-token"

      # GenServer.stop with owned Task.Supervisor shuts down cleanly without crashing caller
      assert :ok = GenServer.stop(cache)
    end

    test "handles worker raise, exit, kill, fetch_timeout, and malformed payloads with secret redaction" do
      cache = start_supervised!({Credentials, name: nil})

      short_cache =
        start_supervised!({Credentials, name: nil, fetch_timeout_ms: 40}, id: :short_cache)

      base = [cache: cache, project_id: "proj-err", region: "global"]

      # Raising fetcher with embedded secret
      assert {:error, {:fetcher_crashed, msg1}} =
               Credentials.resolve(
                 :google_vertex,
                 base ++
                   [
                     cache_key: :k1,
                     fetcher: fn -> raise "failed with Bearer sk-secret-abc123456" end
                   ]
               )

      refute msg1 =~ "sk-secret-abc123456"

      # Abnormally killed worker (no :fetch_done message, reconciled via :DOWN)
      parent = self()

      kill_task =
        Task.async(fn ->
          Credentials.resolve(
            :google_vertex,
            base ++
              [
                cache_key: :k2,
                fetcher: fn ->
                  send(parent, {:kill_me, self()})

                  receive do
                    :never -> :ok
                  end
                end
              ]
          )
        end)

      assert_receive {:kill_me, worker_pid}
      Process.exit(worker_pid, :kill)
      assert {:error, {:fetcher_crashed, _}} = Task.await(kill_task, 2_000)

      # Hung custom fetcher hits coordinator :fetch_timeout
      assert {:error, :credential_fetch_timeout} =
               Credentials.resolve(
                 :google_vertex,
                 cache: short_cache,
                 project_id: "proj-err",
                 region: "global",
                 cache_key: :k3,
                 fetcher: fn ->
                   receive do
                     :never -> :ok
                   end
                 end
               )

      # Malformed fetcher outputs and invalid Vertex / API key inputs
      for {idx, bad_ret, expected} <- [
            {1, :not_a_tuple, {:error, {:invalid_fetcher_result, :not_a_tuple}}},
            {2, {:ok, ""}, {:error, :empty_access_token}},
            {3, {:ok, "Bearer    "}, {:error, :empty_access_token}},
            {4, {:ok, "{not-json"}, {:error, :invalid_token_payload}},
            {5, {:ok, ~s({"wrong":1})}, {:error, :invalid_token_payload}}
          ] do
        assert ^expected =
                 Credentials.resolve(
                   :google_vertex,
                   base ++ [cache_key: {:bad, idx}, fetcher: fn -> bad_ret end]
                 )
      end

      assert {:error, :invalid_vertex_project} =
               Credentials.resolve(:google_vertex,
                 project_id: "../escape",
                 access_token: "tok"
               )

      assert {:error, :empty_access_token} =
               Credentials.resolve(:google_vertex, project_id: "proj-1", access_token: "")

      assert {:error, {:empty_api_key, "openai"}} =
               Credentials.resolve(:openai, api_key: "")
    end
  end
end
