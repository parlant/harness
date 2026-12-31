defmodule HWeb.SessionLive.UsageDisplay do
  @moduledoc """
  Read-only presentation of cumulative conversation usage. Missing coverage fields
  in older documents are unknown, not evidence of complete billing data.
  """

  @doc "Formats token usage (`input` / `output`) with `k`/`m` compact suffixes, or `nil` when zero."
  @spec summary(term()) :: String.t() | nil
  def summary(usage) when is_map(usage) do
    input = usage["input_tokens"] || usage["input"] || 0
    output = usage["output_tokens"] || usage["output"] || 0
    total = usage["total_tokens"] || input + output

    if total == 0 and input == 0 and output == 0 do
      nil
    else
      "tokens: #{compact_token_count(input)} in / #{compact_token_count(output)} out"
    end
  end

  def summary(_), do: nil

  @doc "Returns cost, cache and coverage lines for a conversation usage document."
  @spec details(term()) :: map()
  def details(usage) when is_map(usage) do
    %{
      cost: cost_label(usage),
      cache: cache_label(usage),
      coverage: coverage_label(usage)
    }
  end

  def details(_), do: %{cost: nil, cache: nil, coverage: "Price/usage coverage unknown"}

  defp cost_label(%{"priced_cost" => priced, "reported_cost" => reported} = usage)
       when is_number(priced) and priced >= 0 and is_number(reported) and reported >= 0 do
    legacy = (usage["cost"] || 0.0) - priced - reported

    base =
      "Cumulative USD: $#{format_cost(priced)} model-priced estimate / $#{format_cost(reported)} provider-reported"

    if legacy > 0.000_000_01,
      do: base <> " / $#{format_cost(legacy)} unclassified cost subtotal (including legacy)",
      else: base
  end

  defp cost_label(%{"cost" => cost}) when is_number(cost) and cost >= 0 do
    "Cumulative legacy cost subtotal: $#{format_cost(cost)} USD (provenance unknown)"
  end

  defp cost_label(_), do: "Cumulative cost unavailable"

  defp format_cost(cost), do: :erlang.float_to_binary(cost * 1.0, decimals: 4)

  defp cache_label(usage) do
    read = usage["cache_read_tokens"]
    write = usage["cache_write_tokens"]

    read_known = usage["cache_read_known_count"]
    write_known = usage["cache_write_known_count"]
    count = usage["usage_count"]

    if valid_count?(read) and valid_count?(write) and valid_count?(read_known) and
         valid_count?(write_known) and valid_count?(count) do
      "Cumulative cache: #{read} read (#{read_known}/#{count} known) / " <>
        "#{write} write (#{write_known}/#{count} known) tokens"
    else
      "Cumulative cache usage unavailable"
    end
  end

  defp coverage_label(usage) do
    counts =
      Enum.map(
        ~w(priced_count reported_count unknown_price_count missing_usage_count),
        &usage[&1]
      )

    missed_attempts = usage["unaccounted_attempt_count"]

    if Enum.all?(counts, &valid_count?/1) and valid_count?(missed_attempts) and
         is_boolean(usage["coverage_incomplete"]) do
      [priced, reported, unknown_price, missing_usage] = counts

      status = if usage["coverage_incomplete"], do: "Incomplete", else: "Complete"

      "#{status} accepted-response price/usage coverage (observed failures counted separately): " <>
        "#{priced} priced, #{reported} reported, " <>
        "#{unknown_price} unknown price, #{missing_usage} missing/incomplete usage, " <>
        "#{missed_attempts} unaccounted attempts"
    else
      "Price/usage coverage unknown"
    end
  end

  defp valid_count?(value), do: is_integer(value) and value >= 0

  defp compact_token_count(n) when n >= 1_000_000, do: "#{div(n, 1_000_000)}m"
  defp compact_token_count(n) when n >= 1_000, do: "#{div(n, 1_000)}k"
  defp compact_token_count(n), do: to_string(n)
end
