defmodule H.Provider.ReqLLM do
  @moduledoc """
  `H.Provider` adapter backed by `ReqLLM` and `LLMDB`.

  Streams canonical `ReqLLM.StreamEvent` values into `H.Provider` deltas,
  injects short-lived credentials from `H.Credentials`, ensures
  `ReqLLM.StreamResponse.close/1` runs on completion, cancellation, error, or
  worker exit, and lists catalog models from `LLMDB`.
  """

  @behaviour H.Provider

  alias H.Provider.{Compatible, Settings}

  alias H.Provider.ReqLLM.{
    Catalog,
    CodexPool,
    CompatibleChat,
    Errors,
    RequestOpts,
    StreamConsumer
  }

  @doc """
  Returns the recommended default model ID (`"provider:model_id"`) for the
  currently configured credentials.
  """
  @spec default_model(map()) :: String.t()
  def default_model(config \\ %{}) when is_map(config), do: Catalog.default_model(config)

  @doc false
  @spec context_window(term(), map()) :: pos_integer() | nil
  def context_window(model_spec, config \\ %{}), do: Catalog.context_window(model_spec, config)

  @doc false
  @spec attempt_config(map()) :: map()
  defdelegate attempt_config(config), to: CodexPool

  @doc false
  @spec dispatch_limit(map(), term()) :: pos_integer() | nil
  def dispatch_limit(config, model) do
    if Compatible.provider_for_model(config[:compatible_providers] || %{}, model),
      do: 1,
      else: CodexPool.dispatch_limit(config, model)
  end

  @doc false
  @spec normalize_transport_error(Exception.t()) :: H.Provider.error_reason()
  defdelegate normalize_transport_error(err), to: Errors

  @doc false
  @spec stream_close_watcher(pid(), reference(), ReqLLM.StreamResponse.t()) :: :ok
  defdelegate stream_close_watcher(parent, watcher_ref, stream_resp), to: StreamConsumer

  @impl true
  def stream_turn(config, request, emit)
      when is_map(config) and is_map(request) and is_function(emit, 1) do
    model_spec = Map.get(request, :model) || Map.get(request, "model") || Map.get(config, :model)

    config = if Map.has_key?(config, :accounts_mode), do: config, else: attempt_config(config)

    case Compatible.provider_for_model(config[:compatible_providers] || %{}, model_spec) do
      {_id, _provider, _model_id} = route -> stream_compatible(config, request, route, emit)
      nil -> stream_stock(config, request, model_spec, emit)
    end
  end

  @impl true
  def list_models(config) when is_map(config), do: Catalog.list_models(config)

  @impl true
  def list_all_stock_models(config) when is_map(config),
    do: {:ok, Catalog.list_all_stock_models(config)}

  defp stream_stock(config, request, model_spec, emit) do
    case Catalog.resolve_model(model_spec, config) do
      {:ok, %LLMDB.Model{provider: :openai_codex} = model}
      when config.accounts_mode == :managed ->
        CodexPool.stream_turn(config, request, model, emit, %{
          build_inputs: &RequestOpts.build_req_llm_inputs/1,
          build_stream_opts: &RequestOpts.build_stream_opts/5,
          start_stream: &RequestOpts.start_stream/4,
          consume_stream: &StreamConsumer.consume_stream/4
        })

      {:ok, %LLMDB.Model{} = model} ->
        settings = Settings.read(config)
        {req_context, req_tools} = RequestOpts.build_req_llm_inputs(request)
        req_context = RequestOpts.omit_openrouter_details(req_context, model.provider)

        with {:ok, stream_opts} <-
               RequestOpts.build_stream_opts(config, request, model, req_tools, settings),
             {:ok, stream} <- RequestOpts.start_stream(config, model, req_context, stream_opts) do
          StreamConsumer.consume_stream(stream, model, config, emit)
        else
          {:error, reason} -> {:error, Errors.normalize_error(reason)}
        end

      {:error, reason} ->
        {:error, Errors.normalize_error(reason)}
    end
  end

  defp stream_compatible(config, request, {id, provider, model_id}, emit) do
    with %LLMDB.Model{} = model <- provider.models[model_id] || :unknown_model,
         {:ok, %{api_key: key}} <- H.Accounts.resolve_api_key(config[:accounts], id) do
      {context, opts} = RequestOpts.build_compatible_opts(config, request, model, provider, key)

      with {:ok, stream} <- CompatibleChat.stream(model, context, opts) do
        # The fixed codec tag is never the public provider or billing identity.
        StreamConsumer.consume_stream(stream, model, config, fn
          %{type: :start} = event -> emit.(%{event | provider: id, model: model_id})
          event -> emit.(event)
        end)
      else
        {:error, _} -> {:error, Errors.normalize_error(:chat_stream_failed)}
      end
    else
      :unknown_model ->
        {:error,
         %{
           code: "invalid_model",
           message: "Model is not registered for this provider",
           retryable: false
         }}

      :not_configured ->
        {:error,
         %{
           code: "missing_provider_credential",
           message: "No daemon key for #{id}. Use /key set #{id} <alias>, then /continue.",
           retryable: false
         }}

      {:error, _} ->
        {:error,
         %{
           code: "provider_credentials_unavailable",
           message: "Daemon credential store unavailable",
           retryable: false
         }}
    end
  end
end
