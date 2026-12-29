defmodule H.CodeMode.Runtime do
  @moduledoc """
  One-shot external runner boundary. No shell, fallback interpreter or automatic
  source replay. The runner must exit on stdin EOF and enforce its own deadline;
  closing a Port alone is not a guarantee of native process termination.
  """

  @max_frame 1_048_576
  @timeout 12_000

  @doc "Executes a single bounded JSON request in the external WASM runner."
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
          |> invoke(encoded, opts)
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
      true = Port.command(port, encoded <> "\n")
      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout)
      receive_result(port, deadline, nil)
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

  defp receive_result(port, deadline, result) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, {:eol, line}}} when is_nil(result) ->
        receive_result(port, deadline, decode(line))

      {^port, {:data, _}} ->
        {:error, "output_limit",
         "Code Mode runner returned oversized or multiple response frames."}

      {^port, {:exit_status, 0}} when not is_nil(result) ->
        {:exited, result}

      {^port, {:exit_status, _}} ->
        {:exited,
         {:error, "runtime_failed",
          "Code Mode runner exited without a successful protocol completion."}}
    after
      remaining ->
        {:error, "runtime_timeout", "Code Mode runner exceeded its execution deadline."}
    end
  end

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
