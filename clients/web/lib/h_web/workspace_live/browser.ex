defmodule HWeb.WorkspaceLive.Browser do
  @moduledoc """
  Cohesive ephemeral UI state and pure directory/session projection helpers for
  `HWeb.WorkspaceLive`.
  """

  alias HWeb.CatalogState

  @type status :: :opening | :loading | :waiting | :partial | :failed | nil

  @enforce_keys [:env_id]
  defstruct [
    :env_id,
    path: "",
    parent_path: nil,
    directories: [],
    selected_dir: nil,
    pane: "folders",
    folder_session_filter: "inbox",
    filter: "",
    browse_error: nil,
    browse_ref: nil,
    browse_status: nil
  ]

  @type t :: %__MODULE__{
          env_id: String.t(),
          path: String.t(),
          parent_path: String.t() | nil,
          directories: [map()],
          selected_dir: String.t() | nil,
          pane: String.t(),
          folder_session_filter: String.t(),
          filter: String.t(),
          browse_error: String.t() | nil,
          browse_ref: reference() | nil,
          browse_status: status()
        }

  @doc "Builds an initial workspace browser state for `env_id`."
  @spec new(String.t()) :: t()
  def new(env_id) when is_binary(env_id), do: %__MODULE__{env_id: env_id}

  @doc "Marks a new folder browse operation in flight."
  @spec begin_browse(t(), reference() | nil) :: t()
  def begin_browse(browser, ref \\ nil)

  def begin_browse(%__MODULE__{} = browser, ref) do
    %__MODULE__{browser | browse_ref: ref, browse_status: :opening, browse_error: nil}
  end

  @doc "Clears the active `browse_ref` once its async task settles."
  @spec clear_browse_ref(t()) :: t()
  def clear_browse_ref(%__MODULE__{} = browser), do: %__MODULE__{browser | browse_ref: nil}

  @doc "Updates `browse_status` on `browser`."
  @spec set_status(t(), status()) :: t()
  def set_status(%__MODULE__{} = browser, status),
    do: %__MODULE__{browser | browse_status: status}

  @doc "Records a browse failure with a formatted user-facing error message."
  @spec fail_browse(t(), term()) :: t()
  def fail_browse(%__MODULE__{} = browser, reason) do
    %__MODULE__{browser | browse_status: :failed, browse_error: format_error(reason)}
  end

  @doc "Applies a batch of workspace scan frames to `browser`."
  @spec apply_frames(t(), [map()]) :: t()
  def apply_frames(%__MODULE__{} = browser, frames) when is_list(frames) do
    {next, dir_updates} =
      Enum.reduce(frames, {browser, nil}, fn
        %{type: "opened"} = frame, {%__MODULE__{} = acc, _updates} ->
          {apply_frame(acc, frame), %{}}

        %{type: "directories", directories: rows}, {%__MODULE__{} = acc, updates} ->
          base = updates || Map.new(acc.directories, &{&1.path, &1})
          merged = Enum.reduce(rows, base, &Map.put(&2, &1.path, &1))
          {%__MODULE__{acc | browse_status: :loading}, merged}

        frame, {%__MODULE__{} = acc, updates} ->
          flushed = flush_dir_updates(acc, updates)
          {apply_frame(flushed, frame), nil}
      end)

    flush_dir_updates(next, dir_updates)
  end

  @doc "Updates the substring directory filter."
  @spec set_filter(t(), String.t()) :: t()
  def set_filter(%__MODULE__{} = browser, filter) when is_binary(filter) do
    %__MODULE__{browser | filter: filter}
  end

  @doc "Selects or deselects a child directory row without navigating into it."
  @spec toggle_selected_dir(t(), String.t()) :: t()
  def toggle_selected_dir(%__MODULE__{} = browser, path) when is_binary(path) do
    cond do
      path == browser.selected_dir ->
        %__MODULE__{browser | selected_dir: nil}

      Enum.any?(browser.directories, &(&1.path == path)) ->
        %__MODULE__{browser | selected_dir: path, pane: "sessions"}

      true ->
        browser
    end
  end

  @doc "Clears the currently selected child directory."
  @spec clear_selected_dir(t()) :: t()
  def clear_selected_dir(%__MODULE__{} = browser), do: %__MODULE__{browser | selected_dir: nil}

  @doc "Switches the active mobile/narrow workspace pane (`\"folders\"` | `\"sessions\"`)."
  @spec set_pane(t(), String.t()) :: t()
  def set_pane(%__MODULE__{} = browser, pane) when pane in ["folders", "sessions"] do
    %__MODULE__{browser | pane: pane}
  end

  @doc "Updates the folder-scoped session filter mode."
  @spec set_folder_session_filter(t(), String.t()) :: t()
  def set_folder_session_filter(%__MODULE__{} = browser, mode)
      when mode in ["inbox", "running", "archived", "all"] do
    %__MODULE__{browser | folder_session_filter: mode}
  end

  @doc "Filters directory entries by case-insensitive substring."
  @spec filter_directories([map()], String.t() | nil) :: [map()]
  def filter_directories(dirs, filter) when filter in [nil, ""], do: dirs

  def filter_directories(dirs, filter) when is_list(dirs) and is_binary(filter) do
    query = filter |> String.trim() |> String.downcase()
    Enum.filter(dirs, fn dir -> String.contains?(String.downcase(dir.name), query) end)
  end

  @doc "Projects folder sessions filtered by `filter_mode` into workspace groups."
  @spec folder_session_groups([CatalogState.session()], String.t()) :: [map()]
  def folder_session_groups(sessions, filter_mode) when is_list(sessions) do
    sessions
    |> CatalogState.filter_sessions(filter_mode)
    |> CatalogState.group_by_workspace()
  end

  @doc "Returns the empty-state copy for the folder sessions pane."
  @spec folder_empty_message(boolean(), String.t()) :: String.t()
  def folder_empty_message(true, _filter_mode), do: "No sessions in this folder."
  def folder_empty_message(false, "inbox"), do: "No active sessions in this folder."
  def folder_empty_message(false, "running"), do: "No running sessions in this folder."
  def folder_empty_message(false, "archived"), do: "No archived sessions in this folder."
  def folder_empty_message(false, _filter_mode), do: "No sessions in this folder."

  @doc "Formats the transient folder scan status message, or `nil` when idle/failed."
  @spec scan_status_label(status()) :: String.t() | nil
  def scan_status_label(:opening), do: "Opening folder…"
  def scan_status_label(:loading), do: "Loading folders…"
  def scan_status_label(:waiting), do: "Waiting for folder access…"

  def scan_status_label(:partial),
    do: "Partial listing. Open a narrower folder or refresh to try again."

  def scan_status_label(_), do: nil

  @doc "Formats workspace and catalog error terms into user-facing messages."
  @spec format_error(term()) :: String.t()
  def format_error({:bad_request, msg}), do: msg
  def format_error({:conflict, msg}), do: msg
  def format_error(:unknown_environment), do: "Unknown execution environment"
  def format_error(code) when code in ["not_found", :not_found], do: "Directory not found"
  def format_error("not_directory"), do: "This path is not a directory."
  def format_error("invalid_path"), do: "Invalid directory path."
  def format_error("unknown_environment"), do: "Unknown execution environment."
  def format_error(code) when code in ["eacces", "eperm"], do: "Folder access denied."

  def format_error("timeout"),
    do: "Folder access timed out. Check for a permission prompt or unavailable drive, then retry."

  def format_error("busy"), do: "Folder scans are busy. Please retry shortly."

  def format_error(code) when code in ["workspace_unavailable", :workspace_unavailable],
    do: "Workspace listing unavailable."

  def format_error(other), do: inspect(other)

  defp flush_dir_updates(%__MODULE__{} = browser, nil), do: browser

  defp flush_dir_updates(%__MODULE__{} = browser, dirs_map) do
    %__MODULE__{browser | directories: Enum.sort_by(Map.values(dirs_map), & &1.name)}
  end

  defp apply_frame(%__MODULE__{} = browser, %{type: "opened"} = frame) do
    same_folder? = frame.env_id == browser.env_id and frame.path == browser.path

    %__MODULE__{
      browser
      | env_id: frame.env_id,
        path: frame.path,
        parent_path: frame.parent_path,
        directories: [],
        selected_dir: if(same_folder?, do: browser.selected_dir),
        pane: if(same_folder?, do: browser.pane, else: "folders"),
        filter: if(same_folder?, do: browser.filter, else: ""),
        browse_status: :loading,
        browse_error: nil
    }
  end

  defp apply_frame(%__MODULE__{} = browser, %{type: "directories", directories: rows}) do
    existing = Map.new(browser.directories, &{&1.path, &1})
    directories = Enum.reduce(rows, existing, &Map.put(&2, &1.path, &1))

    %__MODULE__{
      browser
      | directories: Enum.sort_by(Map.values(directories), & &1.name),
        browse_status: :loading
    }
  end

  defp apply_frame(%__MODULE__{} = browser, %{type: "waiting"}) do
    %__MODULE__{browser | browse_status: :waiting}
  end

  defp apply_frame(%__MODULE__{} = browser, %{type: "done", partial: partial?}) do
    selected = browser.selected_dir

    if not partial? and not is_nil(selected) and
         not Enum.any?(browser.directories, &(&1.path == selected)) do
      %__MODULE__{browser | selected_dir: nil, browse_status: nil}
    else
      %__MODULE__{browser | browse_status: if(partial?, do: :partial)}
    end
  end

  defp apply_frame(%__MODULE__{} = browser, %{type: "error", code: code}) do
    fail_browse(browser, code)
  end
end
