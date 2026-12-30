defmodule H.Session.Subagents.ModelGuidance do
  @moduledoc false

  @max_suggestions 5
  @max_description_bytes 1_800
  @max_list 20
  @max_error_candidates 3

  # Runtime catalog facts, never a quality benchmark, credential grant or routing rule.
  def hint(parent_model, provider, config) do
    if function_exported?(provider, :list_models, 1),
      do: suggestions(provider.list_models(config), parent_model),
      else: ""
  end

  def enrich(specs, parent_model, provider, config) do
    if Enum.any?(specs, &(&1.name == "subagent")) do
      append_hint(specs, hint(parent_model, provider, config))
    else
      specs
    end
  end

  def append_hint(specs, ""), do: specs

  def append_hint(specs, guidance) do
    Enum.map(specs, fn
      %{name: "subagent"} = spec -> %{spec | description: spec.description <> guidance}
      spec -> spec
    end)
  end

  def list(provider, config, query) do
    models = available_models(provider, config)
    query = if is_binary(query), do: String.downcase(String.trim(query)), else: ""

    matches =
      models
      |> Enum.filter(&(query == "" or String.contains?(String.downcase(&1.id), query)))
      |> Enum.sort_by(& &1.id)

    lines = matches |> Enum.take(@max_list) |> Enum.map(&describe/1)

    header =
      "Available tool-capable provider:model IDs (#{length(matches)} matches; showing #{length(lines)}). " <>
        "Prices are catalog USD per 1M input/output tokens, not quotes; unknown means unpriced. " <>
        "Proficiency is not benchmarked: reasoning support and context size are capability indicators, not quality ratings."

    suffix = if length(matches) > @max_list, do: "\nRefine with query to see more.", else: ""
    header <> "\n" <> Enum.join(lines, "\n") <> suffix
  end

  def validate(model, provider, config) do
    models = catalog(provider, config)

    case Enum.find(models, &(is_map(&1) and &1[:id] == model)) do
      %{unavailable_reason: reason} when is_binary(reason) ->
        {:error, "unavailable_model",
         "Subagent model #{inspect(model)} is unavailable: #{reason}. The child was not started."}

      %{supports_tools: false} ->
        {:error, "invalid_model",
         "Subagent model #{inspect(model)} does not support tools; the child was not started."}

      nil ->
        validate_unlisted(model, provider, config, models)

      _ ->
        :ok
    end
  end

  defp validate_unlisted(model, provider, config, models) do
    # ReqLLM can resolve explicit models absent from the curated picker; do not
    # reject those solely because the available catalog is a partial listing.
    resolvable? =
      provider == H.Provider.ReqLLM and
        (compatible_model?(model, config) or
           match?({:ok, _}, H.Provider.ReqLLM.Catalog.resolve_model(model, config)))

    if resolvable? do
      :ok
    else
      ids =
        models
        |> Enum.filter(
          &(is_map(&1) and is_binary(&1[:id]) and byte_size(&1.id) <= 128 and
              &1[:supports_tools] == true and is_nil(&1[:unavailable_reason]))
        )
        |> Enum.map(& &1.id)
        |> Enum.uniq()
        |> Enum.sort_by(&candidate_rank(model, &1))
        |> Enum.take(@max_error_candidates)

      suggestion = if ids == [], do: "", else: " Similar available IDs: #{Enum.join(ids, ", ")}."

      {:error, "invalid_model",
       "Unknown subagent model #{inspect(model)}. Use an exact provider:model ID (not model:provider); call subagent with mode=models and optional query to discover choices.#{suggestion} The child was not started."}
    end
  end

  defp candidate_rank(model, id) do
    parts = String.split(model, ":", parts: 2)

    reversed? =
      case parts do
        [name, provider] -> id == provider <> ":" <> name
        _ -> false
      end

    same_provider? =
      case parts do
        [provider, _] -> String.starts_with?(id, provider <> ":")
        _ -> false
      end

    {not reversed?, not same_provider?, -String.jaro_distance(model, id), id}
  end

  defp compatible_model?(model, config) do
    case H.Provider.Compatible.provider_for_model(config[:compatible_providers] || %{}, model) do
      {_, provider, id} -> is_map_key(provider.models, id)
      nil -> false
    end
  end

  defp catalog(provider, config) do
    if function_exported?(provider, :list_models, 1) do
      case provider.list_models(config) do
        models when is_list(models) -> models
        _ -> []
      end
    else
      []
    end
  end

  defp available_models(provider, config) do
    catalog(provider, config)
    |> Enum.filter(
      &(is_map(&1) and is_binary(&1[:id]) and byte_size(&1.id) <= 128 and
          &1[:supports_tools] == true and is_nil(&1[:unavailable_reason]))
    )
    |> Enum.uniq_by(& &1.id)
  end

  defp describe(model) do
    {input, output} = price(model) || {"unknown", "unknown"}
    reasoning = if model[:supports_reasoning] == true, do: "yes", else: "unknown/no"

    context =
      if is_integer(model[:context_window]),
        do: Integer.to_string(model.context_window),
        else: "unknown"

    "#{model.id} | USD/1M in=#{input} out=#{output} | proficiency=unrated | reasoning=#{reasoning} | context=#{context} tokens"
  end

  defp suggestions(models, parent_model) when is_list(models) do
    parent = Enum.find(models, &(is_map(&1) and &1[:id] == parent_model))
    parent_price = if parent, do: price(parent)

    candidates =
      models
      |> Enum.filter(fn model ->
        is_map(model) and is_binary(model[:id]) and model.id != parent_model and
          model[:supports_tools] == true and is_nil(model[:unavailable_reason])
      end)
      |> Enum.uniq_by(& &1.id)

    priced = Enum.filter(candidates, &(price(&1) != nil))

    {label, ranked} =
      case parent_price do
        {input, output} when is_number(input) and is_number(output) ->
          cheaper =
            Enum.filter(priced, fn model ->
              {other_input, other_output} = price(model)

              other_input <= input and other_output <= output and
                (other_input < input or other_output < output)
            end)

          {"Available tool-capable models with lower published input and output prices", cheaper}

        nil ->
          {"Available tool-capable alternatives (not verified cheaper than the parent)",
           priced ++ Enum.reject(candidates, &(price(&1) != nil))}
      end

    provider_prefix = parent_model |> to_string() |> String.split(":", parts: 2) |> hd()
    available_bytes = @max_description_bytes - byte_size(H.Tools.Subagent.description())

    ids =
      ranked
      |> Enum.sort_by(fn model ->
        {input, output} = price(model) || {1.0e99, 1.0e99}

        {not String.starts_with?(model.id, provider_prefix <> ":"), input + output, input,
         model.id}
      end)
      |> Enum.filter(&(byte_size(&1.id) <= 128))
      |> Enum.take(@max_suggestions)
      |> Enum.map(& &1.id)

    case ids do
      [] ->
        ""

      _ ->
        text =
          " #{label}: #{Enum.join(ids, ", ")}. For prices and capability indicators, call subagent mode=models (optional query). Proficiency is not benchmarked."

        if byte_size(text) <= available_bytes, do: text, else: ""
    end
  end

  defp suggestions(_, _), do: ""

  defp price(%{price_per_million_tokens: %{input: input, output: output}})
       when is_number(input) and input >= 0 and is_number(output) and output >= 0,
       do: {input, output}

  defp price(_), do: nil
end
