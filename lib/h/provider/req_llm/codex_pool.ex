defmodule H.Provider.ReqLLM.CodexPool do
  @moduledoc """
  Managed Codex account dispatch, pooled credential selection, and pre-output
  authentication rejection handling for `H.Provider.ReqLLM`.
  """

  require Logger

  alias H.Provider.ReqLLM.{Catalog, Errors}

  @retryable_sse_error_codes [
    "server_error",
    "internal_error",
    "service_unavailable",
    "overloaded",
    "overloaded_error",
    "timeout",
    "request_timeout",
    "stream_timeout",
    "upstream_timeout",
    "bad_gateway",
    "gateway_timeout"
  ]

  @doc "Pins `:accounts_mode` (`:managed` or `:manual`) on `config` before starting an attempt."
  @spec attempt_config(map()) :: map()
  def attempt_config(%{accounts: accounts} = config) do
    mode =
      if config[:codex_account_policy] || H.Accounts.configured?(accounts),
        do: :managed,
        else: :manual

    Map.put(config, :accounts_mode, mode)
  end

  def attempt_config(config), do: Map.put(config, :accounts_mode, :manual)

  @doc "Returns the maximum number of managed Codex dispatches permitted for `model` (`1`, `2`, or `nil`)."
  @spec dispatch_limit(map(), term()) :: pos_integer() | nil
  def dispatch_limit(config, model) do
    config = if Map.has_key?(config, :accounts_mode), do: config, else: attempt_config(config)

    cond do
      not managed_codex?(config, model) -> nil
      config[:codex_account_policy] -> 2
      true -> 1
    end
  end

  @doc "Streams a managed Codex turn using either the active stock account or the configured `H.Provider.AccountPolicy`."
  @spec stream_turn(map(), map(), LLMDB.Model.t(), (H.Provider.stream_event() -> any()), map()) ::
          {:ok, H.Provider.assistant_response()}
          | {:cancelled, map()}
          | {:error, H.Provider.error_reason()}
  def stream_turn(config, request, model, emit, ops) do
    {context, tools} = ops.build_inputs.(request)
    context = portable_codex_context(context)
    policy = config[:codex_account_policy]

    attempt = %{
      config: config,
      request: request,
      model: model,
      context: context,
      tools: tools,
      emit: emit,
      pooled?: policy != nil,
      ops: ops
    }

    dispatch = fn credential -> managed_dispatch(attempt, credential) end

    result =
      if policy do
        pool = %{
          config: config,
          policy: policy,
          model: model.id,
          dispatch: dispatch,
          deadline: System.monotonic_time(:millisecond) + 15_000
        }

        case pooled_dispatch(pool, nil) do
          {:error, reason} when reason in [:pool_empty, :credential_unavailable] ->
            resolve_pool_unavailability(config, policy, model.id, reason)

          other ->
            other
        end
      else
        with {:ok, credential} <- H.Accounts.resolve_codex(config.accounts),
             do: dispatch.(credential)
      end

    managed_result(result, model)
  end

  # A typed transport HTTP 401 with the explicit invalid_token code is an
  # authentication rejection, not a generic 401 or a stream error string.
  @doc "Classifies a pre-output managed Codex error into `:invalid_token`, `:rate_limited`, a retryable transient error, or `:codex_request_failed`."
  @spec rejection(term()) ::
          :invalid_token | :rate_limited | :codex_request_failed | H.Provider.error_reason()
  def rejection(%ReqLLM.Error.API.Stream{cause: cause}) when not is_nil(cause),
    do: rejection(cause)

  def rejection({wrapper, reason})
      when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed],
      do: rejection(reason)

  def rejection(%ReqLLM.Error.API.Request{status: 401, provider_code: "invalid_token"}),
    do: :invalid_token

  def rejection(%ReqLLM.Error.API.Request{status: 429}), do: :rate_limited

  def rejection(%ReqLLM.Error.API.Request{status: status} = err)
      when status in [408, 500, 502, 503, 504] do
    error = %{
      code: "http_#{status}",
      message: "Codex returned a transient HTTP #{status} error",
      retryable: true
    }

    case Errors.retry_after_ms(err.headers) do
      nil -> error
      delay -> Map.put(error, :retry_after_ms, delay)
    end
  end

  def rejection(%ReqLLM.Error.API.Timeout{kind: kind} = err)
      when kind in [:connect, :receive, :stream_idle] do
    %{
      code: "provider_timeout",
      message: Exception.message(err),
      retryable: true
    }
  end

  def rejection(cause) when cause in [:timeout, :recv_timeout] do
    %{
      code: "provider_timeout",
      message: "Timed out waiting for the provider stream",
      retryable: true
    }
  end

  def rejection(%{__struct__: mod} = err)
      when mod in [Finch.TransportError, Mint.TransportError, Req.TransportError, Finch.Error] do
    case H.Provider.ReqLLM.normalize_transport_error(err) do
      %{retryable: true} = normalized -> normalized
      _ -> :codex_request_failed
    end
  end

  def rejection(_), do: :codex_request_failed

  @doc false
  @spec classify_stream_error(term(), map()) ::
          :invalid_token | :rate_limited | :codex_request_failed | H.Provider.error_reason()
  def classify_stream_error(reason, context) when is_map(context) do
    observed? = context[:observed?] == true

    if not observed? do
      case rejection(reason) do
        :codex_request_failed ->
          classify_transient_or_drop(reason, context)

        %{retryable: true} = retryable ->
          log_failure(:retrying, reason, context)
          retryable

        classified ->
          classified
      end
    else
      classify_transient_or_drop(reason, context)
    end
  end

  @doc false
  @spec log_dropped_error(term(), map()) :: :ok
  def log_dropped_error(reason, context \\ %{}) when is_map(context) do
    log_failure(:dropped, reason, context)
  end

  @doc false
  @spec log_transient_error(term(), map()) :: :ok
  def log_transient_error(reason, context \\ %{}) when is_map(context) do
    log_failure(:retrying, reason, context)
  end

  # Internal pool & managed dispatch mechanics

  defp managed_codex?(%{accounts_mode: :managed} = config, model),
    do: match?({:ok, %LLMDB.Model{provider: :openai_codex}}, Catalog.resolve_model(model, config))

  defp managed_codex?(_, _), do: false

  defp pooled_dispatch(
         %{config: config, policy: policy, model: model, dispatch: dispatch, deadline: deadline} =
           pool,
         rejected
       ) do
    case policy_credential(config, policy, model, rejected, deadline) do
      {:ok, source, credential} ->
        # Dispatch owns stream cleanup. Only a typed pre-output auth rejection
        # permits an alternate, and the rejected identity cannot be reused.
        case dispatch.(credential) do
          {:error, :invalid_token} = error ->
            notified = policy_callback(policy.module, :rejected, [model, source, :invalid_token])

            if is_nil(rejected) and notified == :ok do
              pooled_dispatch(pool, {source, credential.account_id})
            else
              error
            end

          {:error, :rate_limited} = error ->
            policy_callback(policy.module, :rejected, [model, source, :rate_limited])
            error

          result ->
            result
        end

      {:error, :credential_unavailable} when not is_nil(rejected) ->
        {:error, :invalid_token}

      error ->
        error
    end
  end

  defp policy_credential(config, policy, model, rejected, deadline) do
    {excluded, excluded_identity} = rejected || {nil, nil}
    candidates = List.delete(policy.sources, excluded)

    case policy_callback(policy.module, :order, [model, candidates]) do
      [] when is_nil(rejected) ->
        {:error, :pool_empty}

      [] ->
        {:error, :credential_unavailable}

      ordered when is_list(ordered) and length(ordered) <= length(candidates) ->
        if ordered -- candidates == [] do
          Enum.reduce_while(ordered, {:error, :credential_unavailable}, fn source, unavailable ->
            case H.Accounts.resolve_codex(config.accounts, source, deadline) do
              {:ok, %{account_id: ^excluded_identity}} -> {:cont, unavailable}
              {:ok, credential} -> {:halt, {:ok, source, credential}}
              {:error, :credential_unavailable} -> {:cont, unavailable}
              error -> {:halt, error}
            end
          end)
        else
          {:error, :account_policy_unavailable}
        end

      _ ->
        {:error, :account_policy_unavailable}
    end
  end

  defp resolve_pool_unavailability(config, policy, model_id, reason) do
    case H.Accounts.codex_status(config.accounts, policy.sources) do
      :alias_mismatch ->
        {:error, :codex_pool_alias_mismatch}

      :signed_in when reason == :pool_empty ->
        if Code.ensure_loaded?(policy.module) and
             function_exported?(policy.module, :unavailable, 2) do
          case policy_callback(policy.module, :unavailable, [model_id, policy.sources]) do
            diag when is_map(diag) ->
              format_policy_unavailability(diag)

            _ ->
              {:error, :credential_unavailable}
          end
        else
          {:error, :credential_unavailable}
        end

      _ ->
        {:error, :credential_unavailable}
    end
  end

  defp format_policy_unavailability(diag) do
    code = sanitize_code(Map.get(diag, :code))
    message = sanitize_text(Map.get(diag, :message), 500)

    if is_binary(code) and is_binary(message) do
      if Map.get(diag, :wait) == true do
        resumes_at =
          case Map.get(diag, :resumes_at_ms) do
            ts when is_integer(ts) and ts > 0 -> ts
            _ -> nil
          end

        recheck_after_ms =
          case Map.get(diag, :recheck_after_ms) do
            ms when is_integer(ms) and ms >= 1_000 -> min(ms, 300_000)
            _ -> 60_000
          end

        wait =
          %{
            topic: "account_policy:openai_codex",
            title: sanitize_text(Map.get(diag, :wait_title), 120) || "Waiting to continue",
            detail: sanitize_text(Map.get(diag, :wait_detail), 240),
            resumes_at: resumes_at
          }

        {:error,
         %{
           code: code,
           message: message,
           retryable: true,
           wait: wait,
           retry_after_ms: recheck_after_ms
         }}
      else
        {:error, %{code: code, message: message, retryable: false}}
      end
    else
      {:error, :credential_unavailable}
    end
  end

  defp sanitize_code(code) when is_binary(code) do
    trimmed = String.trim(code)

    if Regex.match?(~r/\A[a-z0-9_.-]{1,64}\z/, trimmed),
      do: trimmed,
      else: nil
  end

  defp sanitize_code(_), do: nil

  defp sanitize_text(val, max_len) when is_binary(val) do
    val
    |> H.Credentials.sanitize()
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      str -> String.slice(str, 0, max_len)
    end
  end

  defp sanitize_text(_, _), do: nil

  defp policy_callback(module, callback, args) do
    apply(module, callback, args)
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp managed_dispatch(
         %{
           config: config,
           request: request,
           model: model,
           context: context,
           tools: tools,
           emit: emit,
           pooled?: pooled?,
           ops: ops
         },
         credential
       ) do
    # The managed path does not inherit arbitrary provider options. Only an
    # explicit cache-key override may survive; RequestOpts derives the opaque
    # session identity from the trusted request, never from config.
    cache_options =
      case config[:provider_options] do
        options when is_list(options) -> Keyword.take(options, [:prompt_cache_key])
        _ -> []
      end

    dispatch =
      config
      |> Map.take([:stream_fn, :close_fn, :receive_timeout])
      |> Map.put(:provider_options, cache_options)
      |> Map.put(:credentials, credential)

    with {:ok, opts} <- ops.build_stream_opts.(dispatch, request, model, tools, %{}),
         opts =
           Keyword.update!(
             opts,
             :provider_options,
             &Keyword.merge(&1, openai_stream_transport: :sse, codex_originator: "h")
           ),
         opts = Keyword.put(opts, :base_url, "https://chatgpt.com/backend-api"),
         {:ok, stream} <- ops.start_stream.(dispatch, model, context, opts) do
      safe_emit = fn
        %{type: :start} when pooled? -> :ok
        event -> emit.(Map.delete(event, :metadata))
      end

      ops.consume_stream.(stream, model, Map.put(dispatch, :managed_codex, true), safe_emit)
    else
      {:error, reason} ->
        case rejection(reason) do
          :codex_request_failed ->
            log_dropped_error(reason, %{stage: :dispatch, model: model.id, observed?: false})
            {:error, :codex_request_failed}

          %{retryable: true} = retryable ->
            log_transient_error(reason, %{stage: :dispatch, model: model.id, observed?: false})
            {:error, retryable}

          classified ->
            {:error, classified}
        end
    end
  end

  defp managed_result({:ok, %{finish_reason: reason} = response}, _model)
       when reason in ["stop", "tool_calls", "length", "content_filter"] do
    {:ok,
     response
     |> Map.drop([:provider_meta, :reasoning_details])
     |> Map.update!(
       :content,
       &Enum.map(&1, fn part -> Map.drop(part, [:metadata, :signature]) end)
     )
     |> Map.update!(:tool_calls, &Enum.map(&1, fn call -> Map.delete(call, :metadata) end))}
  end

  defp managed_result({:cancelled, _}, _model), do: {:cancelled, %{}}

  defp managed_result({:error, %{code: code, message: message} = error}, _model)
       when is_binary(code) and is_binary(message),
       do: {:error, error}

  defp managed_result({:error, :credential_unavailable}, _model),
    do: managed_codex_error(:codex_accounts_unavailable)

  defp managed_result({:error, :account_policy_unavailable}, _model),
    do: managed_codex_error(:account_policy_unavailable)

  defp managed_result({:error, reason}, _model)
       when reason in [:codex_pool_alias_mismatch, :invalid_token, :rate_limited],
       do: managed_codex_error(reason)

  defp managed_result({:error, :codex_request_failed}, _model),
    do: managed_codex_error(:codex_request_failed)

  defp managed_result({:error, :missing_terminal_event}, _model),
    do: stream_interrupted_error()

  defp managed_result({:ok, %{finish_reason: "incomplete"} = response}, model) do
    log_transient_error(nil, %{
      stage: :stream_incomplete,
      model: model.id,
      finish_reason: "incomplete",
      meta: Map.get(response, :provider_meta)
    })

    stream_interrupted_error()
  end

  defp managed_result({:ok, %{finish_reason: reason} = response}, model) do
    log_dropped_error(nil, %{
      stage: :unexpected_finish,
      model: model.id,
      finish_reason: reason,
      meta: Map.get(response, :provider_meta)
    })

    managed_codex_error(:codex_request_failed)
  end

  defp managed_result({:error, reason}, model) do
    log_dropped_error(reason, %{stage: :unhandled_result, model: model.id})
    managed_codex_error(:codex_request_failed)
  end

  defp managed_result(other, model) do
    log_dropped_error(other, %{stage: :unhandled_result, model: model.id})
    managed_codex_error(:codex_request_failed)
  end

  defp portable_codex_context(context) do
    messages =
      Enum.map(context.messages, fn message ->
        content =
          message.content
          |> Enum.reject(&(&1.type in [:thinking, :provider_block]))
          |> Enum.map(&%{&1 | metadata: %{}})

        tool_calls =
          if message.tool_calls do
            Enum.map(message.tool_calls, fn call ->
              %{call | function: Map.drop(call.function, [:metadata, "metadata"])}
            end)
          end

        metadata = Map.take(message.metadata || %{}, [:is_error])

        %{
          message
          | reasoning_details: nil,
            metadata: metadata,
            content: content,
            tool_calls: tool_calls
        }
      end)

    %{context | messages: messages}
  end

  defp managed_codex_error(code) do
    message =
      case code do
        :codex_accounts_unavailable ->
          "No eligible Codex credential is available. If a pool is enabled, check its aliases and allow time for a fresh usage check. Otherwise use /login or /account."

        :codex_pool_alias_mismatch ->
          "None of the Codex pool aliases match the daemon's accounts. Check /account, update the pool's sources in extensions.json (or disable the pool), then restart the daemon. /account only selects the stock account."

        :account_policy_unavailable ->
          "The configured Codex account policy is unavailable."

        :invalid_token ->
          "Codex rejected the credential. Sign in again or switch accounts with /account."

        :rate_limited ->
          "Codex reported a rate limit. The request was not retried on another account."

        :codex_request_failed ->
          "Managed Codex request failed. No further automatic retry was made."
      end

    {:error, %{code: to_string(code), message: message, retryable: false}}
  end

  defp stream_interrupted_error do
    {:error,
     %{
       code: "provider_stream_interrupted",
       message: "Codex stream ended before completion",
       retryable: true
     }}
  end

  defp classify_transient_or_drop(reason, context) do
    case transient_stream_error(reason, context[:meta]) do
      {:ok, retryable} ->
        log_failure(:retrying, reason, context)
        retryable

      :error ->
        log_failure(:dropped, reason, context)
        :codex_request_failed
    end
  end

  defp transient_stream_error(reason, meta) do
    case transient_transport_or_timeout(reason) do
      {:ok, _} = ok ->
        ok

      :error ->
        info =
          %{}
          |> extract_error_fields(reason)
          |> merge_meta_fields(meta)

        case normalize_sse_error_code(info[:error_code]) do
          code when code in @retryable_sse_error_codes ->
            {:ok,
             %{
               code: "codex_upstream_error",
               message: "Codex reported a transient server error (#{code})",
               retryable: true
             }}

          _ ->
            :error
        end
    end
  end

  defp transient_transport_or_timeout(%ReqLLM.Error.API.Stream{cause: cause})
       when not is_nil(cause),
       do: transient_transport_or_timeout(cause)

  defp transient_transport_or_timeout({wrapper, reason})
       when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed],
       do: transient_transport_or_timeout(reason)

  defp transient_transport_or_timeout(%ReqLLM.Error.API.Timeout{kind: kind} = err)
       when kind in [:connect, :receive, :stream_idle] do
    {:ok,
     %{
       code: "provider_timeout",
       message: Exception.message(err),
       retryable: true
     }}
  end

  defp transient_transport_or_timeout(cause) when cause in [:timeout, :recv_timeout] do
    {:ok,
     %{
       code: "provider_timeout",
       message: "Timed out waiting for the provider stream",
       retryable: true
     }}
  end

  defp transient_transport_or_timeout(%{__struct__: mod} = err)
       when mod in [Finch.TransportError, Mint.TransportError, Req.TransportError, Finch.Error] do
    case H.Provider.ReqLLM.normalize_transport_error(err) do
      %{retryable: true} = normalized -> {:ok, normalized}
      _ -> :error
    end
  end

  defp transient_transport_or_timeout(_), do: :error

  defp normalize_sse_error_code(code) when is_binary(code),
    do: code |> String.trim() |> String.downcase()

  defp normalize_sse_error_code(code) when is_atom(code) and not is_nil(code),
    do: code |> Atom.to_string() |> String.downcase()

  defp normalize_sse_error_code(_), do: nil

  defp log_failure(outcome, reason, context) do
    info =
      context
      |> base_log_fields()
      |> extract_error_fields(reason)
      |> merge_meta_fields(context[:meta])

    fields =
      [
        {"stage", info[:stage]},
        {"model", format_log_token(info[:model])},
        {"observed", info[:observed?]},
        {"status", format_log_status(info[:status])},
        {"error_code", format_log_token(info[:error_code])},
        {"finish_reason", format_log_token(info[:finish_reason])},
        {"request_id", format_log_token(info[:request_id])},
        {"oai_request_id", format_log_token(info[:oai_request_id])},
        {"cf_ray", format_log_token(info[:cf_ray])},
        {"response_id", format_log_token(info[:response_id])},
        {"reason", format_log_token(info[:reason])},
        {"detail", format_log_detail(info[:detail])}
      ]
      |> Enum.reject(fn {_key, val} -> is_nil(val) end)
      |> Enum.map_join(" ", fn {key, val} -> "#{key}=#{val}" end)

    prefix =
      case outcome do
        :retrying -> "Managed Codex transient error (retryable)"
        :dropped -> "Managed Codex request dropped"
      end

    Logger.warning("#{prefix}: #{fields}")
  end

  defp base_log_fields(context) do
    Map.take(context, [
      :stage,
      :model,
      :observed?,
      :status,
      :error_code,
      :finish_reason,
      :request_id,
      :oai_request_id,
      :cf_ray,
      :response_id,
      :reason,
      :detail
    ])
  end

  defp extract_error_fields(info, nil), do: info

  defp extract_error_fields(info, %ReqLLM.Error.API.Stream{cause: cause}) when not is_nil(cause),
    do: extract_error_fields(info, cause)

  defp extract_error_fields(info, {wrapper, reason})
       when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed],
       do: extract_error_fields(info, reason)

  defp extract_error_fields(info, %ReqLLM.Error.API.Request{} = err) do
    info
    |> put_if_missing(:status, err.status)
    |> put_if_missing(:error_code, err.provider_code || err.kind)
    |> put_if_missing(:oai_request_id, header_value(err.headers, "x-oai-request-id"))
    |> put_if_missing(:cf_ray, header_value(err.headers, "cf-ray"))
    |> put_if_missing(:detail, err.reason || Exception.message(err))
  end

  defp extract_error_fields(info, %ReqLLM.Error.API.Response{} = err) do
    info
    |> put_if_missing(:status, err.status)
    |> put_if_missing(:detail, Exception.message(err))
  end

  defp extract_error_fields(info, %ReqLLM.Error.API.Timeout{} = err) do
    info
    |> put_if_missing(:error_code, err.kind)
    |> put_if_missing(:detail, Exception.message(err))
  end

  defp extract_error_fields(info, %{__struct__: mod} = err)
       when mod in [Finch.TransportError, Mint.TransportError, Req.TransportError, Finch.Error] do
    info
    |> put_if_missing(:error_code, inspect(mod))
    |> put_if_missing(:reason, Map.get(err, :reason))
    |> put_if_missing(:detail, Exception.message(err))
  end

  defp extract_error_fields(info, err) when is_exception(err) do
    info
    |> put_if_missing(:error_code, inspect(err.__struct__))
    |> put_if_missing(:detail, Exception.message(err))
  end

  defp extract_error_fields(info, %{} = map) do
    provider_meta = Map.get(map, :provider_meta) || Map.get(map, "provider_meta")

    info
    |> put_if_missing(:status, Map.get(map, :status) || Map.get(map, "status"))
    |> put_if_missing(
      :error_code,
      Map.get(map, :error_code) ||
        Map.get(map, "error_code") ||
        Map.get(map, :code) ||
        Map.get(map, "code") ||
        Map.get(map, :finish_reason_raw) ||
        Map.get(map, "finish_reason_raw")
    )
    |> put_if_missing(
      :finish_reason,
      Map.get(map, :finish_reason) || Map.get(map, "finish_reason")
    )
    |> put_if_missing(
      :detail,
      Map.get(map, :message) ||
        Map.get(map, "message") ||
        Map.get(map, :error) ||
        Map.get(map, "error") ||
        Map.get(map, :finish_message) ||
        Map.get(map, "finish_message")
    )
    |> merge_meta_fields(provider_meta)
  end

  defp extract_error_fields(info, text) when is_binary(text) do
    put_if_missing(info, :detail, text)
  end

  defp extract_error_fields(info, reason) when is_atom(reason) do
    put_if_missing(info, :reason, reason)
  end

  defp extract_error_fields(info, other) do
    sanitized = other |> H.Credentials.sanitize() |> inspect(limit: 10, printable_limit: 200)
    put_if_missing(info, :detail, sanitized)
  end

  defp merge_meta_fields(info, %{} = meta) do
    info
    |> put_if_missing(:status, Map.get(meta, :status) || Map.get(meta, "status"))
    |> put_if_missing(
      :error_code,
      Map.get(meta, :error_code) ||
        Map.get(meta, "error_code") ||
        Map.get(meta, :finish_reason_raw) ||
        Map.get(meta, "finish_reason_raw")
    )
    |> put_if_missing(
      :finish_reason,
      Map.get(meta, :finish_reason) || Map.get(meta, "finish_reason")
    )
    |> put_if_missing(:request_id, Map.get(meta, :request_id) || Map.get(meta, "request_id"))
    |> put_if_missing(
      :oai_request_id,
      Map.get(meta, :oai_request_id) || Map.get(meta, "oai_request_id")
    )
    |> put_if_missing(:cf_ray, Map.get(meta, :cf_ray) || Map.get(meta, "cf_ray"))
    |> put_if_missing(:response_id, Map.get(meta, :response_id) || Map.get(meta, "response_id"))
    |> put_if_missing(
      :detail,
      Map.get(meta, :error) ||
        Map.get(meta, "error") ||
        Map.get(meta, :finish_message) ||
        Map.get(meta, "finish_message")
    )
  end

  defp merge_meta_fields(info, _), do: info

  defp put_if_missing(info, _key, nil), do: info
  defp put_if_missing(info, _key, ""), do: info

  defp put_if_missing(info, key, value) do
    case Map.get(info, key) do
      nil -> Map.put(info, key, value)
      "" -> Map.put(info, key, value)
      _ -> info
    end
  end

  defp format_log_status(status) when is_integer(status), do: Integer.to_string(status)
  defp format_log_status(_), do: nil

  defp format_log_token(nil), do: nil
  defp format_log_token(val) when is_atom(val), do: Atom.to_string(val)
  defp format_log_token(val) when is_integer(val), do: Integer.to_string(val)
  defp format_log_token(val) when is_binary(val), do: sanitize_text(val, 120)
  defp format_log_token(_), do: nil

  defp format_log_detail(val) when is_binary(val) do
    case sanitize_text(val, 500) do
      nil -> nil
      clean -> inspect(clean)
    end
  end

  defp format_log_detail(_), do: nil

  defp header_value(headers, target) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == target, do: value

      _ ->
        nil
    end)
  end

  defp header_value(_, _), do: nil
end
