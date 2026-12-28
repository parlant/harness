defmodule HWeb.FilePanePresentationTest do
  use ExUnit.Case, async: true

  alias HWeb.FilePane

  defp socket do
    %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
  end

  defp assigns(overrides \\ %{}) do
    Map.merge(
      %{id: "pane", session_id: "session", path: "README.md", source: "working"},
      overrides
    )
  end

  describe "update/2" do
    test "presentation identity includes pane, session, path, source and base" do
      {:ok, initial} = FilePane.update(assigns(), socket())

      assert Jason.decode!(initial.assigns.presentation_key) == [
               "pane",
               "session",
               "README.md",
               "working",
               nil
             ]

      for change <- [
            %{id: "other-pane"},
            %{session_id: "other-session"},
            %{path: "other.md"},
            %{source: String.duplicate("a", 40)},
            %{alternate_source: "head"}
          ] do
        {:ok, changed} = FilePane.update(assigns(change), initial)
        refute changed.assigns.presentation_key == initial.assigns.presentation_key
      end
    end

    test "changing session or base clears an existing representation" do
      {:ok, initial} = FilePane.update(assigns(), socket())

      selected =
        Phoenix.Component.assign(initial,
          representation: %{id: "markdown"},
          representation_document: %{text: "old document"}
        )

      {:ok, same} = FilePane.update(assigns(), selected)
      assert same.assigns.representation.id == "markdown"

      for change <- [%{session_id: "other-session"}, %{alternate_source: "head"}] do
        {:ok, changed} = FilePane.update(assigns(change), selected)
        assert changed.assigns.representation == nil
        assert changed.assigns.representation_document == nil
      end
    end
  end

  describe "handle_event/3" do
    test "restoration rejects stale identities and arbitrary representations without reading files" do
      {:ok, initial} = FilePane.update(assigns(), socket())
      key = initial.assigns.presentation_key

      for params <- [
            %{"key" => "stale", "id" => "markdown"},
            %{"key" => key, "id" => "unknown"},
            %{"key" => key, "id" => "file_pane_save", "text" => "must not write"},
            %{"id" => "markdown"},
            %{}
          ] do
        assert {:noreply, ^initial} =
                 FilePane.handle_event("file_pane_restore_representation", params, initial)
      end
    end

    test "matching Markdown restoration is idempotent and does not reread the document" do
      {:ok, initial} = FilePane.update(assigns(), socket())

      selected =
        Phoenix.Component.assign(initial,
          representation: %{id: "markdown"},
          representation_document: %{text: "document"}
        )

      assert {:noreply, ^selected} =
               FilePane.handle_event(
                 "file_pane_restore_representation",
                 %{"key" => initial.assigns.presentation_key, "id" => "markdown"},
                 selected
               )
    end

    test "matching source restoration clears only representation state" do
      {:ok, initial} = FilePane.update(assigns(), socket())

      selected =
        Phoenix.Component.assign(initial,
          representation: %{id: "markdown"},
          representation_document: %{text: "document"}
        )

      assert {:noreply, restored} =
               FilePane.handle_event(
                 "file_pane_restore_representation",
                 %{"key" => initial.assigns.presentation_key, "id" => "source"},
                 selected
               )

      assert restored.assigns.representation == nil
      assert restored.assigns.representation_document == nil
      assert restored.assigns.path == "README.md"
      assert restored.assigns.source == "working"
    end
  end
end
