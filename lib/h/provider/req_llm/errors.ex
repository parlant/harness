defmodule H.Provider.ReqLLM.Errors do
  @moduledoc false

  alias H.Credentials

  @retryable_transport_reasons [
    :closed,
    :econnrefused,
    :econnreset,
    :ehostunreach,
    :enetunreach,
    :pool_not_available,
    :connection_closed,
    :disconnected,
    :connection_not_ready,
    :could_not_connect,
    :connection_dead,
    :connection_process_went_down
  ]

  @spec normalize_error(term()) :: H.Provider.error_reason()
  def normalize_error(%ReqLLM.Error.API.Stream{
        cause: {:openrouter_http_status, _, _} = reason
      }),
      do: normalize_error(reason)

  def normalize_error({:openrouter_http_status, status, delay})
      when is_integer(status) and status in 100..599 do
    error =
      http_error(
        status,
        "http_#{status}",
        "Model router returned HTTP #{status}",
        retryable_status?(status),
        []
      )

    if is_integer(delay) and delay in 0..86_400_000,
      do: Map.put(error, :retry_after_ms, delay),
      else: error
  end

  def normalize_error({:openrouter_http_status, _, _}),
    do: normalize_error(:openrouter_stream_failed)

  def normalize_error(%ReqLLM.Error.API.Stream{cause: cause})
      when cause in [:openrouter_stream_interrupted, :openrouter_transport_failed],
      do: normalize_error(:openrouter_stream_interrupted)

  def normalize_error(:openrouter_transport_failed),
    do: normalize_error(:openrouter_stream_interrupted)

  def normalize_error(:openrouter_stream_interrupted) do
    %{
      code: "provider_stream_interrupted",
      message: "Model router stream was interrupted",
      retryable: true
    }
  end

  def normalize_error(%ReqLLM.Error.API.Stream{cause: :openrouter_stream_failed}),
    do: normalize_error(:openrouter_stream_failed)

  def normalize_error(:openrouter_stream_failed) do
    %{code: "provider_stream_error", message: "Model router stream failed", retryable: false}
  end

  def normalize_error(%ReqLLM.Error.API.Stream{cause: {:compatible_http_status, status}}) do
    %{code: "http_#{status}", message: "Model router returned HTTP #{status}", retryable: false}
  end

  def normalize_error(%ReqLLM.Error.API.Stream{cause: cause}) when not is_nil(cause) do
    case normalize_stream_cause(cause) do
      {:ok, normalized} ->
        normalized

      :error ->
        %{
          code: "provider_error",
          message: Credentials.sanitize("Stream failed: #{inspect(cause)}"),
          retryable: false
        }
    end
  end

  def normalize_error(%{code: code, message: message, retryable: retryable}) do
    %{
      code: to_string(code),
      message: Credentials.sanitize(to_string(message)),
      retryable: retryable == true
    }
  end

  def normalize_error(%{"code" => code, "message" => message} = err) do
    %{
      code: to_string(code),
      message: Credentials.sanitize(to_string(message)),
      retryable: Map.get(err, "retryable", false) == true
    }
  end

  def normalize_error(%ReqLLM.Error.API.Request{status: status, provider_code: pcode} = err) do
    http_error(
      status,
      pcode,
      if(status == 429, do: err.reason || Exception.message(err), else: Exception.message(err)),
      if(is_boolean(err.retryable), do: err.retryable, else: retryable_status?(status)),
      err.headers
    )
  end

  def normalize_error(%ReqLLM.Error.API.Response{status: status} = err) do
    code = if status, do: "http_#{status}", else: "api_response_error"
    http_error(status, code, Exception.message(err), retryable_status?(status), [])
  end

  def normalize_error(%ReqLLM.Error.API.Timeout{kind: kind} = err) do
    %{
      code: "provider_timeout",
      message: Exception.message(err),
      retryable: kind in [:connect, :receive, :stream_idle]
    }
  end

  def normalize_error(%Finch.TransportError{} = err), do: normalize_transport_error(err)
  def normalize_error(%Mint.TransportError{} = err), do: normalize_transport_error(err)
  def normalize_error(%Req.TransportError{} = err), do: normalize_transport_error(err)
  def normalize_error(%Finch.Error{} = err), do: normalize_transport_error(err)

  def normalize_error(err) when is_exception(err) do
    %{
      code: "provider_error",
      message: Credentials.sanitize(Exception.message(err)),
      retryable: false
    }
  end

  def normalize_error(%{finish_reason: reason} = err) do
    meta = Map.get(err, :provider_meta) || Map.get(err, "provider_meta") || err

    raw =
      Map.get(meta, :finish_reason_raw) ||
        Map.get(meta, "finish_reason_raw") ||
        to_string(reason)

    finish_msg =
      Map.get(meta, :finish_message) ||
        Map.get(meta, "finish_message")

    message =
      if is_binary(finish_msg) and String.trim(finish_msg) != "" do
        "Stream ended with #{raw}: #{String.trim(finish_msg)}"
      else
        "Stream ended with #{raw}"
      end

    %{
      code: to_string(reason),
      message: Credentials.sanitize(message),
      retryable: false
    }
  end

  def normalize_error(reason) when is_binary(reason) do
    %{
      code: "provider_error",
      message: Credentials.sanitize(reason),
      retryable: false
    }
  end

  def normalize_error(reason) do
    %{
      code: "provider_error",
      message: reason |> inspect() |> Credentials.sanitize(),
      retryable: false
    }
  end

  # The stream wrapper's message can inspect the entire HTTP or transport exception,
  # including response headers or raw struct fields. Unwrap structured causes into
  # the same normalized shape as direct failures.
  @spec normalize_stream_cause(term()) :: {:ok, H.Provider.error_reason()} | :error
  def normalize_stream_cause({wrapper, reason})
      when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed] do
    normalize_stream_cause(reason)
  end

  def normalize_stream_cause(cause) when cause in [:timeout, :recv_timeout, :chat_timeout] do
    {:ok,
     %{
       code: "provider_timeout",
       message: "Timed out waiting for the provider stream",
       retryable: true
     }}
  end

  def normalize_stream_cause(:chat_transport_failed) do
    {:ok,
     %{
       code: "provider_transport_error",
       message: "Provider connection failed",
       retryable: true
     }}
  end

  def normalize_stream_cause(%ReqLLM.Error.API.Request{} = request),
    do: {:ok, normalize_error(request)}

  def normalize_stream_cause(%ReqLLM.Error.API.Response{} = response),
    do: {:ok, normalize_error(response)}

  def normalize_stream_cause(%ReqLLM.Error.API.Timeout{} = timeout),
    do: {:ok, normalize_error(timeout)}

  def normalize_stream_cause(%Finch.TransportError{} = err),
    do: {:ok, normalize_transport_error(err)}

  def normalize_stream_cause(%Mint.TransportError{} = err),
    do: {:ok, normalize_transport_error(err)}

  def normalize_stream_cause(%Req.TransportError{} = err),
    do: {:ok, normalize_transport_error(err)}

  def normalize_stream_cause(%Finch.Error{} = err),
    do: {:ok, normalize_transport_error(err)}

  def normalize_stream_cause(_other), do: :error

  @spec normalize_transport_error(Exception.t()) :: H.Provider.error_reason()
  def normalize_transport_error(err) do
    reason = transport_reason(err)
    phase = Map.get(err, :phase)

    cond do
      reason in [:timeout, :recv_timeout, :request_timeout] ->
        message =
          case phase do
            :connect -> "Timed out connecting to provider"
            :receive -> "Timed out waiting for the provider stream"
            _ -> "Timed out waiting for the provider stream"
          end

        %{
          code: "provider_timeout",
          message: message,
          retryable: true
        }

      reason in @retryable_transport_reasons ->
        detail = Credentials.sanitize(Exception.message(err))

        message =
          case phase do
            :connect -> "Failed to connect to provider (#{detail})"
            _ -> "Provider transport error (#{detail})"
          end

        %{
          code: "provider_transport_error",
          message: message,
          retryable: true
        }

      true ->
        detail = Credentials.sanitize(Exception.message(err))

        %{
          code: "provider_transport_error",
          message: "Provider transport error (#{detail})",
          retryable: false
        }
    end
  end

  @spec http_error(integer() | nil, term(), term(), boolean(), list() | nil) ::
          H.Provider.error_reason()
  def http_error(status, provider_code, message, retryable, headers) do
    message = Credentials.sanitize(to_string(message))

    message =
      if status == 429 do
        "HTTP 429: provider rate limit or quota restriction. " <>
          message <>
          " Automatic retries use increasing waits. If a spending cap or quota is exhausted, raise the applicable limit, wait for its reset, or switch provider/project; retries cannot remove the restriction."
      else
        message
      end

    error = %{
      code: to_string(provider_code || (status && "http_#{status}") || "api_request_error"),
      message: message,
      retryable: status == 429 or retryable
    }

    case retry_after_ms(headers) do
      nil -> error
      delay -> Map.put(error, :retry_after_ms, delay)
    end
  end

  @spec retry_after_ms(list() | nil) :: non_neg_integer() | nil
  def retry_after_ms(headers) do
    case Req.Response.get_retry_after(Req.Response.new(headers: headers || [])) do
      milliseconds when is_integer(milliseconds) and milliseconds >= 0 ->
        min(milliseconds, 86_400_000)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp transport_reason(%Finch.TransportError{source: %Mint.TransportError{reason: reason}}),
    do: reason

  defp transport_reason(%{reason: reason}), do: reason
  defp transport_reason(_), do: nil

  defp retryable_status?(status) when status in [408, 429, 500, 502, 503, 504], do: true
  defp retryable_status?(_), do: false
end
