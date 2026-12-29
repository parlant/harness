defmodule H.CodeMode.CatalogueRankerTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue.Ranker

  test "held-out parameter/docs retrieval and exact ID priority at four synthetic sizes" do
    for count <- [10, 100, 1000, 10_000] do
      documents = corpus(count)

      for {query, target} <- [
            {"highlighted region", "editor.target"},
            {"selection_range", "editor.target"},
            {"unsaved buffer", "editor.target"},
            {"editor.target", "editor.target"},
            {"BUFFER_VIEW", "editor.target"}
          ] do
        assert {:ok, parsed} = Ranker.query(query)
        assert [{^target, _} | _] = Ranker.rank(documents, parsed)
      end
    end
  end

  test "corpus order cannot affect scores and ties sort by ID" do
    documents = for id <- ["sample.b", "sample.a"], do: %{"id" => id, "summary" => "shared token"}
    {:ok, query} = Ranker.query("shared")
    assert [{"sample.a", score}, {"sample.b", score}] = Ranker.rank(documents, query)
    assert Ranker.rank(documents, query) == Ranker.rank(Enum.reverse(documents), query)
  end

  test "preindexed ranking is equivalent and statistics use the filtered corpus only" do
    documents = corpus(100)
    {:ok, query} = Ranker.query("document")
    indexed = Enum.map(documents, &Ranker.index/1)
    assert Ranker.rank(documents, query) == Ranker.rank_indexed(indexed, query)

    assert Ranker.rank(Enum.take(documents, 10), query) ==
             Ranker.rank_indexed(Enum.take(indexed, 10), query)
  end

  defp corpus(count) do
    target = %{
      "id" => "editor.target",
      "aliases" => ["bufferView"],
      "tags" => ["editor"],
      "summary" => "Summarize open buffers",
      "description" => "Inspect unsaved buffer state",
      "input_schema" => %{
        "properties" => %{
          "selection_range" => %{"description" => "Restrict to highlighted region"}
        }
      }
    }

    distractors =
      for index <- 1..(count - 1) do
        %{
          "id" => "synthetic.item_#{index}",
          "aliases" => ["item#{index}"],
          "tags" => ["synthetic"],
          "summary" => "Read generic document #{index}",
          "description" => "Inspect stored object records",
          "input_schema" => %{
            "properties" => %{"object_id" => %{"description" => "Stored document identifier"}}
          }
        }
      end

    [target | distractors]
  end
end
