defmodule HWeb.ReviewNavigationTest do
  use ExUnit.Case, async: true
  alias HWeb.ReviewNavigation

  describe "parse/1" do
    test "round-trips an explicit cursor with escaped paths and a pinned source" do
      cursor = %ReviewNavigation{
        tab: "changes",
        commit: String.duplicate("ab", 20),
        file: %{path: "docs/a & b.md", changed?: true, deleted?: false},
        dirs: %{"" => 0, "docs" => 3},
        history_page: 2
      }

      params = cursor |> ReviewNavigation.params() |> URI.encode_query() |> URI.decode_query()
      assert ReviewNavigation.parse(params) == cursor
    end

    test "distinguishes an explicit collapsed tree from a new path-only deep link" do
      assert ReviewNavigation.parse(%{"path" => "docs/guide.md"}).dirs == nil
      assert ReviewNavigation.parse(%{"dirs" => "{}"}).dirs == %{"" => 0}
    end

    test "folder URL budget is symmetric for accepted cursors" do
      for length <- [10, 100, 500, 2000] do
        cursor = %ReviewNavigation{dirs: %{"" => 0, String.duplicate("x", length) => 100_000}}

        if ReviewNavigation.fits?(cursor) do
          assert cursor |> ReviewNavigation.params() |> ReviewNavigation.parse() == cursor
        else
          assert ReviewNavigation.parse(ReviewNavigation.params(cursor)).dirs == %{"" => 0}
        end
      end
    end

    test "bounds external state and refuses paths outside the review tree" do
      cursor =
        ReviewNavigation.parse(%{
          "tab" => "unknown",
          "path" => "../secret",
          "commit" => "HEAD",
          "dirs" => JSON.encode!(%{"../secret" => 1, "docs" => -1, "src" => 100_001}),
          "history_page" => "100001"
        })

      assert cursor.tab == "files"
      assert cursor.file == nil
      assert cursor.commit == :invalid
      assert cursor.dirs == %{"" => 0, "docs" => 0, "src" => 0}
      assert cursor.history_page == 0

      for value <- [[], %{}, "[1]", String.duplicate("x", 16_385)] do
        assert ReviewNavigation.parse(%{"dirs" => value}).dirs in [nil, %{"" => 0}]
      end
    end
  end
end
