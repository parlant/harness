defmodule H.Provider.ReqLLM.Catalog do
  @moduledoc """
  Model catalog curation, `LLMDB` lookup, Gemini/Vertex synchronous limit
  normalization, and default model selection for `H.Provider.ReqLLM`.
  """

  alias H.Credentials
  alias H.Provider.{CodexModels, Compatible, ModelDiscovery, Settings}

  @default_providers [:openai, :openai_codex, :anthropic, :google_vertex, :google, :deepseek]
  @stock_providers @default_providers ++ [:openrouter, :ollama]

  @curated_model_ids %{
    openai: [
      "gpt-5.4",
      "gpt-5.4-mini",
      "gpt-5.3-codex",
      "gpt-5.4-pro",
      "gpt-6.2-sol",
      "gpt-6.2-astra",
      "gpt-6.3-astra"
    ],
    anthropic: [
      "claude-sonnet-5-5",
      "claude-opus-5-5",
      "claude-haiku-5-5",
      "claude-fable-5-2",
      "claude-sonnet-4-6",
      "claude-opus-4-8"
    ],
    google_vertex: [
      "gemini-4-neon",
      "gemini-4-hydrogen",
      "gemini-4-carbon",
      "gemini-4-argon",
      "gemini-3.8-flash"
    ],
    google: [
      "gemini-4-neon",
      "gemini-4-hydrogen",
      "gemini-4-carbon",
      "gemini-4-argon",
      "gemini-3.8-flash"
    ],
    deepseek: [
      "deepseek-v4-pro",
      "deepseek-flash"
    ]
  }

  @doc "Lists configured stock and OpenAI-compatible models for `config`."
  @spec list_models(map()) :: [map()]
  def list_models(config) when is_map(config) do
    stock_models(config) ++ compatible_models(config)
  end

  @doc """
  Lists the bounded stock catalog, independent of provider selection and model
  overrides. Codex entries may include a sanitized availability annotation.
  """
  @spec list_all_stock_models(map()) :: [map()]
  def list_all_stock_models(config) when is_map(config) do
    overlay = ModelDiscovery.snapshot(config[:model_discovery])
    models = Enum.flat_map(@stock_providers, &models_for_provider(&1, overlay))

    models =
      case codex_unavailable_reason(config, Settings.read(config)) do
        nil -> models
        reason -> Enum.map(models, &mark_codex_unavailable(&1, reason))
      end

    Enum.sort_by(models, & &1.id)
  end

  @doc """
  Selects the default `"provider:model_id"` for `config`, falling back to
  `"openai:gpt-5.4"` when no configured candidate is available.
  """
  @spec default_model(map()) :: String.t()
  def default_model(config \\ %{}) when is_map(config) do
    settings = Settings.read(config)

    case Map.get(config, :default_model) || Application.get_env(:harness, :default_model) ||
           settings["default_model"] do
      model when is_binary(model) and model != "" ->
        model

      _ ->
        case Enum.find(default_candidates(config, settings), fn model ->
               (is_list(config[:models]) or model.id != "openrouter:openrouter/auto") and
                 not Map.has_key?(model, :unavailable_reason)
             end) do
          %{id: id} -> id
          nil -> "openai:gpt-5.4"
        end
    end
  end

  @doc "Returns the context window token limit for `model_spec`, or `nil` if unknown."
  @spec context_window(term(), map()) :: pos_integer() | nil
  def context_window(model_spec, config \\ %{}) do
    model =
      case Compatible.provider_for_model(config[:compatible_providers] || %{}, model_spec) do
        {_, provider, id} ->
          provider.models[id]

        nil ->
          case resolve_model(model_spec, config) do
            {:ok, model} -> model
            _ -> nil
          end
      end

    get_nested(model, [:limits, :context])
  end

  @doc "Resolves `model_spec` against discovery/override overlays and bundled `LLMDB` metadata."
  @spec resolve_model(term(), map()) :: {:ok, LLMDB.Model.t()} | {:error, term()}
  def resolve_model(model_spec, config \\ %{}) do
    case overlay_model(model_spec, ModelDiscovery.snapshot(config[:model_discovery])) do
      %LLMDB.Model{} = model -> {:ok, model}
      nil -> resolve_bundled_model(model_spec)
    end
  end

  @doc "Safely traverses a nested map or struct path (atom or string keys) without creating atoms."
  @spec get_nested(term(), [atom() | String.t()]) :: term()
  def get_nested(nil, _keys), do: nil
  def get_nested(val, []), do: val

  def get_nested(map, [key | rest]) when is_map(map) do
    next =
      case Map.fetch(map, key) do
        {:ok, val} ->
          val

        :error ->
          if is_atom(key), do: Map.get(map, Atom.to_string(key)), else: nil
      end

    get_nested(next, rest)
  end

  def get_nested(_, _), do: nil

  defp stock_models(config) do
    case Map.get(config, :models) do
      list when is_list(list) ->
        list
        |> Enum.map(&project_model/1)
        |> Enum.sort_by(& &1.id)

      nil ->
        fetch_stock_models(
          config,
          Settings.read(config),
          ModelDiscovery.snapshot(config[:model_discovery])
        )
    end
  end

  # Discovery is additive; background refresh must not select a new default.
  defp default_candidates(%{models: models} = config, _settings) when is_list(models),
    do: stock_models(config)

  defp default_candidates(config, settings), do: fetch_stock_models(config, settings, {%{}, %{}})

  defp resolve_bundled_model(nil), do: {:error, {:invalid_model, "model is required"}}

  defp resolve_bundled_model("openrouter:openrouter/auto"), do: ReqLLM.model(openrouter_auto())

  defp resolve_bundled_model("google:" <> id) do
    case google_model(id) do
      %LLMDB.Model{} = model -> ReqLLM.model(model)
      nil -> ReqLLM.model(%{provider: :google, id: id})
    end
  end

  defp resolve_bundled_model("google_vertex:" <> id) do
    case vertex_model(id) do
      %LLMDB.Model{} = model -> ReqLLM.model(model)
      nil -> ReqLLM.model(%{provider: :google_vertex, id: id})
    end
  end

  defp resolve_bundled_model("google-vertex:" <> id),
    do: resolve_bundled_model("google_vertex:" <> id)

  defp resolve_bundled_model("openai-codex:" <> id),
    do: resolve_bundled_model("openai_codex:" <> id)

  defp resolve_bundled_model("openai_codex:" <> id) do
    case Enum.find(CodexModels.list(), &(&1.id == id)) do
      %LLMDB.Model{} = model -> ReqLLM.model(model)
      nil -> ReqLLM.model("openai_codex:" <> id)
    end
  end

  defp resolve_bundled_model(model_spec), do: ReqLLM.model(model_spec)

  defp overlay_model(spec, {cached, overrides}) when is_binary(spec) do
    with [provider_name, id] <- String.split(spec, ":", parts: 2),
         provider when not is_nil(provider) <- normalize_provider_name(provider_name),
         %{} = row <- overlay_row(provider, id, cached, overrides),
         {:ok, model} <- build_overlay_model(provider, id, row) do
      model
    else
      _ -> nil
    end
  end

  defp overlay_model(_, _), do: nil

  defp overlay_row(provider, id, cached, overrides) do
    remote = get_in(cached, [provider, id])
    local = get_in(overrides, [provider, id])
    if remote || local, do: Map.merge(remote || %{}, local || %{})
  end

  defp build_overlay_model(provider, id, row) do
    bundled =
      case provider do
        :openai_codex -> Enum.find(CodexModels.list(), &(&1.id == id))
        :openrouter when id == "openrouter/auto" -> openrouter_auto()
        :google -> google_model(id)
        :google_vertex -> vertex_model(id)
        _ -> lookup_llmdb_model(provider, id)
      end

    base =
      bundled ||
        %LLMDB.Model{
          provider: provider,
          id: id,
          name: id,
          extra:
            case provider do
              :openai -> %{wire: %{protocol: "openai_responses"}}
              :anthropic -> %{h_discovered: true}
              _ -> nil
            end,
          capabilities: %{
            chat: true,
            streaming: %{text: true, tool_calls: true},
            tools: %{enabled: true}
          }
        }

    limits =
      Enum.reduce([context: "context", output: "output"], base.limits || %{}, fn {key, field},
                                                                                 acc ->
        if Map.has_key?(row, field), do: Map.put(acc, key, row[field]), else: acc
      end)

    caps =
      Enum.reduce([tools: "tools", reasoning: "reasoning"], base.capabilities || %{}, fn {key,
                                                                                          field},
                                                                                         acc ->
        if Map.has_key?(row, field) do
          Map.update(acc, key, %{enabled: row[field]}, &Map.put(&1, :enabled, row[field]))
        else
          acc
        end
      end)

    extra =
      if Map.has_key?(row, "responses_lite") do
        meta = base.extra || %{}
        codex = get_nested(meta, [:openai_codex]) || %{}
        Map.put(meta, :openai_codex, Map.put(codex, :use_responses_lite, row["responses_lite"]))
      else
        base.extra
      end

    caps =
      case row["thinking_types"] do
        [_ | _] = types ->
          Map.update(
            caps,
            :reasoning,
            %{enabled: true, thinking: %{types: types}},
            fn reasoning ->
              Map.put(reasoning, :thinking, %{types: types})
            end
          )

        _ ->
          caps
      end

    {cost, pricing} = merge_flat_rates(base, row)

    modalities =
      if Map.has_key?(row, "images") do
        Map.put(
          base.modalities || %{output: [:text]},
          :input,
          if(row["images"], do: [:text, :image], else: [:text])
        )
      else
        base.modalities
      end

    model = %{
      base
      | name: row["name"] || base.name,
        limits: limits,
        capabilities: caps,
        extra: extra,
        cost: cost,
        pricing: pricing,
        modalities: modalities
    }

    model =
      if provider in [:google, :google_vertex], do: synchronous_gemini_limits(model), else: model

    ReqLLM.model(model)
  end

  # Replace only an unambiguous flat USD rate. Keep conditional rates from
  # the bundled snapshot; a scalar cannot represent a context or modality tier.
  defp merge_flat_rates(model, row) do
    rates =
      for meter <- [:input, :output, :cache_read, :cache_write],
          field = "#{meter}_price",
          Map.has_key?(row, field),
          do: {meter, row[field]}

    if rates == [] or get_nested(model.pricing, [:currency]) not in [nil, "USD"] do
      {model.cost, model.pricing}
    else
      pricing = model.pricing || %{currency: "USD"}
      components = get_nested(pricing, [:components]) || []

      {cost, components} =
        Enum.reduce(rates, {model.cost || %{}, components}, fn {meter, rate},
                                                               {cost, components} ->
          id = "token.#{meter}"
          meter_name = "#{meter}_tokens"

          {same, other} =
            Enum.split_with(components, fn component ->
              cid = get_nested(component, [:id]) || ""

              cid == id or String.starts_with?(cid, id <> ".") or
                get_nested(component, [:meter]) == meter_name
            end)

          if same == [] or
               (match?([_], same) and get_nested(hd(same), [:id]) == id and
                  is_nil(get_nested(hd(same), [:applies_when]))) do
            component = %{
              id: id,
              kind: "token",
              meter: meter_name,
              role: "rate",
              unit: "token",
              per: 1_000_000,
              rate: rate
            }

            {Map.put(cost, meter, rate), [component | other]}
          else
            {cost, components}
          end
        end)

      {cost, pricing |> Map.delete("components") |> Map.put(:components, components)}
    end
  end

  defp models_for_provider(provider, {cached, overrides}) do
    ids = Enum.uniq(Map.keys(cached[provider] || %{}) ++ Map.keys(overrides[provider] || %{}))

    discovered =
      for id <- ids,
          {:ok, model} <- [
            build_overlay_model(provider, id, overlay_row(provider, id, cached, overrides))
          ],
          into: %{},
          do: {"#{provider}:#{id}", project_model(model)}

    bundled = curated_models_for_provider(provider)

    Enum.map(bundled, &Map.get(discovered, &1.id, &1)) ++
      (discovered
       |> Map.drop(Enum.map(bundled, & &1.id))
       |> Map.values()
       |> Enum.sort_by(& &1.id))
  end

  # Internal catalog resolution

  defp google_model(id) do
    case lookup_llmdb_model(:google, id) do
      %LLMDB.Model{} = model -> synchronous_gemini_limits(model)
      nil -> nil
    end
  end

  defp vertex_model(id) do
    case lookup_llmdb_model(:google_vertex, id) do
      %LLMDB.Model{} = model -> synchronous_gemini_limits(model)
      nil -> if model = google_model(id), do: %{model | provider: :google_vertex}
    end
  end

  # The Developer API catalog can advertise long-decode limits; H uses
  # ordinary synchronous streams, not long-decode continuation. Neon's
  # catalog entry has the long-decode limit but omits the synchronous one.
  defp synchronous_gemini_limits(%LLMDB.Model{} = model) do
    cap =
      get_nested(model.extra, [:default_synchronous_output_limit]) ||
        if(model.id == "gemini-4-neon", do: 65_536)

    case get_nested(model.limits, [:output]) do
      output when is_integer(cap) and cap > 0 and is_integer(output) and output > cap ->
        put_in(model.limits.output, cap)

      _ ->
        model
    end
  end

  defp compatible_models(config) do
    selected = config[:provider]
    stored = if config[:accounts], do: H.Accounts.key_providers(config.accounts), else: []
    stored = if is_list(stored), do: stored, else: []

    for {id, provider} <- Enum.sort(config[:compatible_providers] || %{}),
        is_nil(selected) or selected == id,
        {_id, model} <- Enum.sort(provider.models) do
      entry =
        model
        |> project_model()
        |> Map.merge(%{
          id: "#{id}:#{model.id}",
          provider: id,
          provider_name: provider.name,
          supports_images: :image in model.modalities.input,
          price_per_million_tokens: model.cost
        })

      if id in stored,
        do: entry,
        else: Map.put(entry, :unavailable_reason, "API key required (/key set #{id} <alias>)")
    end
  end

  defp fetch_stock_models(config, settings, overlay) do
    models =
      config
      |> resolve_target_providers(settings)
      |> Enum.flat_map(&models_for_provider(&1, overlay))

    if Enum.any?(models, &(&1.provider == "openai_codex")) do
      case codex_unavailable_reason(config, settings) do
        nil -> models
        reason -> Enum.map(models, &mark_codex_unavailable(&1, reason))
      end
    else
      models
    end
  end

  defp codex_unavailable_reason(config, settings) do
    case resolve_codex_status(config, settings) do
      :signed_in -> pool_unavailable_reason(config[:codex_account_policy])
      :alias_mismatch -> "Codex pool aliases do not match accounts (extensions.json)"
      :sign_in_required -> "Codex sign-in required (/login)"
      {:error, _} -> "Codex account store unavailable"
    end
  end

  defp resolve_codex_status(config, settings) do
    policy = config[:codex_account_policy]
    accounts = config[:accounts]

    if not is_nil(policy) or (not is_nil(accounts) and H.Accounts.configured?(accounts)) do
      H.Accounts.codex_status(accounts, get_in(policy, [:sources]))
    else
      opts = Keyword.put(Map.get(config, :credentials_opts, []), :settings, settings)
      if Credentials.configured?(:openai_codex, opts), do: :signed_in, else: :sign_in_required
    end
  end

  defp pool_unavailable_reason(%{module: mod, sources: sources})
       when is_atom(mod) and is_list(sources) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :unavailable, 2) and
         safe_policy_call(mod, :order, ["openai_codex:gpt-6.2-sol", sources]) == [] do
      case safe_policy_call(mod, :unavailable, ["openai_codex:gpt-6.2-sol", sources]) do
        %{summary: summary} when is_binary(summary) ->
          sanitize_reason(summary)

        %{summary: nil} ->
          nil

        %{message: message} when is_binary(message) ->
          sanitize_reason(message)

        _ ->
          nil
      end
    else
      nil
    end
  end

  defp pool_unavailable_reason(_), do: nil

  defp sanitize_reason(val) when is_binary(val) do
    val
    |> Credentials.sanitize()
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      str -> String.slice(str, 0, 200)
    end
  end

  defp safe_policy_call(mod, fun, args) do
    apply(mod, fun, args)
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp mark_codex_unavailable(%{provider: "openai_codex"} = model, reason),
    do: Map.put(model, :unavailable_reason, reason)

  defp mark_codex_unavailable(model, _reason), do: model

  defp resolve_target_providers(config, settings) do
    case Map.get(config, :provider) do
      nil ->
        cred_opts = Keyword.put(Map.get(config, :credentials_opts, []), :settings, settings)

        stored = if config[:accounts], do: H.Accounts.key_providers(config.accounts), else: []

        stored =
          if is_list(stored),
            do: Enum.flat_map(stored, fn id -> List.wrap(normalize_provider_name(id)) end),
            else: []

        configured = Enum.uniq(Credentials.configured_providers(cred_opts) ++ stored)

        cond do
          config[:codex_account_policy] ||
              (config[:accounts] && H.Accounts.configured?(config.accounts)) ->
            Enum.uniq([:openai_codex | configured])

          configured == [] ->
            @default_providers

          true ->
            configured
        end

      provider when is_atom(provider) ->
        [provider]

      provider when is_binary(provider) ->
        case normalize_provider_name(provider) do
          nil -> []
          atom -> [atom]
        end
    end
  end

  defp normalize_provider_name("openai-codex"), do: :openai_codex
  defp normalize_provider_name("openai"), do: :openai
  defp normalize_provider_name("anthropic"), do: :anthropic
  defp normalize_provider_name("google_vertex"), do: :google_vertex
  defp normalize_provider_name("google-vertex"), do: :google_vertex
  defp normalize_provider_name("google"), do: :google
  defp normalize_provider_name("deepseek"), do: :deepseek
  defp normalize_provider_name("openrouter"), do: :openrouter
  defp normalize_provider_name("ollama"), do: :ollama

  defp normalize_provider_name(other) when is_binary(other) do
    Enum.find(@default_providers, &(Atom.to_string(&1) == other))
  end

  # The upstream entry's negative price is a sentinel, not a rate, and its
  # advertised maximum context is not a guarantee for the selected model.
  # Construct a chat model without pricing or fixed limits rather than using
  # the LLMDB entry's image-only execution metadata.
  defp openrouter_auto do
    %LLMDB.Model{
      id: "openrouter/auto",
      provider: :openrouter,
      name: "OpenRouter Auto",
      execution: %{
        text: %{
          supported: true,
          family: "openai_chat_compatible",
          wire_protocol: "openai_chat",
          path: "/chat/completions"
        }
      },
      modalities: %{input: [:text, :image], output: [:text]},
      capabilities: %{
        chat: true,
        streaming: %{text: true, tool_calls: true},
        tools: %{enabled: true},
        reasoning: %{enabled: true}
      }
    }
  end

  defp curated_models_for_provider(:openrouter) do
    models =
      :openrouter
      |> LLMDB.models()
      |> Enum.reject(&(&1.id == "openrouter/auto"))
      |> Enum.filter(&active_tool_chat_model?/1)
      |> Enum.sort_by(&{&1.release_date || "", &1.id}, :desc)
      |> Enum.take(10)
      |> Enum.map(&project_model/1)

    models ++ [project_model(openrouter_auto())]
  end

  defp curated_models_for_provider(:openai_codex) do
    Enum.map(CodexModels.list(), &project_model/1)
  end

  defp curated_models_for_provider(provider) do
    case Map.get(@curated_model_ids, provider) do
      ids when is_list(ids) ->
        ids
        |> Enum.flat_map(fn id ->
          model =
            case provider do
              :google -> google_model(id)
              :google_vertex -> vertex_model(id)
              _ -> lookup_llmdb_model(provider, id)
            end

          case model do
            %LLMDB.Model{} = m -> [project_model(m)]
            nil -> []
          end
        end)

      nil ->
        provider
        |> LLMDB.models()
        |> Enum.filter(&active_tool_chat_model?/1)
        |> Enum.sort_by(&{&1.release_date || "", &1.id}, :desc)
        |> Enum.take(10)
        |> Enum.map(&project_model/1)
    end
  end

  defp lookup_llmdb_model(provider, id) when is_atom(provider) and is_binary(id) do
    case LLMDB.model(provider, id, match: :exact) do
      {:ok, %LLMDB.Model{} = model} -> model
      _ -> nil
    end
  end

  defp active_tool_chat_model?(%LLMDB.Model{} = m) do
    caps = m.capabilities || %{}
    out_mod = get_nested(m.modalities, [:output])

    get_nested(caps, [:tools, :enabled]) == true and
      Map.get(caps, :chat) == true and
      m.deprecated != true and
      m.retired != true and
      (out_mod == [:text] or is_nil(out_mod))
  end

  defp project_model(%LLMDB.Model{} = model) do
    entry = %{
      id: "#{model.provider}:#{model.id}",
      provider: Atom.to_string(model.provider),
      name: model.name || model.id,
      context_window: get_nested(model.limits, [:context]),
      max_output_tokens: get_nested(model.limits, [:output]),
      supports_tools: get_nested(model.capabilities, [:tools, :enabled]) == true,
      supports_images: :image in (get_nested(model.modalities, [:input]) || []),
      supports_reasoning: get_nested(model.capabilities, [:reasoning, :enabled]) == true
    }

    # LLMDB prices are USD per million tokens; negative values are sentinels.
    prices =
      (model.cost || %{})
      |> Map.take([:input, :output, :cache_read, :cache_write, :reasoning])
      |> Enum.filter(fn {_, value} -> is_number(value) and value >= 0 end)
      |> Map.new()

    if map_size(prices) == 0, do: entry, else: Map.put(entry, :price_per_million_tokens, prices)
  end
end
