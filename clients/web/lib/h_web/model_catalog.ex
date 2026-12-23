defmodule HWeb.ModelCatalog do
  @moduledoc "Presentation of the daemon's model catalogue, not a source of billing data."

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

  defp icon("openai_codex"), do: "/assets/images/catalog/openai.svg"
  defp icon("google_vertex"), do: "/assets/images/catalog/google_vertex.svg"
  defp icon("meta-llama"), do: "/assets/images/catalog/meta.svg"
  defp icon("mistralai"), do: "/assets/images/catalog/mistral.svg"

  defp icon(id)
       when id in ~w(openai anthropic google deepseek openrouter ollama meta mistral qwen x-ai),
       do: "/assets/images/catalog/#{id}.svg"

  defp icon(_), do: nil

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

  def model_mark(model), do: mark(model.name || model.id)

  def auto?(%{id: @auto_id}), do: true
  def auto?(_), do: false

  def description(model) do
    if auto?(model) do
      "Automatically routes each request to a model selected by OpenRouter. The selected model and its capabilities can change."
    else
      "Actual quality, latency and tool reliability depend on the task; evaluate with your own workloads."
    end
  end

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

  defp rate(rates, key) when is_map(rates) do
    value = Map.get(rates, key, Map.get(rates, Atom.to_string(key)))

    if is_number(value) and value >= 0 do
      "$#{value}"
    else
      "unknown"
    end
  end

  defp rate(_, _), do: "unknown"

  defp mark(name) do
    letters =
      name
      |> String.split(~r/[^[:alnum:]]+/, trim: true)
      |> Enum.take(2)
      |> Enum.map_join(&(&1 |> String.first() |> String.upcase()))

    if letters == "", do: "?", else: letters
  end
end
