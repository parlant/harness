defmodule HWeb.SessionLive.UsageDisplay do
  @moduledoc """
  Read-only presentation of cumulative conversation usage. Missing coverage fields
  in older documents are unknown, not evidence of complete billing data.
  """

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

  defp cost_label(%{"cost" => cost}) when is_number(cost) and cost >= 0 do
    "Cumulative known cost: $#{:erlang.float_to_binary(cost * 1.0, decimals: 4)} USD"
  end

  defp cost_label(_), do: "Cumulative cost unavailable"

  defp cache_label(usage) do
    read = usage["cache_read_tokens"]
    write = usage["cache_write_tokens"]

    if valid_count?(read) and valid_count?(write) do
      "Cumulative cache: #{read} read / #{write} write tokens"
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

    if Enum.all?(counts, &valid_count?/1) and is_boolean(usage["coverage_incomplete"]) do
      [priced, reported, unknown_price, missing_usage] = counts

      status = if usage["coverage_incomplete"], do: "Incomplete", else: "Complete"

      "#{status} price/usage coverage: #{priced} priced, #{reported} reported, " <>
        "#{unknown_price} unknown price, #{missing_usage} missing usage"
    else
      "Price/usage coverage unknown"
    end
  end

  defp valid_count?(value), do: is_integer(value) and value >= 0
end
