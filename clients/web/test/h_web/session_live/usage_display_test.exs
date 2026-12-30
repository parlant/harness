defmodule HWeb.SessionLive.UsageDisplayTest do
  use ExUnit.Case, async: true

  alias HWeb.SessionLive.UsageDisplay

  test "legacy usage cannot imply complete price or cache coverage" do
    details = UsageDisplay.details(%{"input_tokens" => 9, "cost" => 0.0})
    assert details.cost == "Cumulative known cost: $0.0000 USD"
    assert details.cache == "Cumulative cache usage unavailable"
    assert details.coverage == "Price/usage coverage unknown"
    assert UsageDisplay.details(nil).coverage == "Price/usage coverage unknown"
  end

  test "shows cumulative cost, cache and explicit coverage counters" do
    usage = %{
      "cost" => 0.125,
      "cache_read_tokens" => 100,
      "cache_write_tokens" => 25,
      "priced_count" => 2,
      "reported_count" => 3,
      "unknown_price_count" => 1,
      "missing_usage_count" => 4,
      "coverage_incomplete" => true
    }

    details = UsageDisplay.details(usage)
    assert details.cost == "Cumulative known cost: $0.1250 USD"
    assert details.cache == "Cumulative cache: 100 read / 25 write tokens"

    assert details.coverage ==
             "Incomplete price/usage coverage: 2 priced, 3 reported, 1 unknown price, 4 missing usage"

    assert UsageDisplay.details(%{usage | "coverage_incomplete" => false}).coverage =~
             "Complete price/usage coverage"

    assert UsageDisplay.details(Map.delete(usage, "missing_usage_count")).coverage ==
             "Price/usage coverage unknown"
  end
end
