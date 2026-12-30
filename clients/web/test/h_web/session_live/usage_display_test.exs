defmodule HWeb.SessionLive.UsageDisplayTest do
  use ExUnit.Case, async: true

  alias HWeb.SessionLive.UsageDisplay

  test "legacy usage cannot imply complete price or cache coverage" do
    details = UsageDisplay.details(%{"input_tokens" => 9, "cost" => 0.0})
    assert details.cost == "Cumulative legacy cost subtotal: $0.0000 USD (provenance unknown)"
    assert details.cache == "Cumulative cache usage unavailable"
    assert details.coverage == "Price/usage coverage unknown"
    assert UsageDisplay.details(nil).coverage == "Price/usage coverage unknown"
  end

  test "shows cumulative cost, cache and explicit coverage counters" do
    usage = %{
      "cost" => 0.125,
      "priced_cost" => 0.1,
      "reported_cost" => 0.025,
      "usage_count" => 10,
      "unaccounted_attempt_count" => 2,
      "cache_read_known_count" => 8,
      "cache_write_known_count" => 5,
      "cache_read_tokens" => 100,
      "cache_write_tokens" => 25,
      "priced_count" => 2,
      "reported_count" => 3,
      "unknown_price_count" => 1,
      "missing_usage_count" => 4,
      "coverage_incomplete" => true
    }

    details = UsageDisplay.details(usage)

    assert details.cost ==
             "Cumulative USD: $0.1000 model-priced estimate / $0.0250 provider-reported"

    assert UsageDisplay.details(%{usage | "cost" => 0.175}).cost =~
             "$0.0500 unclassified cost subtotal (including legacy)"

    assert details.cache ==
             "Cumulative cache: 100 read (8/10 known) / 25 write (5/10 known) tokens"

    assert details.coverage ==
             "Incomplete accepted-response price/usage coverage (observed failures counted separately): 2 priced, 3 reported, 1 unknown price, 4 missing/incomplete usage, 2 unaccounted attempts"

    assert UsageDisplay.details(%{usage | "coverage_incomplete" => false}).coverage =~
             "Complete accepted-response price/usage coverage"

    assert UsageDisplay.details(Map.delete(usage, "missing_usage_count")).coverage ==
             "Price/usage coverage unknown"
  end
end
