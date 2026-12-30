defmodule HWeb.ModelCatalog do
  @moduledoc """
  Presentation and merging of the daemon's stock, live, and staged custom
  provider/model catalogue (not a source of billing data).
  """

  @auto_id "openrouter:openrouter/auto"

  @providers %{
    "openai" =>
      {"OpenAI", "Direct access to OpenAI models using an API key.",
       "Direct API billing and model access depend on your OpenAI account."},
    "openai_codex" =>
      {"OpenAI Codex", "OpenAI models accessed through Codex device sign-in.",
       "Availability and usage limits depend on your account; this is not an API-key profile."},
    "anthropic" =>
      {"Anthropic", "Direct access to Claude models using an API key.",
       "Check your account's model access and current API pricing."},
    "google" =>
      {"Google AI", "Gemini models through the Google AI API.",
       "Model availability, limits and billing depend on your Google account and region."},
    "google_vertex" =>
      {"Google Vertex AI", "Gemini models through Google Cloud Vertex AI.",
       "Uses Google Cloud credentials and project configuration, not a key saved here."},
    "deepseek" =>
      {"DeepSeek", "Direct access to DeepSeek models using an API key.",
       "Check current pricing and availability before use."},
    "openrouter" =>
      {"OpenRouter",
       "A model router offering access to models from multiple providers with one API key.",
       "Routing, availability, privacy terms and prices vary by model and upstream provider."},
    "ollama" =>
      {"Ollama", "Models served by a local or configured Ollama instance.",
       "Local execution still has hardware and operating costs; capabilities depend on the model."}
  }

  @doc "Builds display metadata (name, description, evaluation note, mark, icon) for a provider."
  @spec provider(String.t(), [map()]) :: map()
  def provider(id, models) do
    {name, description, evaluation} =
      Map.get(@providers, id) ||
        {Enum.find_value(models, & &1[:provider_name]) || id,
         "Models supplied by this configured provider.",
         "Capabilities, privacy and pricing depend on the configured endpoint; verify with its operator."}

    %{
      id: id,
      name: name,
      description: description,
      evaluation: evaluation,
      mark: mark(name),
      icon: icon(id)
    }
  end

  @doc "Looks up provider display metadata in `providers`, falling back to `provider(id, [])`."
  @spec provider_meta([map()], String.t()) :: map()
  def provider_meta(providers, id) when is_list(providers) and is_binary(id) do
    Enum.find(providers, &(&1.id == id)) || provider(id, [])
  end

  @doc """
  Merges live picker models, full stock catalogue models, staged custom provider
  definitions, running custom provider IDs, and API-key profiles into sorted
  provider cards for the Settings catalogue.
  """
  @spec merge_providers(keyword()) :: [map()]
  def merge_providers(opts) when is_list(opts) do
    current_models = Keyword.get(opts, :current_models, [])
    stock_models = Keyword.get(opts, :stock_models, [])
    provider_catalog = Keyword.get(opts, :provider_catalog)
    provider_running = Keyword.get(opts, :provider_running, [])
    keys = Keyword.get(opts, :keys, [])
    codex_available? = Keyword.get(opts, :codex_available?, false)

    current_ids = MapSet.new(current_models, & &1.id)
    stock_by_id = Map.new(stock_models, &{&1.id, &1})

    # Preserve live availability and prefer its rates, but retain stock rates
    # when the picker projection omits them or supplies no rate map.
    current_models =
      Enum.map(current_models, fn model ->
        stock = Map.get(stock_by_id, model.id, %{})
        merged = Map.merge(stock, model)

        if is_nil(model[:price_per_million_tokens]) and is_map(stock[:price_per_million_tokens]),
          do: Map.put(merged, :price_per_million_tokens, stock.price_per_million_tokens),
          else: merged
      end)

    staged_custom = if provider_catalog, do: provider_catalog.providers, else: %{}

    staged_models =
      Enum.flat_map(staged_custom, fn {id, raw} ->
        staged_provider_models(id, raw)
      end)

    groups =
      (current_models ++ stock_models ++ staged_models)
      |> Enum.uniq_by(& &1.id)
      |> Enum.group_by(& &1.provider)

    ids =
      (Map.keys(groups) ++
         Map.keys(staged_custom) ++
         provider_running ++
         Enum.map(keys, & &1.provider) ++
         if(codex_available?, do: ["openai_codex"], else: []))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(ids, fn id ->
      models = Map.get(groups, id, []) |> Enum.sort_by(&(&1.name || &1.id))
      staged = Map.get(staged_custom, id)
      running? = id in provider_running
      custom? = not is_nil(staged) or running?

      meta =
        case staged do
          %{"name" => name} when is_binary(name) and name != "" ->
            provider(id, [%{provider_name: name} | models])

          _ ->
            provider(id, models)
        end

      Map.merge(meta, %{
        models: models,
        current_ids: current_ids,
        profile: Enum.find(keys, &(&1.provider == id)),
        custom?: custom?,
        staged?: not is_nil(staged),
        running?: running?,
        pending_removal?: running? and is_nil(staged)
      })
    end)
  end

  @doc "Returns the SVG asset path for a model's provider (including OpenRouter upstream prefixes), or `nil`."
  @spec model_icon(map()) :: String.t() | nil
  def model_icon(model) do
    provider =
      if model.provider == "openrouter" do
        case String.split(model.id, ":", parts: 2) do
          [_, "openrouter/auto"] -> "openrouter"
          [_, id] -> id |> String.split("/", parts: 2) |> hd()
          _ -> nil
        end
      else
        model.provider
      end

    icon(provider)
  end

  @doc "Returns a short 1-2 uppercase letter fallback monogram for a model."
  @spec model_mark(map()) :: String.t()
  def model_mark(model), do: mark(model.name || model.id)

  @doc "Returns `true` when `model` is the dynamic OpenRouter auto-router."
  @spec auto?(map()) :: boolean()
  def auto?(%{id: @auto_id}), do: true
  def auto?(_), do: false

  @doc "Returns a concise capability disclaimer for `model`."
  @spec description(map()) :: String.t()
  def description(model) do
    if auto?(model) do
      "Automatically routes each request to a model selected by OpenRouter. The selected model and its capabilities can change."
    else
      "Actual quality, latency and tool reliability depend on the task; evaluate with your own workloads."
    end
  end

  @doc "Formats input/output USD rates per million tokens for `model`."
  @spec price(map()) :: String.t()
  def price(model) do
    if auto?(model) do
      "Variable — depends on the routed model; check OpenRouter pricing."
    else
      rates = model[:price_per_million_tokens]
      input = rate(rates, :input)
      output = rate(rates, :output)
      "Input #{input} · output #{output} per million tokens"
    end
  end

  defp staged_provider_models(provider_id, %{"name" => provider_name, "models" => models})
       when is_map(models) do
    Enum.map(models, fn {model_id, spec} ->
      %{
        id: "#{provider_id}:#{model_id}",
        provider: provider_id,
        provider_name: provider_name,
        name: spec["name"] || model_id,
        context_window: spec["context_window"],
        max_output_tokens: spec["max_output_tokens"],
        supports_tools: true,
        supports_reasoning: spec["supports_reasoning"] == true,
        supports_images: spec["supports_images"] == true,
        price_per_million_tokens: normalize_rates(spec["price_per_million_tokens"])
      }
    end)
  end

  defp staged_provider_models(_, _), do: []

  defp normalize_rates(rates) when is_map(rates) do
    H.Schema.extract_fields(rates, [
      {:input, omit_nil: true},
      {:output, omit_nil: true},
      {:cache_read, omit_nil: true},
      {:cache_write, omit_nil: true},
      {:reasoning, omit_nil: true}
    ])
  end

  defp normalize_rates(_), do: nil

  defp icon("openai_codex"), do: "/assets/images/catalog/openai.svg"
  defp icon("google_vertex"), do: "/assets/images/catalog/google_vertex.svg"
  defp icon("meta-llama"), do: "/assets/images/catalog/meta.svg"
  defp icon("mistralai"), do: "/assets/images/catalog/mistral.svg"

  defp icon(id)
       when id in ~w(openai anthropic google deepseek openrouter ollama meta mistral qwen x-ai),
       do: "/assets/images/catalog/#{id}.svg"

  defp icon(_), do: nil

  defp rate(rates, key) when is_map(rates) and is_atom(key) do
    value = Map.get(rates, key)

    if is_number(value) and value >= 0 do
      "$#{value}"
    else
      "unknown"
    end
  end

  defp rate(_, _), do: "unknown"

  defp mark(name) do
    name
    |> String.split(~r/[^[:alnum:]]+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join(&(&1 |> String.first() |> String.upcase()))
    |> case do
      "" -> "?"
      letters -> letters
    end
  end
end
