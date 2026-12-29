defmodule H.Credentials.Vertex do
  @moduledoc false

  alias H.Credentials.{CacheEntry, Sanitizer}

  @default_ttl_ms 3_600_000
  @max_helper_output_bytes 65_536

  def configured?(opts) do
    opts = vertex_options(opts)

    is_binary(vertex_key(opts)) or
      (match?({:ok, _}, resolve_project_id(opts)) and match?({:ok, _}, resolve_region(opts)) and
         (is_binary(presence(opts[:access_token])) or is_function(opts[:fetcher]) or
            (adc_file_available?(opts[:credentials_path]) and
               not is_nil(System.find_executable("gcloud")))))
  end

  def resolve(opts, default_cache_name) do
    opts = vertex_options(opts)

    case vertex_key(opts) do
      nil ->
        with {:ok, project_id} <- resolve_project_id(opts),
             {:ok, region} <- resolve_region(opts),
             {:ok, access_token} <- resolve_vertex_token(project_id, opts, default_cache_name) do
          {:ok, %{access_token: access_token, project_id: project_id, region: region}}
        end

      key ->
        if Regex.match?(~r/\A[!-~]+\z/, key),
          do: {:ok, %{api_key: key}},
          else: {:error, :invalid_vertex_api_key}
    end
  end

  def invoke_fetch_spec(fetch_spec, now, default_ttl_ms) do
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
      {:error, reason} -> {:error, Sanitizer.sanitize(reason)}
      other -> {:error, {:invalid_fetcher_result, Sanitizer.sanitize(other)}}
    end
  rescue
    exception ->
      {:error, {:fetcher_crashed, Sanitizer.sanitize(Exception.message(exception))}}
  catch
    :exit, reason ->
      {:error, {:fetcher_crashed, Sanitizer.sanitize(inspect(reason))}}
  end

  def strip_bearer(token) do
    trimmed = String.trim(token)

    if String.downcase(trimmed) == "bearer" do
      ""
    else
      case Regex.run(~r/^bearer\s+(.+)$/i, trimmed) do
        [_, raw] -> String.trim(raw)
        _ -> trimmed
      end
    end
  end

  def provider_settings(opts, provider) do
    case opts[:settings] do
      %{^provider => %{} = settings} -> settings
      _ -> %{}
    end
  end

  def get_env(var, opts) do
    case Keyword.get(opts, :env) do
      %{} = env_map -> Map.get(env_map, var)
      nil -> System.get_env(var)
    end
  end

  def now_ms(opts) do
    case Keyword.get(opts, :now_fn) do
      fun when is_function(fun, 0) -> fun.()
      _ -> System.system_time(:millisecond)
    end
  end

  def presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def presence(_), do: nil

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

  defp resolve_vertex_token(project_id, opts, default_cache_name) do
    case Keyword.fetch(opts, :access_token) do
      {:ok, token} when is_binary(token) and token != "" ->
        {:ok, strip_bearer(token)}

      {:ok, _empty} ->
        {:error, :empty_access_token}

      :error ->
        fetch_vertex_token(project_id, opts, default_cache_name)
    end
  end

  defp fetch_vertex_token(project_id, opts, default_cache_name) do
    fetcher = Keyword.get(opts, :fetcher)

    fetch_spec =
      case fetcher do
        nil -> {:default_vertex, opts[:credentials_path]}
        fun when is_function(fun, 0) -> {:custom_0, fun}
        fun when is_function(fun, 1) -> {:custom_1, fun, Keyword.drop(opts, [:cache])}
      end

    case cache_target(opts, default_cache_name) do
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

  defp cache_target(opts, default_cache_name) do
    case Keyword.get(opts, :cache) do
      false -> nil
      nil -> Process.whereis(default_cache_name)
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid, else: nil
      name when is_atom(name) -> Process.whereis(name)
    end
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

  defp parse_token_payload(_other, _now, _default_ttl_ms), do: {:error, :invalid_token_payload}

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
end
