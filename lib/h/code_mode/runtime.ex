defmodule H.CodeMode.Runtime do
  @moduledoc """
  Live external runner boundary. Inner calls are ephemeral and owned by this
  invocation; no inner call is persisted. The coordinator records only outer-tool
  intent and minimal child cancellation ownership. No shell, fallback interpreter or automatic
  source replay. The runner must exit on stdin EOF and enforce its own deadline;
  closing a Port alone is not a guarantee of native process termination.
  """

  @max_frame 1_048_576
  @timeout 120_000
  @max_calls 256
  @max_concurrent_calls 32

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

    # This private invocation-local table lets every terminal/exception path reap
    # the current children without retaining earlier receive-loop states.
    callbacks = :ets.new(:code_mode_callbacks, [:set, :private])
    trapping = Process.flag(:trap_exit, true)

    try do
      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout)
      true = Port.command(port, encoded <> "\n", [:nosuspend])

      receive_result(port, deadline, %{
        result: nil,
        calls: 0,
        callbacks: callbacks,
        request: request_scope(opts),
        opts: opts
      })
    after
      stop_callbacks(callbacks)
      :ets.delete(callbacks)

      if Port.info(port) do
        Process.unlink(port)
        Port.close(port)
      end

      receive do
        {:EXIT, ^port, _} -> :ok
      after
        0 -> :ok
      end

      Process.flag(:trap_exit, trapping)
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

      {:code_mode_call, token, result} ->
        case :ets.lookup(state.callbacks, token) do
          [{^token, id, pid, monitor}] ->
            stop_callback(state.callbacks, token, pid, monitor)
            reply_call(port, deadline, state, id, result)

          [] ->
            receive_result(port, deadline, state)
        end

      {:DOWN, monitor, :process, pid, _reason} ->
        case :ets.match_object(state.callbacks, {:_, :_, pid, monitor}) do
          [{token, id, ^pid, ^monitor}] ->
            :ets.delete(state.callbacks, token)

            reply_call(
              port,
              deadline,
              state,
              id,
              {:error, "tool_interrupted",
               "Tool execution interrupted. Prior effects may remain."}
            )

          [] ->
            receive_result(port, deadline, state)
        end

      {:EXIT, ^port, _reason} ->
        receive_result(port, deadline, state)

      {:EXIT, _pid, :normal} ->
        receive_result(port, deadline, state)

      {:EXIT, pid, reason} ->
        if :ets.match_object(state.callbacks, {:_, :_, pid, :_}) != [] do
          receive_result(port, deadline, state)
        else
          exit(reason)
        end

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
        # An uncaught root failure may terminate with host calls pending. Latch
        # its diagnostic and reap immediately, before waiting for native exit.
        # Success, unlike failure, must drain every call in the runner first.
        result = final_result(line, state.callbacks)
        stop_callbacks(state.callbacks)
        receive_result(port, deadline, %{state | result: result})
    end
  end

  defp final_result(line, callbacks) do
    case decode(line) do
      {:ok, _} = success ->
        if :ets.info(callbacks, :size) == 0 do
          success
        else
          {:error, "invalid_response",
           "Code Mode runner returned success with host calls pending."}
        end

      error ->
        error
    end
  end

  defp handle_call(port, deadline, state, id, function, args) do
    cond do
      id != state.calls + 1 or id > @max_calls ->
        {:error, "call_limit", "Code Mode call sequence or invocation limit exceeded."}

      :ets.info(state.callbacks, :size) >= @max_concurrent_calls ->
        {:error, "call_limit", "Code Mode supports at most 32 concurrent host calls."}

      function != "$discover" and function not in state.request ->
        reply_call(
          port,
          deadline,
          %{state | calls: id},
          id,
          {:error, "unknown_function", "Function is not available."}
        )

      true ->
        start_call(state, deadline, id, function, args)
        receive_result(port, deadline, %{state | calls: id})
    end
  end

  # Each linked, monitored worker waits for owner-only coordinator registration.
  # Completion order is independent of request IDs. Workers stay alive until
  # reaped, so a response cannot race a still-running callback or lease holder.
  defp start_call(state, deadline, id, function, args) do
    owner = self()
    token = make_ref()
    callback = Keyword.get(state.opts, :call)

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:sensitive, true)

          receive do
            {^token, :go} ->
              send(owner, {:code_mode_call, token, dispatch(callback, function, args)})
              receive do: ({^token, :stop} -> :ok)
          end
        end,
        [:link, :monitor]
      )

    :ets.insert(state.callbacks, {token, id, pid, monitor})

    case authorize_worker(Keyword.get(state.opts, :call_start), pid) do
      :ok ->
        if System.monotonic_time(:millisecond) < deadline, do: send(pid, {token, :go})

      error ->
        send(owner, {:code_mode_call, token, error})
    end
  end

  defp authorize_worker(nil, _pid), do: :ok
  defp authorize_worker(callback, pid), do: callback.(pid)

  defp stop_callbacks(callbacks) do
    children = :ets.tab2list(callbacks)
    # Signal all first; do not let one callback delay cancellation of another.
    Enum.each(children, fn {_, _, pid, _} ->
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end)

    Enum.each(children, fn {token, _, pid, monitor} ->
      await_callback(token, pid, monitor)
    end)

    :ets.delete_all_objects(callbacks)
  end

  defp stop_callback(callbacks, token, pid, monitor) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    await_callback(token, pid, monitor)
    :ets.delete(callbacks, token)
  end

  defp await_callback(token, pid, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, _} -> :ok
    end

    receive do
      {:EXIT, ^pid, _} -> :ok
    after
      0 -> :ok
    end

    receive do
      {:code_mode_call, ^token, _} -> :ok
    after
      0 -> :ok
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
      receive_result(port, deadline, state)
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
