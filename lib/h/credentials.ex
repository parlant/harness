defmodule H.Credentials do
  @moduledoc """
  In-memory credential resolver for LLM providers.

  Credentials are resolved on demand from explicit options, environment
  variables, H provider settings, or the Google Cloud CLI for ADC, and optionally
  cached in memory with a TTL safety margin. Secrets are never persisted to disk
  or included in inspected/sanitized error values.
  """

  use GenServer

  alias H.Credentials.{CacheEntry, Redacted, Sanitizer, Vertex}

  @default_ttl_ms 3_600_000
  @default_ttl_margin_ms 60_000
  @default_fetch_timeout_ms 35_000
  @max_waiters 64

  @provider_priority [
    :openai,
    :openai_codex,
    :anthropic,
    :google_vertex,
    :google,
    :deepseek,
    :openrouter
  ]

  @env_vars %{
    "anthropic" => "ANTHROPIC_API_KEY",
    "openai" => "OPENAI_API_KEY",
    "openrouter" => "OPENROUTER_API_KEY",
    "deepseek" => "DEEPSEEK_API_KEY",
    "google" => "GOOGLE_API_KEY"
  }

  @type vertex_credentials :: %{
          access_token: String.t(),
          project_id: String.t(),
          region: String.t()
        }

  @type api_key_credentials :: %{api_key: String.t()}
  @type anonymous_credentials :: %{auth_mode: :none}
  @type codex_credentials :: %{access_token: String.t(), account_id: String.t() | nil}

  @type credentials ::
          vertex_credentials()
          | api_key_credentials()
          | anonymous_credentials()
          | codex_credentials()

  @doc false
  def api_key_providers, do: Enum.sort(Map.keys(@env_vars))

  @doc false
  def api_key_provider?(provider), do: Map.has_key?(@env_vars, provider)

  @doc """
  Starts an in-memory credential cache process.

  Options:
  - `:name` - Optional registered name (defaults to `nil`)
  - `:ttl_margin_ms` - Safety margin subtracted from token expiration (default `60_000`)
  - `:default_ttl_ms` - Fallback TTL when helper output omits expiration (default `3_600_000`)
  - `:now_fn` - Zero-arity clock function returning monotonic/unix ms (default `&System.system_time(:millisecond)`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {gen_opts, state_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, state_opts, gen_opts)
  end

  @doc "Clears all cached tokens from a running cache process."
  @spec clear_cache(GenServer.server()) :: :ok
  def clear_cache(cache \\ __MODULE__) do
    GenServer.call(cache, :clear)
  end

  @doc """
  Resolves in-memory credentials for `provider`.

  Supported providers:
  - `:google_vertex` / `"google_vertex"` / `"google-vertex"`
  - `:openai_codex` / `"openai-codex"` (OAuth access token)
  - `:anthropic` / `"anthropic"` (`ANTHROPIC_API_KEY`)
  - `:openai` / `"openai"` (`OPENAI_API_KEY`)
  - `:openrouter` / `"openrouter"` (`OPENROUTER_API_KEY`)
  - `:deepseek` / `"deepseek"` (`DEEPSEEK_API_KEY`)
  - `:google` / `"google"` (`GOOGLE_API_KEY`)
  - `:ollama` / `"ollama"` (no key required; returns `%{auth_mode: :none}`)
  """
  @spec resolve(atom() | String.t(), keyword()) :: {:ok, credentials()} | {:error, term()}
  def resolve(provider, opts \\ []) when is_list(opts) do
    case normalize_provider(provider) do
      {:ok, "google_vertex"} ->
        Vertex.resolve(opts, __MODULE__)

      {:ok, "openai_codex"} ->
        case codex_credentials(opts) do
          nil ->
            {:error,
             "No valid Codex OAuth token. Set OPENAI_CODEX_ACCESS_TOKEN or update H providers.json."}

          credentials ->
            {:ok, credentials}
        end

      {:ok, "ollama"} ->
        {:ok, %{auth_mode: :none}}

      {:ok, name} ->
        resolve_env_api_key(name, Map.fetch!(@env_vars, name), opts)

      :error ->
        {:error, {:unsupported_provider, sanitize(to_string(provider))}}
    end
  end

  @doc """
  Returns the list of providers that currently have credentials configured in
  `opts` or the environment, ordered by `@provider_priority`.
  """
  @spec configured_providers(keyword()) :: [atom()]
  def configured_providers(opts \\ []) when is_list(opts) do
    Enum.filter(@provider_priority, &configured?(&1, opts))
  end

  @doc """
  Returns `true` if `provider` has credentials available in `opts` or the
  environment without executing external token helpers.
  """
  @spec configured?(atom() | String.t(), keyword()) :: boolean()
  def configured?(provider, opts \\ []) when is_list(opts) do
    case normalize_provider(provider) do
      {:ok, "google_vertex"} ->
        Vertex.configured?(opts)

      {:ok, "openai_codex"} ->
        not is_nil(codex_credentials(opts))

      {:ok, "ollama"} ->
        true

      {:ok, name} ->
        env_var = Map.fetch!(@env_vars, name)

        is_binary(Vertex.presence(Keyword.get(opts, :api_key))) or
          is_binary(Vertex.presence(Vertex.get_env(env_var, opts)))

      :error ->
        false
    end
  end

  @doc """
  Redacts secret values (`access_token`, `api_key`, `Bearer ...`, etc.) from maps,
  lists, tuples, exceptions, and strings so credentials never leak into logs or errors.
  """
  @spec sanitize(term()) :: term()
  defdelegate sanitize(term), to: Sanitizer

  @doc false
  def run_fetch_worker(%Redacted{
        value: %{
          owner: owner,
          key: key,
          fence: fence,
          gen: gen,
          fetch_spec: fetch_spec,
          now: now,
          default_ttl_ms: default_ttl_ms
        }
      }) do
    Process.flag(:sensitive, true)
    result = Vertex.invoke_fetch_spec(fetch_spec, now, default_ttl_ms)
    send(owner, {:fetch_done, key, fence, gen, result})
  end

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    table = :ets.new(:h_credentials_cache, [:set, :protected])
    {task_sup, owned_task_sup?} = resolve_task_supervisor(opts[:task_sup])

    state = %{
      table: table,
      task_sup: task_sup,
      owned_task_sup?: owned_task_sup?,
      in_flight: %{},
      generation: 0,
      ttl_margin_ms: Keyword.get(opts, :ttl_margin_ms, @default_ttl_margin_ms),
      default_ttl_ms: Keyword.get(opts, :default_ttl_ms, @default_ttl_ms),
      fetch_timeout_ms: Keyword.get(opts, :fetch_timeout_ms, @default_fetch_timeout_ms),
      now_fn: Keyword.get(opts, :now_fn, fn -> System.system_time(:millisecond) end)
    }

    {:ok, state}
  end

  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
    |> Map.replace(:log, [])
  end

  @impl true
  def handle_call({:get_or_fetch, key, fetch_spec}, from, state) do
    now = state.now_fn.()

    case lookup_valid(state.table, key, now, state.ttl_margin_ms) do
      {:ok, token} ->
        {:reply, {:ok, token}, state}

      :miss ->
        case Map.get(state.in_flight, key) do
          %{waiters: waiters} when length(waiters) >= @max_waiters ->
            {:reply, {:error, :credentials_busy}, state}

          %{waiters: waiters} = job ->
            {:noreply, put_in(state.in_flight[key], %{job | waiters: [from | waiters]})}

          nil ->
            fence = make_ref()
            gen = state.generation

            worker_spec = %Redacted{
              value: %{
                owner: self(),
                key: key,
                fence: fence,
                gen: gen,
                fetch_spec: fetch_spec,
                now: now,
                default_ttl_ms: state.default_ttl_ms
              }
            }

            {:ok, pid} =
              Task.Supervisor.start_child(
                state.task_sup,
                __MODULE__,
                :run_fetch_worker,
                [worker_spec]
              )

            mon = Process.monitor(pid)

            timer =
              Process.send_after(
                self(),
                {:fetch_timeout, key, fence},
                state.fetch_timeout_ms
              )

            job = %{
              pid: pid,
              monitor: mon,
              timer: timer,
              fence: fence,
              generation: gen,
              waiters: [from]
            }

            {:noreply, put_in(state.in_flight[key], job)}
        end
    end
  end

  def handle_call(:clear, _from, state) do
    :ets.delete_all_objects(state.table)
    {:reply, :ok, %{state | generation: state.generation + 1}}
  end

  @impl true
  def handle_info({:fetch_done, key, fence, gen, result}, state) do
    case Map.pop(state.in_flight, key) do
      {%{fence: ^fence, monitor: mon, timer: timer, waiters: waiters}, in_flight} ->
        Process.demonitor(mon, [:flush])
        Process.cancel_timer(timer)

        reply =
          case result do
            {:ok, %CacheEntry{} = entry} ->
              if gen == state.generation do
                :ets.insert(state.table, {key, entry})
              end

              {:ok, entry.token}

            {:error, _reason} = error ->
              error
          end

        Enum.each(waiters, &GenServer.reply(&1, reply))
        {:noreply, %{state | in_flight: in_flight}}

      {nil, _} ->
        {:noreply, state}

      {other_job, in_flight} ->
        {:noreply, %{state | in_flight: Map.put(in_flight, key, other_job)}}
    end
  end

  def handle_info({:fetch_timeout, key, fence}, state) do
    case Map.get(state.in_flight, key) do
      %{fence: ^fence, pid: pid, monitor: mon, waiters: waiters} ->
        Process.demonitor(mon, [:flush])
        Process.exit(pid, :kill)
        Enum.each(waiters, &GenServer.reply(&1, {:error, :credential_fetch_timeout}))
        {:noreply, %{state | in_flight: Map.delete(state.in_flight, key)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, state) do
    case Enum.find(state.in_flight, fn {_k, job} -> job.monitor == mon end) do
      {key, %{timer: timer, waiters: waiters}} ->
        Process.cancel_timer(timer)
        error = {:error, {:fetcher_crashed, sanitize(inspect(reason))}}
        Enum.each(waiters, &GenServer.reply(&1, error))
        {:noreply, %{state | in_flight: Map.delete(state.in_flight, key)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, sup, reason}, %{owned_task_sup?: true, task_sup: sup} = state) do
    {:stop, {:task_supervisor_down, reason}, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.in_flight, fn {_key, job} ->
      Process.cancel_timer(job.timer)
      Process.demonitor(job.monitor, [:flush])
      Process.exit(job.pid, :kill)
    end)

    if state.owned_task_sup? and is_pid(state.task_sup) and Process.alive?(state.task_sup) do
      Process.unlink(state.task_sup)

      try do
        Supervisor.stop(state.task_sup, :shutdown, 1_000)
      catch
        :exit, _ -> Process.exit(state.task_sup, :kill)
      end
    end

    if :ets.info(state.table) != :undefined do
      :ets.delete(state.table)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp codex_credentials(opts) do
    stored = Vertex.provider_settings(opts, "openai_codex")

    override =
      Vertex.presence(opts[:access_token]) ||
        Vertex.presence(Vertex.get_env("OPENAI_CODEX_ACCESS_TOKEN", opts))

    token =
      case stored do
        %{"access_token" => token, "expires_at_ms" => expiry} when is_integer(expiry) ->
          override || if(expiry > Vertex.now_ms(opts), do: Vertex.presence(token))

        _ ->
          override
      end

    account =
      Vertex.presence(opts[:account_id]) ||
        Vertex.presence(Vertex.get_env("OPENAI_CODEX_ACCOUNT_ID", opts)) ||
        if(is_nil(override), do: Vertex.presence(stored["account_id"]))

    token = if token, do: Vertex.strip_bearer(token)

    if token && Regex.match?(~r/\A[!-~]+\z/, token) &&
         (is_nil(account) || Regex.match?(~r/\A[!-~]+\z/, account)) do
      %{access_token: token, account_id: account}
    end
  end

  defp resolve_env_api_key(provider_name, env_var, opts) do
    case Keyword.fetch(opts, :api_key) do
      {:ok, key} when is_binary(key) and key != "" ->
        {:ok, %{api_key: key}}

      {:ok, _empty} ->
        {:error, {:empty_api_key, provider_name}}

      :error ->
        case Vertex.presence(Vertex.get_env(env_var, opts)) do
          nil -> {:error, {:missing_env, env_var}}
          key -> {:ok, %{api_key: key}}
        end
    end
  end

  defp lookup_valid(table, key, now, ttl_margin_ms) do
    case :ets.lookup(table, key) do
      [{^key, %CacheEntry{token: token, expires_at: expires_at}}]
      when expires_at - ttl_margin_ms > now ->
        {:ok, token}

      _ ->
        :miss
    end
  end

  defp resolve_task_supervisor(task_sup) when is_pid(task_sup), do: {task_sup, false}

  defp resolve_task_supervisor(task_sup) when is_atom(task_sup) and not is_nil(task_sup) do
    if Process.whereis(task_sup) != nil do
      {task_sup, false}
    else
      {:ok, pid} = Task.Supervisor.start_link()
      {pid, true}
    end
  end

  defp resolve_task_supervisor(_other) do
    {:ok, pid} = Task.Supervisor.start_link()
    {pid, true}
  end

  defp normalize_provider(:openai_codex), do: {:ok, "openai_codex"}
  defp normalize_provider(:google_vertex), do: {:ok, "google_vertex"}
  defp normalize_provider(:anthropic), do: {:ok, "anthropic"}
  defp normalize_provider(:openai), do: {:ok, "openai"}
  defp normalize_provider(:openrouter), do: {:ok, "openrouter"}
  defp normalize_provider(:deepseek), do: {:ok, "deepseek"}
  defp normalize_provider(:google), do: {:ok, "google"}
  defp normalize_provider(:ollama), do: {:ok, "ollama"}

  defp normalize_provider(name) when is_binary(name) do
    case name do
      "openai_codex" -> {:ok, "openai_codex"}
      "openai-codex" -> {:ok, "openai_codex"}
      "google_vertex" -> {:ok, "google_vertex"}
      "google-vertex" -> {:ok, "google_vertex"}
      "anthropic" -> {:ok, "anthropic"}
      "openai" -> {:ok, "openai"}
      "openrouter" -> {:ok, "openrouter"}
      "deepseek" -> {:ok, "deepseek"}
      "google" -> {:ok, "google"}
      "ollama" -> {:ok, "ollama"}
      _ -> :error
    end
  end

  defp normalize_provider(_other), do: :error
end
