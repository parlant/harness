# Run with: MIX_DEPS_PATH=... MIX_BUILD_PATH=... mix run --no-start scripts/benchmarks/catalogue_ranker.exs
# This measures cold per-request tokenization + corpus statistics + ranking, not
# tool callbacks/schema validation, snapshot construction, or production latency.
alias H.CodeMode.Catalogue.Ranker

IO.puts(
  "Elixir #{System.version()} / OTP #{System.otp_release()} / schedulers #{System.schedulers_online()}"
)

IO.puts("records,queries,matches,cold_elapsed_us,indexed_elapsed_us")

for count <- [10, 100, 1000, 10_000] do
  documents =
    for index <- 1..count do
      family = rem(index, 10)

      %{
        "id" => "synthetic.item_#{index}",
        "aliases" => ["item#{index}"],
        "tags" => ["family#{family}"],
        "summary" => "Inspect document buffers in family#{family}",
        "description" => "Return stored object contents without modification",
        "input_schema" => %{
          "properties" => %{"object_id" => %{"description" => "Stored document identifier"}}
        }
      }
    end

  queries =
    for query <- ["family7", "object_id", "stored contents", "synthetic.item_1", "no_match_zz"] do
      {:ok, parsed} = Ranker.query(query)
      parsed
    end

  # One warm-up, then five identical suites; count results to make the work visible.
  Enum.each(queries, &Ranker.rank(documents, &1))

  {elapsed, matches} =
    :timer.tc(fn ->
      for _ <- 1..5, query <- queries, reduce: 0 do
        count -> count + length(Ranker.rank(documents, query))
      end
    end)

  indexed = Enum.map(documents, &Ranker.index/1)
  {indexed_elapsed, ^matches} = :timer.tc(fn ->
    for _ <- 1..5, query <- queries, reduce: 0 do
      count -> count + length(Ranker.rank_indexed(indexed, query))
    end
  end)
  IO.puts("#{count},25,#{matches},#{elapsed},#{indexed_elapsed}")
end
