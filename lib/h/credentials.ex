defmodule H.Credentials do
  @moduledoc """
  In-memory credential resolver for LLM providers.

  Credentials are resolved on demand from explicit options, environment
  variables, H provider settings, or the Google Cloud CLI for ADC, and optionally
  cached in memory with a TTL safety margin. Secrets are never persisted to disk
  or included in inspected/sanitized error values.
  """

  use GenServer

  alias H.Credentials.Redacted

  @default_ttl_ms 3_600_000
  @default_ttl_margin_ms 60_000
  @default_fetch_timeout_ms 35_000
  @max_waiters 64
  @max_helper_output_bytes 65_536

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

  @doc false
  def api_key_providers, do: Enum.sort(Map.keys(@env_vars))

  @doc false
  def api_key_provider?(provider), do: Map.has_key?(@env_vars, provider)

  @sensitive_keys MapSet.new([
                    "access",
                    "accesstoken",
                    "access_token",
                    "api_key",
                    "api_token",
                    "authorization",
                    "credential",
                    "credentials",
                    "refresh",
                    "refreshtoken",
                    "secret",
                    "x-goog-api-key",
                    "key",
                    "token"
                  ])

  defmodule CacheEntry do
    @moduledoc false
    @enforce_keys [:token, :expires_at]
    defstruct [:token, :expires_at]

    @type t :: %__MODULE__{token: term(), expires_at: integer()}

    defimpl Inspect do
      def inspect(%{expires_at: expires_at}, _opts) do
        "#H.Credentials.CacheEntry<token: [REDACTED], expires_at: #{expires_at}>"
      end
    end
  end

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

  # Optional in-memory cache server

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

  @doc """
  Clears all cached tokens from a running cache process.
  """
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

  Options:
  - `:access_token` - Explicit bearer token for Vertex or Codex
  - `:settings` - H-owned provider settings map (populated by the adapter)
  - `:account_id` - Explicit Codex account ID; otherwise derived from the token
  - `:project_id` - Override `GOOGLE_CLOUD_PROJECT`
  - `:region` - Override `GOOGLE_CLOUD_REGION` (defaults to `"global"`)
  - `:api_key` - Explicit API key override (Vertex uses Express Mode)
  - `:credentials_path` - Override the Vertex ADC file path
  - `:fetcher` - Injectable 0-arity or 1-arity callback for `:google_vertex`
  - `:cache` - Cache server pid/name, or `false` to bypass cache
  - `:env` - Optional `%{String.t() => String.t()}` map overriding `System.get_env/1`
  - `:ttl_margin_ms` / `:default_ttl_ms` / `:now_fn` - Timing overrides when uncached or configuring cache
  """
  @spec resolve(atom() | String.t(), keyword()) :: {:ok, credentials()} | {:error, term()}
  def resolve(provider, opts \\ []) when is_list(opts) do
    case normalize_provider(provider) do
      {:ok, "google_vertex"} ->
        resolve_vertex(opts)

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
        opts = vertex_options(opts)

        is_binary(vertex_key(opts)) or
          (match?({:ok, _}, resolve_project_id(opts)) and match?({:ok, _}, resolve_region(opts)) and
             (is_binary(presence(opts[:access_token])) or is_function(opts[:fetcher]) or
                (adc_file_available?(opts[:credentials_path]) and
                   not is_nil(System.find_executable("gcloud")))))

      {:ok, "openai_codex"} ->
        not is_nil(codex_credentials(opts))

      {:ok, "ollama"} ->
        true

      {:ok, name} ->
        env_var = Map.fetch!(@env_vars, name)

        is_binary(presence(Keyword.get(opts, :api_key))) or
          is_binary(presence(get_env(env_var, opts)))

      :error ->
        false
    end
  end

  @doc """
  Redacts secret values (`access_token`, `api_key`, `Bearer ...`, etc.) from maps,
  lists, tuples, exceptions, and strings so credentials never leak into logs or errors.
  """
  @spec sanitize(term()) :: term()
  def sanitize(%Redacted{}), do: "[REDACTED]"
  def sanitize(%CacheEntry{}), do: "[REDACTED]"

  def sanitize(%_{} = struct) do
    if is_exception(struct) do
      struct |> Exception.message() |> sanitize_binary()
    else
      struct |> Map.from_struct() |> sanitize()
    end
  end

  def sanitize(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      if sensitive_key?(key) do
        {key, "[REDACTED]"}
      else
        {key, sanitize(value)}
      end
    end)
  end

  def sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)

  def sanitize({key, value}) when is_binary(key) or is_atom(key) do
    {key, if(sensitive_key?(key), do: "[REDACTED]", else: sanitize(value))}
  end

  def sanitize(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> sanitize() |> List.to_tuple()
  end

  def sanitize(binary) when is_binary(binary), do: sanitize_binary(binary)
  def sanitize(other), do: other

  # GenServer callbacks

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
            owner = self()
            gen = state.generation

            {:ok, pid} =
              Task.Supervisor.start_child(
                state.task_sup,
                __MODULE__,
                :run_fetch_worker,
                [
                  owner,
                  key,
                  fence,
                  gen,
                  %Redacted{value: fetch_spec},
                  now,
                  state.default_ttl_ms
                ]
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

  @doc false
  def run_fetch_worker(
        owner,
        key,
        fence,
        gen,
        %Redacted{value: fetch_spec},
        now,
        default_ttl_ms
      ) do
    run_fetch_worker(owner, key, fence, gen, fetch_spec, now, default_ttl_ms)
  end

  def run_fetch_worker(owner, key, fence, gen, fetch_spec, now, default_ttl_ms) do
    Process.flag(:sensitive, true)
    result = invoke_fetch_spec(fetch_spec, now, default_ttl_ms)
    send(owner, {:fetch_done, key, fence, gen, result})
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

  # Resolution internals

  defp codex_credentials(opts) do
    stored = provider_settings(opts, "openai_codex")

    override =
      presence(opts[:access_token]) || presence(get_env("OPENAI_CODEX_ACCESS_TOKEN", opts))

    token =
      case stored do
        %{"access_token" => token, "expires_at_ms" => expiry} when is_integer(expiry) ->
          override || if(expiry > now_ms(opts), do: presence(token))

        _ ->
          override
      end

    account =
      presence(opts[:account_id]) || presence(get_env("OPENAI_CODEX_ACCOUNT_ID", opts)) ||
        if(is_nil(override), do: presence(stored["account_id"]))

    token = if token, do: strip_bearer(token)

    if token && Regex.match?(~r/\A[!-~]+\z/, token) &&
         (is_nil(account) || Regex.match?(~r/\A[!-~]+\z/, account)) do
      %{access_token: token, account_id: account}
    end
  end

  defp provider_settings(opts, provider) do
    case opts[:settings] do
      %{^provider => %{} = settings} -> settings
      _ -> %{}
    end
  end

  defp resolve_vertex(opts) do
    opts = vertex_options(opts)

    case vertex_key(opts) do
      nil ->
        with {:ok, project_id} <- resolve_project_id(opts),
             {:ok, region} <- resolve_region(opts),
             {:ok, access_token} <- resolve_vertex_token(project_id, opts) do
          {:ok, %{access_token: access_token, project_id: project_id, region: region}}
        end

      key ->
        if Regex.match?(~r/\A[!-~]+\z/, key),
          do: {:ok, %{api_key: key}},
          else: {:error, :invalid_vertex_api_key}
    end
  end

  defp vertex_options(opts) do
    opts
    |> Keyword.put(:force_adc, is_binary(presence(opts[:credentials_path])))
    |> Keyword.put(
      :credentials_path,
      presence(opts[:credentials_path]) ||
        presence(get_env("GOOGLE_APPLICATION_CREDENTIALS", opts))
    )
  end

  defp vertex_key(opts) do
    presence(opts[:api_key]) ||
      if(
        not Keyword.has_key?(opts, :access_token) and not is_function(opts[:fetcher]) and
          not opts[:force_adc],
        do:
          presence(get_env("GOOGLE_VERTEX_API_KEY", opts)) ||
            presence(get_env("GOOGLE_CLOUD_API_KEY", opts)) ||
            presence(provider_settings(opts, "google_vertex")["api_key"])
      )
  end

  defp resolve_project_id(opts) do
    case presence(opts[:project_id]) || presence(get_env("GOOGLE_CLOUD_PROJECT", opts)) ||
           presence(get_env("GCLOUD_PROJECT", opts)) ||
           presence(provider_settings(opts, "google_vertex")["project_id"]) do
      nil ->
        {:error, {:missing_env, "GOOGLE_CLOUD_PROJECT"}}

      project_id ->
        if Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]*\z/, project_id),
          do: {:ok, project_id},
          else: {:error, :invalid_vertex_project}
    end
  end

  defp resolve_region(opts) do
    region =
      presence(opts[:region]) || presence(get_env("GOOGLE_CLOUD_REGION", opts)) ||
        presence(get_env("GOOGLE_CLOUD_LOCATION", opts)) ||
        presence(provider_settings(opts, "google_vertex")["location"]) || "global"

    if Regex.match?(~r/\A[a-z][a-z0-9-]*\z/, region),
      do: {:ok, region},
      else: {:error, :invalid_vertex_location}
  end

  defp resolve_vertex_token(project_id, opts) do
    case Keyword.fetch(opts, :access_token) do
      {:ok, token} when is_binary(token) and token != "" ->
        {:ok, strip_bearer(token)}

      {:ok, _empty} ->
        {:error, :empty_access_token}

      :error ->
        fetch_vertex_token(project_id, opts)
    end
  end

  defp fetch_vertex_token(project_id, opts) do
    fetcher = Keyword.get(opts, :fetcher)

    fetch_spec =
      case fetcher do
        nil -> {:default_vertex, opts[:credentials_path]}
        fun when is_function(fun, 0) -> {:custom_0, fun}
        fun when is_function(fun, 1) -> {:custom_1, fun, Keyword.drop(opts, [:cache])}
      end

    case cache_target(opts) do
      nil ->
        now = now_ms(opts)
        default_ttl = Keyword.get(opts, :default_ttl_ms, @default_ttl_ms)

        case invoke_fetch_spec(fetch_spec, now, default_ttl) do
          {:ok, %CacheEntry{token: token}} -> {:ok, token}
          {:error, _} = error -> error
        end

      cache ->
        scope = {opts[:credentials_path], get_env("CLOUDSDK_CONFIG", opts), fetcher || :default}
        cache_key = Keyword.get(opts, :cache_key, {:google_vertex, project_id, scope})
        GenServer.call(cache, {:get_or_fetch, cache_key, fetch_spec}, 60_000)
    end
  end

  defp resolve_env_api_key(provider_name, env_var, opts) do
    case Keyword.fetch(opts, :api_key) do
      {:ok, key} when is_binary(key) and key != "" ->
        {:ok, %{api_key: key}}

      {:ok, _empty} ->
        {:error, {:empty_api_key, provider_name}}

      :error ->
        case presence(get_env(env_var, opts)) do
          nil -> {:error, {:missing_env, env_var}}
          key -> {:ok, %{api_key: key}}
        end
    end
  end

  defp cache_target(opts) do
    case Keyword.get(opts, :cache) do
      false -> nil
      nil -> Process.whereis(__MODULE__)
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid, else: nil
      name when is_atom(name) -> Process.whereis(name)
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

  defp invoke_fetch_spec(fetch_spec, now, default_ttl_ms) do
    raw_result =
      case fetch_spec do
        {:default_vertex, credentials_path} ->
          default_vertex_fetcher(credentials_path: credentials_path)

        {:custom_0, fun} ->
          fun.()

        {:custom_1, fun, fetcher_opts} ->
          fun.(fetcher_opts)
      end

    case raw_result do
      {:ok, raw} -> parse_token_payload(raw, now, default_ttl_ms)
      {:error, reason} -> {:error, sanitize(reason)}
      other -> {:error, {:invalid_fetcher_result, sanitize(other)}}
    end
  rescue
    exception ->
      {:error, {:fetcher_crashed, sanitize(Exception.message(exception))}}
  catch
    :exit, reason ->
      {:error, {:fetcher_crashed, sanitize(inspect(reason))}}
  end

  defp default_vertex_fetcher(opts) do
    credentials_path = opts[:credentials_path]

    case System.find_executable("gcloud") do
      exe when is_binary(exe) ->
        env =
          if credentials_path do
            [
              {"GOOGLE_APPLICATION_CREDENTIALS", Path.expand(credentials_path)},
              {"CLOUDSDK_CONFIG", ~c""},
              {"CLOUDSDK_CORE_ACCOUNT", ~c""},
              {"CLOUDSDK_ACTIVE_CONFIG_NAME", ~c""}
            ]
          else
            []
          end

        # Don't include helper output in failure records; it may contain credentials.
        args = ["auth", "application-default", "print-access-token", "--quiet"]
        run_bounded_command(exe, args, env, 30_000)

      nil ->
        {:error, "Vertex ADC requires gcloud or an explicit access token"}
    end
  end

  defp run_bounded_command(exe, args, env, timeout_ms) do
    env_opts =
      Enum.map(env, fn
        {k, ~c""} -> {String.to_charlist(k), false}
        {k, nil} -> {String.to_charlist(k), false}
        {k, v} -> {String.to_charlist(k), String.to_charlist(v)}
      end)

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: args,
        env: env_opts
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    try do
      case collect_command_output(port, [], 0, deadline) do
        {:error, reason} = err
        when reason in [:credential_helper_timeout, :credential_helper_output_too_large] ->
          kill_os_pid(os_pid)
          err

        other ->
          other
      end
    after
      safe_close_cmd_port(port)
      flush_cmd_port_messages(port)
    end
  end

  defp collect_command_output(port, acc, bytes, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, chunk}} when bytes + byte_size(chunk) <= @max_helper_output_bytes ->
        collect_command_output(port, [chunk | acc], bytes + byte_size(chunk), deadline)

      {^port, {:data, _chunk}} ->
        {:error, :credential_helper_output_too_large}

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

      {^port, {:exit_status, status}} ->
        {:error, {:credential_helper_failed, status}}
    after
      remaining ->
        {:error, :credential_helper_timeout}
    end
  end

  defp safe_close_cmd_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  defp flush_cmd_port_messages(port) do
    receive do
      {^port, _} -> flush_cmd_port_messages(port)
    after
      0 -> :ok
    end
  end

  defp kill_os_pid(os_pid) when is_integer(os_pid) and os_pid > 0 do
    case System.find_executable("kill") do
      exe when is_binary(exe) ->
        _ = System.cmd(exe, ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
        :ok

      nil ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp kill_os_pid(_), do: :ok

  defp adc_file_available?(nil), do: true
  defp adc_file_available?(path), do: File.regular?(Path.expand(path))

  defp parse_token_payload(%{access_token: token} = payload, now, default_ttl_ms)
       when is_binary(token) and token != "" do
    build_cache_entry(token, resolve_expires_at(payload, now, default_ttl_ms))
  end

  defp parse_token_payload(%{"access_token" => token} = payload, now, default_ttl_ms)
       when is_binary(token) and token != "" do
    build_cache_entry(token, resolve_expires_at(payload, now, default_ttl_ms))
  end

  defp parse_token_payload(raw, now, default_ttl_ms) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        {:error, :empty_access_token}

      String.starts_with?(trimmed, "{") ->
        case JSON.decode(trimmed) do
          {:ok, %{} = decoded} -> parse_decoded_json_token(decoded, now, default_ttl_ms)
          _ -> {:error, :invalid_token_payload}
        end

      true ->
        build_cache_entry(trimmed, now + default_ttl_ms)
    end
  end

  defp parse_token_payload(_other, _now, _default_ttl_ms) do
    {:error, :invalid_token_payload}
  end

  defp parse_decoded_json_token(%{"access_token" => token} = map, now, default_ttl_ms)
       when is_binary(token) and token != "" do
    build_cache_entry(token, resolve_expires_at(map, now, default_ttl_ms))
  end

  defp parse_decoded_json_token(%{"token" => token} = map, now, default_ttl_ms)
       when is_binary(token) and token != "" do
    build_cache_entry(token, resolve_expires_at(map, now, default_ttl_ms))
  end

  defp parse_decoded_json_token(_map, _now, _default_ttl_ms), do: {:error, :invalid_token_payload}

  defp build_cache_entry(raw_token, expires_at) do
    case strip_bearer(raw_token) do
      "" -> {:error, :empty_access_token}
      token -> {:ok, %CacheEntry{token: token, expires_at: expires_at}}
    end
  end

  defp resolve_expires_at(payload, now, default_ttl_ms) do
    cond do
      is_integer(payload[:expires_at]) -> payload[:expires_at]
      is_integer(payload["expires_at"]) -> payload["expires_at"]
      is_integer(payload[:expires_in]) -> now + payload[:expires_in] * 1_000
      is_integer(payload["expires_in"]) -> now + payload["expires_in"] * 1_000
      true -> now + default_ttl_ms
    end
  end

  defp strip_bearer(token) do
    trimmed = String.trim(token)

    cond do
      String.downcase(trimmed) == "bearer" ->
        ""

      true ->
        case Regex.run(~r/^bearer\s+(.+)$/i, trimmed) do
          [_, raw] -> String.trim(raw)
          _ -> trimmed
        end
    end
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

  defp get_env(var, opts) do
    case Keyword.get(opts, :env) do
      %{} = env_map -> Map.get(env_map, var)
      nil -> System.get_env(var)
    end
  end

  defp now_ms(opts) do
    case Keyword.get(opts, :now_fn) do
      fun when is_function(fun, 0) -> fun.()
      _ -> System.system_time(:millisecond)
    end
  end

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_), do: nil

  defp sensitive_key?(key) when is_atom(key) or is_binary(key) do
    normalized = key |> to_string() |> String.downcase()

    MapSet.member?(@sensitive_keys, normalized) or
      String.ends_with?(normalized, ["_token", "_key", "_secret", "_password"])
  end

  defp sensitive_key?(_), do: false

  defp sanitize_binary(text) do
    text
    |> String.replace(~r/(Bearer\s+)[A-Za-z0-9._\-\+\/=]+/i, "\\1[REDACTED]")
    |> String.replace(
      ~r/((?:access[_-]?token|refresh[_-]?token|x-goog-api-key|api_key|key|token|secret)["']?\s*[:=]\s*["']?)[^\s"',}]+/i,
      "\\1[REDACTED]"
    )
    |> String.replace(~r/\bsk-[A-Za-z0-9._\-]{8,}\b/, "[REDACTED]")
    |> String.replace(~r/\bAIza[A-Za-z0-9_-]{20,}\b/, "[REDACTED]")
    |> String.replace(~r/\bya29\.[A-Za-z0-9._\-]{8,}\b/, "[REDACTED]")
  end
end
