defmodule H.CodeMode.Catalogue.Ranker do
  @moduledoc false

  # Field-weighted lexical BM25. Corpus statistics are always computed after
  # authorization and namespace filtering. No fuzzy matching or query DSL.
  @weights [
    {"id", 40},
    {"aliases", 20},
    {"tags", 10},
    {"summary", 3},
    {"input_schema", 2},
    {"description", 1}
  ]

  def query(query) when is_binary(query) and byte_size(query) in 1..1024 do
    if String.valid?(query) do
      terms = tokens(query)

      if terms != [] and length(terms) <= 32 and Enum.all?(terms, &(byte_size(&1) <= 128)),
        do: {:ok, %{normalized: normalize(query), terms: Enum.uniq(terms)}},
        else: {:error, "query must contain 1..32 terms of at most 128 bytes"}
    else
      {:error, "query must be valid UTF-8"}
    end
  end

  def query(_), do: {:error, "query must be a string of 1..1024 bytes"}

  # Public only for synthetic corpus evaluation; documents are validated public
  # definitions. Returning IDs/scores here keeps benchmarks independent of tools.
  def rank(documents, query) do
    rank_indexed(Enum.map(documents, &index/1), query)
  end

  def rank_indexed(indexed, query) do
    count = length(indexed)
    average = Enum.reduce(indexed, 0, &(&1.length + &2)) / max(count, 1)

    frequencies =
      Map.new(query.terms, fn term ->
        {term, Enum.count(indexed, &Map.has_key?(&1.terms, term))}
      end)

    indexed
    |> Enum.map(fn doc -> {doc.id, score(doc, query, frequencies, {count, average})} end)
    |> Enum.filter(fn {_, score} -> score > 0 end)
    |> Enum.sort_by(fn {id, score} -> {-score, id} end)
  end

  def index(document) do
    terms =
      Enum.reduce(@weights, %{}, fn {field, weight}, acc ->
        document
        |> Map.get(field, "")
        |> text()
        |> tokens()
        |> Enum.reduce(acc, &Map.update(&2, &1, weight, fn n -> n + weight end))
      end)

    %{
      id: document["id"],
      aliases: Enum.map(Map.get(document, "aliases", []), &normalize/1),
      terms: terms,
      length: Enum.reduce(terms, 0, fn {_, count}, acc -> count + acc end)
    }
  end

  defp score(doc, query, frequencies, {count, average}) do
    exact =
      cond do
        normalize(doc.id) == query.normalized -> 10_000
        query.normalized in doc.aliases -> 5_000
        true -> 0
      end

    Enum.reduce(query.terms, exact, fn term, acc ->
      tf = Map.get(doc.terms, term, 0)
      df = frequencies[term]
      idf = :math.log(1 + (count - df + 0.5) / (df + 0.5))
      denominator = tf + 1.2 * (0.25 + 0.75 * doc.length / max(average, 1))
      acc + idf * tf * 2.2 / denominator
    end)
  end

  defp text(map) when is_map(map) do
    map
    |> Enum.sort()
    |> Enum.map_join(" ", fn {key, value} -> key <> " " <> text(value) end)
  end

  defp text(list) when is_list(list), do: Enum.map_join(list, " ", &text/1)
  defp text(value) when is_binary(value), do: value
  defp text(_), do: ""

  defp normalize(text) do
    text
    |> String.normalize(:nfkc)
    |> :string.casefold()
    |> :unicode.characters_to_binary()
    |> String.trim()
  end

  defp tokens(text) do
    text
    |> String.replace(~r/(\p{Ll})(\p{Lu})/u, "\\1 \\2")
    |> normalize()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
  end
end
