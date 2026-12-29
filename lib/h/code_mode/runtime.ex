defmodule H.CodeMode.Runtime do
  @moduledoc """
  Live external runner boundary. Inner calls are ephemeral and owned by this
  invocation; only the outer tool is persisted. No shell, fallback interpreter or automatic
  source replay. The runner must exit on stdin EOF and enforce its own deadline;
  closing a Port alone is not a guarantee of native process termination.
  """

  @max_frame 1_048_576
  @timeout 120_000
  @max_calls 256

  @doc "Executes bounded JavaScript, servicing live calls through the runtime-only `:call` callback."
  @spec run(map(), keyword()) :: {:ok, term()} | {:error, String.t(), String.t()}
  def run(request, opts \\ [])

  def run(request, opts) when is_map(request) and is_list(opts) do
    executable = Keyword.get(opts, :executable) || System.get_env("H_CODE_MODE_RUNNER")

    with :ok <- validate_executable(executable),
         {:ok, encoded} <- encode(request) do
      admission = Keyword.get(opts, :admission, H.CodeMode.Admission)

      case H.CodeMode.Admission.acquire(admission) do
        {:ok, token} ->
          executable
          |> invoke(encoded, Keyword.put(opts, :capabilities, request["capabilities"] || []))
          |> case do
            {:exited, outcome} ->
              H.CodeMode.Admission.release(admission, token)
              outcome

            outcome ->
              H.CodeMode.Admission.abandon(admission, token)
              outcome
          end

        {:error, reason} ->
          {:error, "runtime_busy", "Code Mode runner admission is #{reason}."}
      end
    end
  end

  defp validate_executable(path) when is_binary(path) do
    if Path.type(path) == :absolute and File.regular?(path),
      do: :ok,
      else:
        {:error, "runtime_unavailable",
         "Code Mode runner must be an installed absolute executable path."}
  end

  defp validate_executable(_) do
    {:error, "runtime_unavailable",
     "Code Mode requires the optional hi-code-mode WASM runner. Set H_CODE_MODE_RUNNER to its absolute path."}
  end

  defp encode(request) do
    encoded = JSON.encode!(request)

    if byte_size(encoded) + 1 <= @max_frame and byte_size(request["source"] || "") <= 32_768,
      do: {:ok, encoded},
      else: {:error, "input_limit", "Code Mode source or input exceeds its byte limit."}
  rescue
    _ in [ArgumentError, Protocol.UndefinedError] ->
      {:error, "invalid_input", "Code Mode accepts JSON input only."}
  end

  defp invoke(executable, encoded, opts) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, @max_frame},
        {:env, clean_environment()},
        {:args, []}
      ])

    try do
      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout)
      true = Port.command(port, encoded <> "\n", [:nosuspend])

      receive_result(port, deadline, %{
        result: nil,
        calls: 0,
        request: request_scope(opts),
        opts: opts
      })
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ in [ArgumentError, ErlangError] ->
      {:error, "runtime_failed", "Code Mode runner could not be started or closed unexpectedly."}
  end

  defp clean_environment do
    Enum.map(System.get_env(), fn {key, _} -> {String.to_charlist(key), false} end)
  end

  defp request_scope(opts), do: Keyword.get(opts, :capabilities, [])

  defp receive_result(port, deadline, state) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, {:eol, line}}} when is_nil(state.result) ->
        if System.monotonic_time(:millisecond) >= deadline do
          timeout()
        else
          handle_frame(port, deadline, state, line)
        end

      {^port, {:data, _}} ->
        {:error, "output_limit",
         "Code Mode runner returned oversized or unexpected response frames."}

      {^port, {:exit_status, 0}} when not is_nil(state.result) ->
        {:exited, state.result}

      {^port, {:exit_status, _}} ->
        {:exited,
         {:error, "runtime_failed",
          "Code Mode runner exited without a successful protocol completion. Prior effects may remain."}}
    after
      remaining -> timeout()
    end
  end

  defp handle_frame(port, deadline, state, line) do
    case JSON.decode(line) do
      {:ok, %{"call" => id, "function" => function, "arguments" => args} = frame}
      when map_size(frame) == 3 and is_integer(id) and is_binary(function) and
             byte_size(function) <= 128 and is_map(args) ->
        handle_call(port, deadline, state, id, function, args)

      {:ok, frame} when is_map(frame) and is_map_key(frame, "call") ->
        {:error, "invalid_response", "Code Mode runner returned an invalid call frame."}

      _ ->
        receive_result(port, deadline, %{state | result: decode(line)})
    end
  end

  defp handle_call(port, deadline, state, id, function, args) do
    cond do
      id != state.calls + 1 or id > @max_calls ->
        {:error, "call_limit", "Code Mode call sequence or invocation limit exceeded."}

      function != "$discover" and function not in state.request ->
        reply_call(
          port,
          deadline,
          state,
          id,
          {:error, "unknown_function", "Function is not available."}
        )

      true ->
        case run_call(port, deadline, state.opts, function, args) do
          {:reply, result} -> reply_call(port, deadline, state, id, result)
          terminal -> terminal
        end
    end
  end

  # One linked, ephemeral host worker keeps the Port owner responsive. No inner
  # task is persisted. The worker cannot dispatch until the coordinator binds
  # its PID to the already-running outer attempt.
  defp run_call(port, deadline, opts, function, args) do
    owner = self()
    token = make_ref()
    callback = Keyword.get(opts, :call)

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:sensitive, true)

          receive do
            {^token, :go} ->
              result = dispatch(callback, function, args)
              send(owner, {token, result})

              receive do
                {^token, :stop} -> :ok
              end
          end
        end,
        [:link, :monitor]
      )

    try do
      with :ok <- authorize_worker(Keyword.get(opts, :call_start), pid) do
        if System.monotonic_time(:millisecond) >= deadline do
          timeout()
        else
          send(pid, {token, :go})
          await_call(port, deadline, token)
        end
      else
        error -> {:reply, error}
      end
    after
      Process.unlink(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _} -> :ok
      end
    end
  end

  defp authorize_worker(nil, _pid), do: :ok
  defp authorize_worker(callback, pid), do: callback.(pid)

  defp await_call(port, deadline, token) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^token, result} ->
        {:reply, result}

      {^port, {:exit_status, _}} ->
        {:exited,
         {:error, "runtime_failed",
          "JavaScript runner exited during a host call. Prior effects may remain."}}
    after
      remaining -> timeout()
    end
  end

  defp dispatch(callback, function, args) when is_function(callback, 2) do
    callback.(function, args)
  rescue
    _ -> {:error, "tool_failed", "Tool execution failed. Prior effects may remain."}
  catch
    :exit, _ ->
      {:error, "tool_interrupted", "Tool execution interrupted. Prior effects may remain."}

    :throw, _ ->
      {:error, "tool_failed", "Tool execution failed. Prior effects may remain."}
  end

  defp dispatch(_, _, _),
    do: {:error, "bridge_unavailable", "Live tool calls require a session execution context."}

  defp reply_call(port, deadline, state, id, outcome) do
    encoded = encode_response(id, outcome)

    encoded =
      if byte_size(encoded) + 1 <= @max_frame do
        encoded
      else
        JSON.encode!(
          call_response(
            id,
            {:error, "output_limit", "Tool result exceeds the bridge byte limit."}
          )
        )
      end

    if System.monotonic_time(:millisecond) >= deadline do
      timeout()
    else
      true = Port.command(port, encoded <> "\n", [:nosuspend])
      receive_result(port, deadline, %{state | calls: id})
    end
  end

  defp encode_response(id, outcome) do
    JSON.encode!(call_response(id, outcome))
  rescue
    _ ->
      JSON.encode!(
        call_response(
          id,
          {:error, "invalid_tool_result", "Tool returned a non-JSON result."}
        )
      )
  end

  defp call_response(id, {:ok, value}), do: %{"call" => id, "ok" => true, "value" => value}

  defp call_response(id, {:error, code, message})
       when is_binary(code) and byte_size(code) <= 80 and is_binary(message) and
              byte_size(message) <= 8192,
       do: %{"call" => id, "ok" => false, "error" => %{"code" => code, "message" => message}}

  defp call_response(id, _),
    do:
      call_response(
        id,
        {:error, "invalid_tool_result", "Tool returned an invalid bridge result."}
      )

  defp timeout,
    do:
      {:error, "runtime_timeout",
       "Code Mode exceeded its execution deadline. Prior effects may remain."}

  defp decode(line) do
    case JSON.decode(line) do
      {:ok, %{"ok" => true, "value" => value} = envelope} when map_size(envelope) == 2 ->
        {:ok, value}

      {:ok,
       %{"ok" => false, "error" => %{"code" => code, "message" => message} = error} = envelope}
      when map_size(envelope) == 2 and map_size(error) == 2 and is_binary(code) and
             byte_size(code) <= 80 and is_binary(message) and
             byte_size(message) <= 8192 ->
        {:error, code, message}

      _ ->
        {:error, "invalid_response", "Code Mode runner returned an invalid response."}
    end
  end
end
