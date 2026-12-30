defmodule HWeb.ReviewNavigation do
  @moduledoc "URL-owned file review cursor; never daemon or shared session state."

  alias HWeb.ReviewLive.State
  alias HWeb.ReviewPath

  @type file_cursor :: %{path: String.t(), deleted?: boolean(), changed?: boolean()}

  @type t :: %__MODULE__{
          tab: String.t(),
          commit: String.t() | :invalid | nil,
          file: file_cursor() | nil,
          dirs: %{optional(String.t()) => non_neg_integer()} | nil,
          working_dirs: %{optional(String.t()) => non_neg_integer()} | nil,
          history_page: non_neg_integer()
        }

  defstruct tab: "files", commit: nil, file: nil, dirs: nil, working_dirs: nil, history_page: 0

  @doc "Parses and bounds URL query parameters into an `%HWeb.ReviewNavigation{}` cursor."
  @spec parse(map()) :: t()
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

  @doc "Extracts the current `%HWeb.ReviewNavigation{}` cursor from `%HWeb.ReviewLive.State{}`."
  @spec from_state(State.t()) :: t()
  def from_state(%State{} = state) do
    fallback = state.navigation || %__MODULE__{}

    commit_id =
      cond do
        state.source_error? -> fallback.commit
        not is_nil(state.commit) -> state.commit.id
        true -> nil
      end

    dirs =
      if state.source_error? do
        fallback.dirs
      else
        Map.new(state.dirs, fn {dir, node} -> {dir, node.page} end)
      end

    working_dirs =
      if not is_nil(state.commit) or state.source_error? or state.tab == "history" do
        Map.new(state.working_dirs, fn {dir, node} -> {dir, node.page} end)
      end

    %__MODULE__{
      tab: state.tab,
      commit: commit_id,
      file: if(state.source_error?, do: fallback.file, else: state.file),
      dirs: dirs,
      working_dirs: working_dirs,
      history_page: state.history_page
    }
  end

  @doc "Serializes a `%HWeb.ReviewNavigation{}` cursor into non-nil URL query parameters."
  @spec params(t()) :: map()
  def params(%__MODULE__{} = cursor) do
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

  @doc """
  Returns `true` when both `dirs` and `working_dirs` fit within the URL query
  byte budget so the destination can be safely restored on refresh.
  """
  @spec fits?(t()) :: boolean()
  def fits?(%__MODULE__{} = cursor) do
    Enum.all?([cursor.dirs, cursor.working_dirs], fn dirs ->
      is_nil(dirs) or byte_size(URI.encode_www_form(JSON.encode!(dirs))) <= 1_800
    end)
  end

  defp file(%{"path" => path} = params) do
    if ReviewPath.valid?(path) do
      %{
        path: path,
        deleted?: params["deleted"] == "true",
        changed?: params["changed"] == "true"
      }
    end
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
