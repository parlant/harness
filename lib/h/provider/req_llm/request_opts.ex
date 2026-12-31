defmodule H.Provider.ReqLLM.RequestOpts do
  @moduledoc false

  alias H.{Context, Credentials}
  alias H.Provider.{ReqLLM.Catalog, ReqLLM.OpenRouter, VertexExpress}

  @thinking_efforts %{
    :minimal => :minimal,
    :low => :low,
    :medium => :medium,
    :high => :high,
    :xhigh => :xhigh,
    :max => :max,
    :none => :none,
    :off => :none,
    "minimal" => :minimal,
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max,
    "none" => :none,
    "off" => :none
  }

  @spec build_req_llm_inputs(map()) :: {ReqLLM.Context.t(), [ReqLLM.Tool.t()]}
  def build_req_llm_inputs(request) do
    cond do
      Map.has_key?(request, :messages) or Map.has_key?(request, "messages") ->
        Context.to_req_llm(request)

      match?(%ReqLLM.Context{}, Map.get(request, :context)) ->
        ctx = Map.get(request, :context)
        {ctx, Map.get(request, :tools, ctx.tools || [])}

      true ->
        {ReqLLM.Context.new([]), []}
    end
  end

  # OpenRouter opaque data belongs only to its original provider, even if the
  # operator changes the model after a tool turn. Keep other providers' details
  # untouched (in particular the existing Codex paths).
  @spec omit_openrouter_details(ReqLLM.Context.t(), atom()) :: ReqLLM.Context.t()
  def omit_openrouter_details(context, :openrouter), do: context

  def omit_openrouter_details(%ReqLLM.Context{messages: messages} = context, _provider) do
    messages =
      Enum.map(messages, fn
        %ReqLLM.Message{reasoning_details: details} = message when is_list(details) ->
          kept =
            Enum.reject(details, fn
              detail when is_map(detail) ->
                (Map.get(detail, :provider) || Map.get(detail, "provider")) in [
                  :openrouter,
                  "openrouter"
                ]

              _ ->
                false
            end)

          %{message | reasoning_details: if(kept == [], do: nil, else: kept)}

        message ->
          message
      end)

    %{context | messages: messages}
  end

  @spec build_stream_opts(map(), map(), LLMDB.Model.t(), [ReqLLM.Tool.t()], map()) ::
          {:ok, keyword()} | {:error, term()}
  def build_stream_opts(config, request, model, req_tools, settings) do
    with {:ok, cred_opts} <- resolve_credential_opts(config, model, settings) do
      opts =
        cred_opts
        |> Keyword.put(:receive_timeout, receive_timeout(config))
        |> Keyword.put(:max_retries, 0)
        |> Keyword.put(:on_unsupported, Map.get(config, :on_unsupported, :ignore))
        |> maybe_put_tools(req_tools)
        |> maybe_put_max_tokens(request)
        |> maybe_put_reasoning_effort(request, config)
        |> omit_unknown_anthropic_effort(model)
        |> merge_user_provider_options(config)
        |> put_cache_identity(request, model)
        |> gemini_thinking_level(model)
        |> codex_transport(settings, model)

      {:ok, opts}
    end
  end

  @spec build_compatible_opts(map(), map(), LLMDB.Model.t(), map(), String.t()) ::
          {ReqLLM.Context.t(), keyword()}
  def build_compatible_opts(config, request, model, provider, key) do
    {context, tools} = build_req_llm_inputs(request)
    context = omit_openrouter_details(context, model.provider)
    limit = model.limits.output

    opts =
      [
        named_key: %Credentials.Redacted{value: key},
        base_url: provider.base_url,
        receive_timeout: receive_timeout(config)
      ]
      |> maybe_put_tools(tools)
      |> maybe_put_max_tokens(request)
      |> Keyword.update(:max_tokens, limit, &min(&1, limit))

    opts =
      if model.capabilities.reasoning.enabled,
        do: maybe_put_reasoning_effort(opts, request, config),
        else: opts

    {context, opts}
  end

  @spec start_stream(map(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def start_stream(config, model, req_context, stream_opts) do
    case invoke_stream(config, model, req_context, stream_opts) do
      {:ok, _stream_or_resp} = ok -> ok
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_stream_result, other}}
    end
  rescue
    exception ->
      {:error, exception}
  end

  defp receive_timeout(config) do
    Map.get_lazy(config, :receive_timeout, fn ->
      Application.get_env(
        :req_llm,
        :stream_receive_timeout,
        Application.get_env(:req_llm, :receive_timeout, 300_000)
      )
    end)
  end

  defp resolve_credential_opts(config, %LLMDB.Model{provider: provider}, settings) do
    cond do
      is_map(Map.get(config, :credentials)) ->
        {:ok, credentials_to_opts(provider, Map.get(config, :credentials))}

      Map.get(config, :skip_credentials) == true ->
        {:ok, []}

      is_function(Map.get(config, :stream_fn), 3) and
        not Map.has_key?(config, :credentials_opts) and settings == %{} ->
        {:ok, []}

      true ->
        cred_opts = Keyword.put(Map.get(config, :credentials_opts, []), :settings, settings)

        case resolved_credentials(config, provider, cred_opts) do
          {:ok, creds} ->
            {:ok, credentials_to_opts(provider, creds)}

          {:error, {:missing_env, env}} ->
            {:error,
             %{
               code: "missing_provider_credential",
               message:
                 "No #{provider} API key is configured in the daemon credential store or #{env}. Set a key with /key set #{provider} <alias> or in Phoenix Account settings, then /continue.",
               retryable: false
             }}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp resolved_credentials(config, provider, opts) do
    if config[:accounts] && not Keyword.has_key?(opts, :api_key) &&
         Credentials.api_key_provider?(Atom.to_string(provider)) do
      case H.Accounts.resolve_api_key(config.accounts, provider) do
        :not_configured -> Credentials.resolve(provider, opts)
        result -> result
      end
    else
      Credentials.resolve(provider, opts)
    end
  end

  defp credentials_to_opts(:google_vertex, %{
         access_token: token,
         project_id: project,
         region: region
       }) do
    [provider_options: [access_token: token, project_id: project, region: region]]
  end

  defp credentials_to_opts(:openai_codex, %{access_token: token} = creds) do
    opts = [auth_mode: :oauth, access_token: token]

    opts =
      case Map.get(creds, :account_id) do
        id when is_binary(id) and id != "" -> Keyword.put(opts, :chatgpt_account_id, id)
        _ -> opts
      end

    [provider_options: opts]
  end

  defp credentials_to_opts(_provider, %{auth_mode: :none}), do: []
  defp credentials_to_opts(_provider, %{api_key: key}) when is_binary(key), do: [api_key: key]
  defp credentials_to_opts(_provider, _creds), do: []

  defp maybe_put_tools(opts, []), do: opts
  defp maybe_put_tools(opts, tools), do: Keyword.put(opts, :tools, tools)

  defp maybe_put_max_tokens(opts, request) do
    case Map.get(request, :max_tokens) || Map.get(request, "max_tokens") do
      n when is_integer(n) and n > 0 -> Keyword.put(opts, :max_tokens, n)
      _ -> opts
    end
  end

  defp maybe_put_reasoning_effort(opts, request, config) do
    thinking =
      Map.get(request, :thinking) || Map.get(request, "thinking") || Map.get(config, :thinking)

    effort =
      case thinking do
        %{} = map -> Map.get(map, :effort) || Map.get(map, "effort")
        other -> other
      end

    case Map.get(@thinking_efforts, effort) do
      nil -> opts
      atom -> Keyword.put(opts, :reasoning_effort, atom)
    end
  end

  # Do not guess Claude's wire format if a newly listed model doesn't describe
  # its thinking modes yet. Leaving the option unset uses the service default.
  defp omit_unknown_anthropic_effort(
         opts,
         %LLMDB.Model{provider: :anthropic, extra: %{h_discovered: true}} = model
       ) do
    if Enum.any?(
         ReqLLM.ModelHelpers.anthropic_thinking_types(model),
         &(&1 in ["adaptive", "enabled"])
       ),
       do: opts,
       else: Keyword.delete(opts, :reasoning_effort)
  end

  defp omit_unknown_anthropic_effort(opts, _model), do: opts

  defp merge_user_provider_options(opts, config) do
    case Map.get(config, :provider_options) do
      extra when is_list(extra) and extra != [] ->
        existing = Keyword.get(opts, :provider_options, [])
        Keyword.put(opts, :provider_options, Keyword.merge(extra, existing))

      _ ->
        opts
    end
  end

  # The worker supplies trusted identity after context preparation. Derive a
  # bounded opaque key (<= 64 bytes for OpenAI's prompt_cache_key limit) so
  # provider requests never expose local session IDs and sibling conversations
  # do not share routing identity. Never persist the key.
  defp put_cache_identity(opts, request, %LLMDB.Model{provider: provider})
       when provider in [:openai, :openai_codex, :openrouter] do
    with sid when is_binary(sid) and byte_size(sid) in 1..128 <- Map.get(request, :session_id),
         cid when is_integer(cid) and cid > 0 <- Map.get(request, :conversation_id) do
      key = derive_cache_identity(sid, cid)

      provider_opts = Keyword.get(opts, :provider_options, [])

      provider_opts =
        case provider do
          :openrouter ->
            provider_opts
            |> Keyword.put_new(:openrouter_session_id, key)
            |> Keyword.put_new(:openrouter_prompt_cache_key, key)

          :openai_codex ->
            provider_opts
            |> Keyword.put_new(:session_id, key)
            |> Keyword.put_new(:prompt_cache_key, key)

          :openai ->
            Keyword.put_new(provider_opts, :prompt_cache_key, key)
        end

      Keyword.put(opts, :provider_options, provider_opts)
    else
      _ -> opts
    end
  end

  defp put_cache_identity(opts, _request, _model), do: opts

  defp derive_cache_identity(sid, cid) do
    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary({sid, cid}))
      |> binary_part(0, 24)
      |> Base.encode16(case: :lower)

    "h-v1-" <> digest
  end

  # ReqLLM 1.30 clamps Gemini reasoning_effort :xhigh/:max to :high, whereas
  # Gemini 4 Neon and Hydrogen support thinkingLevel "xhigh" natively.
  defp gemini_thinking_level(opts, %LLMDB.Model{provider: provider} = model)
       when provider in [:google, :google_vertex] do
    effort = Keyword.get(opts, :reasoning_effort)
    provider_opts = Keyword.get(opts, :provider_options, [])

    if effort in [:xhigh, :max] and not Keyword.has_key?(provider_opts, :google_thinking_level) and
         not Keyword.has_key?(provider_opts, :google_thinking_budget) and
         gemini_supports_effort?(model, "xhigh") do
      opts
      |> Keyword.delete(:reasoning_effort)
      |> Keyword.put(:provider_options, [{:google_thinking_level, "xhigh"} | provider_opts])
    else
      opts
    end
  end

  defp gemini_thinking_level(opts, _model), do: opts

  defp gemini_supports_effort?(%LLMDB.Model{capabilities: caps}, level) do
    values = Catalog.get_nested(caps, [:reasoning, :effort, :values]) || []
    Enum.any?(values, &(to_string(&1) == level))
  end

  defp codex_transport(opts, settings, %LLMDB.Model{provider: :openai_codex}) do
    provider_opts = Keyword.get(opts, :provider_options, [])

    if Keyword.has_key?(provider_opts, :openai_stream_transport) do
      opts
    else
      case settings do
        %{"openai_codex" => %{"transport" => "websocket"}} ->
          Keyword.put(opts, :provider_options, [
            {:openai_stream_transport, :websocket} | provider_opts
          ])

        _ ->
          opts
      end
    end
  end

  defp codex_transport(opts, _settings, _model), do: opts

  defp invoke_stream(%{stream_fn: fun}, model, req_context, stream_opts),
    do: fun.(model, req_context, stream_opts)

  defp invoke_stream(_config, model, req_context, stream_opts),
    do: provider_stream(model, req_context, stream_opts)

  defp provider_stream(%LLMDB.Model{provider: :google_vertex} = model, context, opts) do
    cond do
      not Keyword.has_key?(opts, :api_key) ->
        ReqLLM.stream_text(model, context, opts)

      String.starts_with?(model.provider_model_id || model.id, "gemini-") ->
        VertexExpress.stream(model, context, opts)

      true ->
        {:error, "Vertex API keys are supported for Gemini models only"}
    end
  end

  defp provider_stream(%LLMDB.Model{provider: :openrouter} = model, context, opts),
    do: OpenRouter.stream(model, context, opts)

  defp provider_stream(model, context, opts), do: ReqLLM.stream_text(model, context, opts)
end
