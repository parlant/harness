defmodule HWeb.ReviewLive.State do
  @moduledoc """
  Cohesive ephemeral review browser state and atomic source/tab/tree transitions
  for `HWeb.ReviewLive`.
  """

  alias HWeb.{Backend, FilePane, ReviewNavigation, ReviewPath}

  @max_open_dirs 48

  defstruct tab: "files",
            git_available?: true,
            dirs: %{},
            working_dirs: %{},
            refresh_offset: 0,
            history: nil,
            history_page: 0,
            commit: nil,
            file: nil,
            navigation: nil,
            source_error?: false,
            browser: nil,
            browser_error: nil

  @type t :: %__MODULE__{
          tab: String.t(),
          git_available?: boolean(),
          dirs: map(),
          working_dirs: map(),
          refresh_offset: non_neg_integer(),
          history: map() | nil,
          history_page: non_neg_integer(),
          commit: map() | nil,
          file: ReviewNavigation.file_cursor() | nil,
          navigation: ReviewNavigation.t() | nil,
          source_error?: boolean(),
          browser: map() | nil,
          browser_error: String.t() | nil
        }

  @doc "Builds an initial `%HWeb.ReviewLive.State{}`."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Records the latest persisted `%ReviewNavigation{}` cursor."
  @spec put_navigation(t(), ReviewNavigation.t()) :: t()
  def put_navigation(%__MODULE__{} = state, %ReviewNavigation{} = cursor) do
    %__MODULE__{state | navigation: cursor}
  end

  @doc "Sets a user-facing `browser_error` message on `state`."
  @spec put_error(t(), String.t() | nil) :: t()
  def put_error(%__MODULE__{} = state, message) do
    %__MODULE__{state | browser_error: message}
  end

  @doc "Returns `true` when the active working-tree view should be polled periodically."
  @spec should_poll?(t(), boolean()) :: boolean()
  def should_poll?(%__MODULE__{} = state, session_archived?) when is_boolean(session_archived?) do
    not state.source_error? and not session_archived? and is_nil(state.commit) and
      state.tab in ["files", "changes"]
  end

  @doc "Returns `true` when a Git change entry represents a deleted path."
  @spec deleted?(map()) :: boolean()
  def deleted?(%{status: status}), do: status == "D"

  def deleted?(entry) when is_map(entry) do
    entry[:working] == "D" or (entry[:staged] == "D" and entry[:untracked] in [nil, false])
  end

  @doc "Switches between the `\"files\"` and `\"changes\"` tabs and refreshes the listing."
  @spec select_tab(t(), String.t(), String.t(), boolean()) :: {t(), boolean()}
  def select_tab(%__MODULE__{} = state, tab, session_id, archived?)
      when tab in ["files", "changes"] and is_binary(session_id) do
    next_error = if state.source_error?, do: state.browser_error, else: nil
    refresh(%__MODULE__{state | tab: tab, browser_error: next_error}, session_id, archived?)
  end

  @doc "Atomically transitions to commit-history view while preserving expanded working-tree folders."
  @spec open_history(t(), String.t(), boolean()) :: {t(), boolean()}
  def open_history(%__MODULE__{} = state, session_id, archived?) when is_binary(session_id) do
    working_dirs =
      if is_nil(state.commit) and not state.source_error?,
        do: state.dirs,
        else: state.working_dirs

    next = %__MODULE__{
      state
      | tab: "history",
        commit: nil,
        file: nil,
        browser: nil,
        browser_error: nil,
        dirs: working_dirs,
        working_dirs: working_dirs,
        source_error?: false
    }

    load_history(next, session_id, state.history_page, archived?)
  end

  @doc "Atomically transitions back to the live working-tree file browser."
  @spec open_working_tree(t(), String.t(), boolean()) :: {t(), boolean()}
  def open_working_tree(%__MODULE__{} = state, session_id, archived?)
      when is_binary(session_id) do
    dirs =
      if is_nil(state.commit) and not state.source_error? and state.tab != "history",
        do: state.dirs,
        else: state.working_dirs

    next = %__MODULE__{
      state
      | tab: "files",
        commit: nil,
        file: nil,
        history: nil,
        browser: nil,
        dirs: dirs,
        browser_error: nil,
        source_error?: false
    }

    refresh(next, session_id, archived?)
  end

  @doc "Paginates commit history (`\"prev\"` | `\"next\"`) when another page is available."
  @spec paginate_history(t(), String.t(), String.t(), boolean()) ::
          {:ok, t(), boolean()} | :noop
  def paginate_history(%__MODULE__{tab: "history"} = state, direction, session_id, archived?) do
    case next_page(state.history_page, state.history, direction) do
      nil ->
        :noop

      page ->
        {next, next_archived?} = load_history(state, session_id, page, archived?)
        {:ok, next, next_archived?}
    end
  end

  def paginate_history(_state, _direction, _session_id, _archived?), do: :noop

  @doc "Resolves and opens a pinned commit from history view."
  @spec open_commit(t(), String.t(), term(), boolean()) ::
          {:ok, t(), boolean()} | {:error, t()}
  def open_commit(%__MODULE__{tab: "history"} = state, session_id, ref, _archived?)
      when is_binary(session_id) do
    trimmed = if is_binary(ref) and byte_size(ref) <= 64, do: String.trim(ref), else: ref

    case Backend.review_workspace(session_id, %{commit: trimmed}) do
      {:ok, %{commit: commit} = browser} ->
        next = %__MODULE__{
          state
          | commit: commit,
            file: nil,
            history: nil,
            source_error?: false,
            tab: "changes",
            browser: browser,
            dirs: %{},
            browser_error: nil
        }

        {:ok, next, browser.archived}

      {:error, reason} ->
        {:error, %__MODULE__{state | browser_error: FilePane.error_message(reason)}}
    end
  end

  @doc "Toggles expansion of `dir` inside the file tree, enforcing open-folder and URL limits."
  @spec toggle_dir(t(), String.t(), String.t(), boolean()) ::
          {:ok, t(), boolean()} | {:error, t()}
  def toggle_dir(%__MODULE__{tab: "files"} = state, dir, session_id, archived?)
      when is_binary(dir) and is_binary(session_id) do
    parent = parent_dir(dir)

    cond do
      Map.has_key?(state.dirs, dir) ->
        next = %__MODULE__{state | dirs: close_dir(state.dirs, dir), browser_error: nil}
        check_cursor_budget(state, next, archived?, "Close a folder before opening more.")

      not visible_child_dir?(state.dirs, parent, dir) ->
        {:ok, state, archived?}

      map_size(state.dirs) >= @max_open_dirs ->
        {:error, %__MODULE__{state | browser_error: "Close a folder before opening more."}}

      true ->
        {next, next_archived?} =
          load_dir(%__MODULE__{state | browser_error: nil}, session_id, dir, 0, archived?)

        check_cursor_budget(state, next, next_archived?, "Close a folder before opening more.")
    end
  end

  @doc "Paginates an expanded directory (`\"prev\"` | `\"next\"`) within URL limits."
  @spec paginate_dir(t(), String.t(), String.t(), String.t(), boolean()) ::
          {:ok, t(), boolean()} | {:error, t()} | :noop
  def paginate_dir(%__MODULE__{tab: "files"} = state, dir, direction, session_id, archived?) do
    case Map.get(state.dirs, dir) do
      %{page: page, listing: listing} ->
        case next_page(page, listing, direction) do
          nil ->
            :noop

          target_page ->
            {updated, next_archived?} = load_dir(state, session_id, dir, target_page, archived?)

            check_cursor_budget(
              state,
              updated,
              next_archived?,
              "Close a folder before changing pages."
            )
        end

      nil ->
        :noop
    end
  end

  @doc "Selects `path` for inspection in the file pane when valid and allowed by the active view."
  @spec open_file(t(), String.t(), map()) :: {:ok, t()} | :noop
  def open_file(%__MODULE__{} = state, path, params)
      when is_binary(path) and is_map(params) do
    if state.tab == "history" or state.source_error? or not ReviewPath.valid?(path) do
      :noop
    else
      file = %{
        path: path,
        deleted?: params["deleted"] == "true",
        changed?: params["changed"] == "true"
      }

      {:ok, %__MODULE__{state | file: file}}
    end
  end

  @doc "Applies a `Backend.review_workspace/2` root-directory result (`changes?: false`) to `state`."
  @spec apply_root_dir_result(t(), {:ok, map()} | {:error, term()}, boolean()) :: {t(), boolean()}
  def apply_root_dir_result(%__MODULE__{} = state, result, archived?)
      when is_boolean(archived?) do
    case result do
      {:ok, %{git: :not_git} = browser} ->
        next = %__MODULE__{state | tab: "files", git_available?: false, browser_error: nil}
        put_dir(next, "", 0, {:ok, browser}, archived?)

      {:ok, browser} ->
        next = %__MODULE__{state | tab: "files", browser_error: nil}
        put_dir(next, "", 0, {:ok, browser}, browser.archived)

      {:error, reason} ->
        next = %__MODULE__{state | tab: "files", browser_error: FilePane.error_message(reason)}
        put_dir(next, "", 0, {:error, reason}, archived?)
    end
  end

  @doc "Restores review browser state from a parsed `%ReviewNavigation{}` URL cursor."
  @spec restore_cursor(t(), String.t(), boolean(), ReviewNavigation.t()) :: {t(), boolean()}
  def restore_cursor(%__MODULE__{} = state, session_id, archived?, %ReviewNavigation{} = cursor)
      when is_binary(session_id) do
    base = %__MODULE__{
      state
      | tab: cursor.tab,
        file: cursor.file,
        dirs: %{},
        working_dirs: %{},
        refresh_offset: 0,
        history: nil,
        history_page: cursor.history_page,
        commit: nil,
        navigation: cursor,
        source_error?: false,
        browser: nil,
        browser_error: nil
    }

    {%__MODULE__{} = with_working, archived?} =
      if cursor.working_dirs do
        {%__MODULE__{} = loaded, next_arch} =
          load_dirs_map(base, session_id, cursor.working_dirs, archived?)

        {%__MODULE__{loaded | working_dirs: loaded.dirs, dirs: %{}}, next_arch}
      else
        {base, archived?}
      end

    {%__MODULE__{} = with_source, archived?} =
      if cursor.commit do
        commit_arg = if cursor.commit == :invalid, do: "invalid", else: cursor.commit

        case Backend.review_workspace(session_id, %{commit: commit_arg}) do
          {:ok, %{commit: commit} = browser} ->
            {%__MODULE__{
               with_working
               | commit: commit,
                 browser: browser,
                 git_available?: true
             }, browser.archived}

          {:error, reason} ->
            # Never silently open the working copy when a pinned source disappears.
            {%__MODULE__{
               with_working
               | file: nil,
                 source_error?: true,
                 browser_error: FilePane.error_message(reason)
             }, archived?}
        end
      else
        refresh_initial(with_working, session_id, archived?)
      end

    cond do
      not is_nil(with_source.browser_error) ->
        {with_source, archived?}

      cursor.tab == "history" ->
        history_state = %__MODULE__{with_source | file: nil, dirs: with_source.working_dirs}
        load_history(history_state, session_id, cursor.history_page, archived?)

      true ->
        {loaded, archived?} =
          load_dirs_map(with_source, session_id, cursor.dirs || %{"" => 0}, archived?)

        if is_nil(cursor.dirs) do
          reveal_initial_file(loaded, session_id, archived?)
        else
          {loaded, archived?}
        end
    end
  end

  @doc "Polls the active working-tree directory pages or Git changes."
  @spec refresh(t(), String.t(), boolean()) :: {t(), boolean()}
  def refresh(%__MODULE__{source_error?: true} = state, _session_id, archived?),
    do: {state, archived?}

  def refresh(%__MODULE__{tab: "files", dirs: dirs} = state, session_id, archived?)
      when map_size(dirs) == 0 do
    load_dir(state, session_id, "", 0, archived?)
  end

  def refresh(
        %__MODULE__{tab: "files", commit: nil, dirs: dirs, refresh_offset: offset} = state,
        session_id,
        archived?
      ) do
    # Don't stat every expanded folder on every tick. Rotate through the open pages.
    keys = Enum.sort(Map.keys(dirs))
    start = rem(offset, length(keys))
    rotated = %__MODULE__{state | refresh_offset: start + 3}

    keys
    |> Enum.drop(start)
    |> Enum.take(3)
    |> Enum.reduce({rotated, archived?}, fn dir, {%__MODULE__{} = acc, acc_arch} ->
      case Map.get(acc.dirs, dir) do
        %{page: page} -> load_dir(acc, session_id, dir, page, acc_arch)
        nil -> {acc, acc_arch}
      end
    end)
  end

  def refresh(%__MODULE__{tab: "changes", commit: nil} = state, session_id, archived?) do
    case Backend.review_workspace(session_id, %{dir: "", page: 0, changes?: true}) do
      {:ok, %{git: :not_git} = browser} ->
        next = %__MODULE__{state | git_available?: false, tab: "files", browser_error: nil}
        put_dir(next, "", 0, {:ok, browser}, archived?)

      {:ok, browser} ->
        {%__MODULE__{
           state
           | browser: browser,
             browser_error: nil,
             git_available?: true
         }, browser.archived}

      {:error, reason} ->
        {%__MODULE__{state | browser: nil, browser_error: FilePane.error_message(reason)},
         archived?}
    end
  end

  def refresh(%__MODULE__{} = state, _session_id, archived?), do: {state, archived?}

  defp refresh_initial(%__MODULE__{} = state, session_id, archived?) do
    case Backend.review_workspace(session_id, %{dir: "", page: 0, changes?: true}) do
      {:ok, %{git: :not_git} = browser} ->
        next = %__MODULE__{state | git_available?: false, browser: nil, browser_error: nil}
        put_dir(next, "", 0, {:ok, browser}, archived?)

      {:ok, browser} ->
        next = %__MODULE__{state | git_available?: true, browser: browser, browser_error: nil}
        put_dir(next, "", 0, {:ok, browser}, browser.archived)

      {:error, reason} ->
        next = %__MODULE__{state | browser: nil, browser_error: FilePane.error_message(reason)}
        put_dir(next, "", 0, {:error, reason}, archived?)
    end
  end

  defp load_history(%__MODULE__{} = state, session_id, page, archived?) do
    case Backend.review_workspace(session_id, %{history: page}) do
      {:ok, history} ->
        {%__MODULE__{
           state
           | history: history,
             history_page: page,
             browser_error: nil
         }, history.archived}

      {:error, reason} ->
        {%__MODULE__{state | browser_error: FilePane.error_message(reason)}, archived?}
    end
  end

  defp load_dirs_map(%__MODULE__{} = state, session_id, dirs_map, archived?) do
    dirs_map
    |> Enum.sort_by(fn {dir, _page} -> {length(Path.split(dir)), dir} end)
    |> Enum.reduce({state, archived?}, fn {dir, page}, {%__MODULE__{} = acc, acc_arch} ->
      load_dir(acc, session_id, dir, page, acc_arch)
    end)
  end

  defp load_dir(%__MODULE__{} = state, session_id, dir, page, archived?) do
    params = %{dir: dir, page: page, changes?: false}
    params = if state.commit, do: Map.put(params, :commit, state.commit.id), else: params
    put_dir(state, dir, page, Backend.review_workspace(session_id, params), archived?)
  end

  defp put_dir(%__MODULE__{} = state, dir, page, result, fallback_archived?) do
    {listing, error, archived?} =
      case result do
        {:ok, listing} ->
          entries = Enum.sort_by(listing.entries, &{&1.type != "dir", &1.name})
          {%{listing | entries: entries}, nil, listing.archived}

        {:error, :enoent} when dir == "" and not is_nil(state.commit) ->
          {nil, "This directory does not exist in the selected commit.", fallback_archived?}

        {:error, reason} ->
          {nil, FilePane.error_message(reason), fallback_archived?}
      end

    visible =
      case listing do
        %{entries: entries} -> for entry <- entries, entry.type == "dir", do: entry.path
        nil -> []
      end

    pruned_dirs =
      for %{type: "dir", path: path} <- get_in(state.dirs, [dir, :listing, :entries]) || [],
          path not in visible,
          reduce: state.dirs do
        acc -> close_dir(acc, path)
      end

    next_dirs = Map.put(pruned_dirs, dir, %{page: page, listing: listing, error: error})
    {%__MODULE__{state | dirs: next_dirs}, archived?}
  end

  defp reveal_initial_file(%__MODULE__{file: %{path: path}} = state, session_id, archived?) do
    ancestors =
      case Path.dirname(path) do
        "." -> []
        dir -> dir |> Path.split() |> Enum.scan(&Path.join(&2, &1))
      end

    Enum.reduce(ancestors, {state, archived?}, fn dir, {%__MODULE__{} = acc, acc_arch} ->
      parent = parent_dir(dir)

      if not Map.has_key?(acc.dirs, dir) and map_size(acc.dirs) < @max_open_dirs and
           visible_child_dir?(acc.dirs, parent, dir) do
        {expanded, next_arch} = load_dir(acc, session_id, dir, 0, acc_arch)

        if ReviewNavigation.fits?(ReviewNavigation.from_state(expanded)) do
          {expanded, next_arch}
        else
          {acc, acc_arch}
        end
      else
        {acc, acc_arch}
      end
    end)
  end

  defp reveal_initial_file(%__MODULE__{} = state, _session_id, archived?), do: {state, archived?}

  defp check_cursor_budget(%__MODULE__{} = previous, %__MODULE__{} = next, archived?, message) do
    if ReviewNavigation.fits?(ReviewNavigation.from_state(next)) do
      {:ok, next, archived?}
    else
      {:error, %__MODULE__{previous | browser_error: message}}
    end
  end

  defp visible_child_dir?(dirs, parent, dir) do
    entries = get_in(dirs, [parent, :listing, :entries]) || []
    Enum.any?(entries, &(&1.path == dir and &1.type == "dir"))
  end

  defp parent_dir(dir) do
    case Path.dirname(dir) do
      "." -> ""
      parent -> parent
    end
  end

  defp close_dir(dirs, dir) do
    Map.reject(dirs, fn {path, _} -> path == dir or String.starts_with?(path, dir <> "/") end)
  end

  defp next_page(page, _listing, "prev") when page > 0, do: page - 1
  defp next_page(page, %{next?: true}, "next") when page < 100_000, do: page + 1
  defp next_page(_page, _listing, _direction), do: nil
end
