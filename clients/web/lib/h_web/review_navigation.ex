defmodule HWeb.ReviewNavigation do
  @moduledoc "URL-owned file review cursor; never daemon or shared session state."
  alias HWeb.ReviewPath

  defstruct tab: "files", commit: nil, file: nil, dirs: nil, working_dirs: nil, history_page: 0

  def parse(params) do
    %__MODULE__{
      tab: if(params["tab"] in ["files", "changes", "history"], do: params["tab"], else: "files"),
      commit: commit(params["commit"]),
      file: file(params),
      dirs: directories(params["dirs"]),
      working_dirs: directories(params["working_dirs"]),
      history_page: page(params["history_page"])
    }
  end

  def from_assigns(a) do
    %__MODULE__{
      tab: a.tab,
      commit: if(a.source_error?, do: a.navigation.commit, else: a.commit && a.commit.id),
      file: if(a.source_error?, do: a.navigation.file, else: a.file),
      dirs:
        if(a.source_error?,
          do: a.navigation.dirs,
          else: Map.new(a.dirs, fn {dir, node} -> {dir, node.page} end)
        ),
      working_dirs:
        if(a.commit || a.source_error? || a.tab == "history",
          do: Map.new(a.working_dirs, fn {dir, node} -> {dir, node.page} end)
        ),
      history_page: a.history_page
    }
  end

  def params(cursor) do
    %{
      "tab" => cursor.tab,
      "commit" => cursor.commit,
      "path" => cursor.file && cursor.file.path,
      "deleted" => cursor.file && to_string(cursor.file.deleted?),
      "changed" => cursor.file && to_string(cursor.file.changed?),
      "dirs" => if(cursor.dirs, do: JSON.encode!(cursor.dirs)),
      "working_dirs" => if(cursor.working_dirs, do: JSON.encode!(cursor.working_dirs)),
      "history_page" => to_string(cursor.history_page)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # Keep the two folder cursors comfortably below the HTTP request-line limit.
  # The interactive browser refuses further expansion rather than emitting a
  # destination which cannot be restored.
  def fits?(cursor) do
    Enum.all?([cursor.dirs, cursor.working_dirs], fn dirs ->
      is_nil(dirs) or byte_size(URI.encode_www_form(JSON.encode!(dirs))) <= 1_800
    end)
  end

  defp file(%{"path" => path} = params) do
    if ReviewPath.valid?(path),
      do: %{
        path: path,
        deleted?: params["deleted"] == "true",
        changed?: params["changed"] == "true"
      }
  end

  defp file(_), do: nil

  defp commit(ref) when is_binary(ref) and byte_size(ref) in 4..64 do
    if Regex.match?(~r/\A[0-9a-fA-F]+\z/, ref), do: String.downcase(ref), else: :invalid
  end

  defp commit(nil), do: nil
  defp commit(_), do: :invalid

  defp directories(raw) when is_binary(raw) and byte_size(raw) <= 4_096 do
    case JSON.decode(raw) do
      {:ok, dirs} when is_map(dirs) and map_size(dirs) <= 48 ->
        dirs
        |> Enum.filter(fn {dir, _} -> dir == "" or ReviewPath.valid?(dir) end)
        |> Map.new(fn {dir, value} -> {dir, page(value)} end)
        |> Map.put_new("", 0)
        |> bounded_directories()

      _ ->
        %{"" => 0}
    end
  end

  defp directories(_), do: nil

  defp bounded_directories(dirs) do
    if byte_size(URI.encode_www_form(JSON.encode!(dirs))) <= 1_800, do: dirs, else: %{"" => 0}
  end

  defp page(value) when is_integer(value) and value in 0..100_000, do: value

  defp page(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> page(number)
      _ -> 0
    end
  end

  defp page(_), do: 0
end
