defmodule HWeb.ReviewLive do
  use HWeb, :live_view

  alias HWeb.{Backend, CatalogState, FilePane, InboxFilter, Layouts, ReviewPath, Workbench}

  @refresh_ms 2500
  @max_open_dirs 48

  @impl true
  def mount(%{"session_id" => sid} = params, _session, socket) do
    cid = params["conversation"]

    with {:ok, %{session: session, conversations: conversations}} <-
           Backend.get_session_detail(sid),
         cid = cid || CatalogState.resume_conversation_id(session),
         true <- Enum.any?(conversations, &(&1.id == cid)) do
      {:ok,
       assign(socket,
         session_id: sid,
         conversation_id: cid,
         session: session,
         inbox_filter: InboxFilter.from_params(params),
         from_inbox?: params["from"] == "inbox",
         tab: "files",
         git_available?: true,
         dirs: %{},
         working_dirs: %{},
         refresh_offset: 0,
         refresh_timer: nil,
         history: nil,
         history_page: 0,
         commit: nil,
         file: initial_file(params["path"]),
         browser: nil,
         browser_error: nil
       )
       |> refresh_initial()
       |> reveal_initial_file()
       |> sync_refresh_timer()}
    else
      _ ->
        {:ok,
         socket
         |> put_flash(:error, "Review session or conversation not found.")
         |> redirect(to: ~p"/inbox")}
    end
  end

  @impl true
  def terminate(_reason, socket) do
    if timer = socket.assigns[:refresh_timer], do: Process.cancel_timer(timer)
    :ok
  end

  @impl true
  def handle_info(:review_refresh, socket) do
    {:noreply, socket |> assign(:refresh_timer, nil) |> refresh() |> sync_refresh_timer()}
  end

  @impl true
  def handle_event("review_tab", %{"tab" => tab}, socket) when tab in ["changes", "files"] do
    {:noreply, socket |> assign(tab: tab) |> refresh() |> sync_refresh_timer()}
  end

  def handle_event("review_history", _, %{assigns: a} = socket) do
    working_dirs = if is_nil(a.commit), do: a.dirs, else: a.working_dirs

    {:noreply,
     socket
     |> assign(tab: "history", commit: nil, file: nil, browser: nil, working_dirs: working_dirs)
     |> sync_refresh_timer()
     |> load_history(a.history_page)}
  end

  def handle_event("review_working", _, %{assigns: a} = socket) do
    dirs = if is_nil(a.commit) and a.tab != "history", do: a.dirs, else: a.working_dirs

    {:noreply,
     socket
     |> assign(tab: "files", commit: nil, file: nil, dirs: dirs, browser_error: nil)
     |> refresh()
     |> sync_refresh_timer()}
  end

  def handle_event(
        "review_history_page",
        %{"direction" => direction},
        %{assigns: %{tab: "history"} = a} = socket
      ) do
    case next_page(a.history_page, a.history, direction) do
      nil -> {:noreply, socket}
      page -> {:noreply, load_history(socket, page)}
    end
  end

  def handle_event("review_commit", %{"ref" => ref}, %{assigns: %{tab: "history"} = a} = socket) do
    ref = if is_binary(ref) and byte_size(ref) <= 64, do: String.trim(ref), else: ref

    case Backend.review_workspace(a.session_id, %{commit: ref}) do
      {:ok, %{commit: commit} = browser} ->
        {:noreply,
         socket
         |> assign(
           commit: commit,
           tab: "changes",
           browser: browser,
           dirs: %{},
           browser_error: nil,
           session: %{a.session | archived: browser.archived}
         )
         |> sync_refresh_timer()}

      {:error, reason} ->
        {:noreply, assign(socket, browser_error: error_message(reason))}
    end
  end

  def handle_event(
        "review_dir",
        %{"dir" => dir},
        %{assigns: %{tab: "files", dirs: dirs}} = socket
      )
      when is_binary(dir) and byte_size(dir) in 1..4096 do
    parent = Path.dirname(dir)
    parent = if parent == ".", do: "", else: parent

    socket =
      cond do
        Map.has_key?(dirs, dir) ->
          assign(socket, dirs: close_dir(dirs, dir), browser_error: nil)

        not Enum.any?(
          get_in(dirs, [parent, :listing, :entries]) || [],
          &(&1.path == dir && &1.type == "dir")
        ) ->
          socket

        map_size(dirs) >= @max_open_dirs ->
          assign(socket, browser_error: "Close a folder before opening more.")

        true ->
          load_dir(assign(socket, browser_error: nil), dir, 0)
      end

    {:noreply, socket}
  end

  def handle_event(
        "review_page",
        %{"dir" => dir, "direction" => direction},
        %{assigns: %{tab: "files", dirs: dirs}} = socket
      ) do
    case dirs[dir] do
      %{page: page, listing: listing} ->
        case next_page(page, listing, direction) do
          nil -> {:noreply, socket}
          page -> {:noreply, load_dir(socket, dir, page)}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("review_open", %{"path" => path} = params, socket)
      when is_binary(path) and byte_size(path) in 1..4096 do
    if socket.assigns.tab == "history" do
      {:noreply, socket}
    else
      {:noreply,
       assign(socket,
         file: %{
           path: path,
           deleted?: params["deleted"] == "true",
           changed?: params["changed"] == "true"
         }
       )}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp refresh_initial(%{assigns: a} = socket) do
    case Backend.review_workspace(a.session_id, %{dir: "", page: 0, changes?: true}) do
      {:ok, %{git: :not_git} = browser} ->
        socket
        |> assign(git_available?: false, browser: nil, browser_error: nil)
        |> put_dir("", 0, {:ok, browser})

      {:ok, browser} ->
        socket
        |> assign(
          git_available?: true,
          browser: browser,
          browser_error: nil,
          session: %{a.session | archived: browser.archived}
        )
        |> put_dir("", 0, {:ok, browser})

      {:error, reason} ->
        socket
        |> assign(browser: nil, browser_error: error_message(reason))
        |> put_dir("", 0, {:error, reason})
    end
  end

  defp refresh(%{assigns: %{tab: "files", dirs: dirs}} = socket) when map_size(dirs) == 0,
    do: load_dir(socket, "", 0)

  defp refresh(
         %{assigns: %{tab: "files", commit: nil, dirs: dirs, refresh_offset: offset}} = socket
       ) do
    # Don't stat every expanded folder on every tick. Rotate through the open pages.
    keys = Enum.sort(Map.keys(dirs))
    start = rem(offset, length(keys))

    keys
    |> Enum.drop(start)
    |> Enum.take(3)
    |> Enum.reduce(assign(socket, refresh_offset: start + 3), fn dir, acc ->
      case acc.assigns.dirs[dir] do
        %{page: page} -> load_dir(acc, dir, page)
        nil -> acc
      end
    end)
  end

  defp refresh(%{assigns: %{tab: "changes", commit: nil} = a} = socket) do
    case Backend.review_workspace(a.session_id, %{dir: "", page: 0, changes?: true}) do
      {:ok, %{git: :not_git} = browser} ->
        socket
        |> assign(git_available?: false, tab: "files", browser_error: nil)
        |> put_dir("", 0, {:ok, browser})

      {:ok, browser} ->
        assign(socket,
          browser: browser,
          browser_error: nil,
          git_available?: true,
          session: %{a.session | archived: browser.archived}
        )

      {:error, reason} ->
        assign(socket, browser: nil, browser_error: error_message(reason))
    end
  end

  defp refresh(socket), do: socket

  defp sync_refresh_timer(%{assigns: a} = socket) do
    should_poll? =
      connected?(socket) and a.session.archived != true and is_nil(a.commit) and
        a.tab in ["files", "changes"]

    case {a.refresh_timer, should_poll?} do
      {nil, true} ->
        assign(socket, :refresh_timer, Process.send_after(self(), :review_refresh, @refresh_ms))

      {timer, false} when not is_nil(timer) ->
        Process.cancel_timer(timer)
        assign(socket, :refresh_timer, nil)

      _ ->
        socket
    end
  end

  defp load_history(%{assigns: a} = socket, page) do
    case Backend.review_workspace(a.session_id, %{history: page}) do
      {:ok, history} ->
        assign(socket,
          history: history,
          history_page: page,
          browser_error: nil,
          session: %{a.session | archived: history.archived}
        )

      {:error, reason} ->
        assign(socket, browser_error: error_message(reason))
    end
  end

  defp load_dir(%{assigns: a} = socket, dir, page) do
    params = %{dir: dir, page: page, changes?: false}
    params = if a.commit, do: Map.put(params, :commit, a.commit.id), else: params
    put_dir(socket, dir, page, Backend.review_workspace(a.session_id, params))
  end

  defp put_dir(%{assigns: a} = socket, dir, page, result) do
    {listing, error, archived} =
      case result do
        {:ok, listing} ->
          entries = Enum.sort_by(listing.entries, &{&1.type != "dir", &1.name})
          {%{listing | entries: entries}, nil, listing.archived}

        {:error, :enoent} when dir == "" and not is_nil(a.commit) ->
          {nil, "This directory does not exist in the selected commit.", a.session.archived}

        {:error, reason} ->
          {nil, error_message(reason), a.session.archived}
      end

    visible = for entry <- (listing && listing.entries) || [], entry.type == "dir", do: entry.path

    dirs =
      for %{type: "dir", path: path} <- get_in(a.dirs, [dir, :listing, :entries]) || [],
          path not in visible,
          reduce: a.dirs do
        dirs -> close_dir(dirs, path)
      end

    assign(socket,
      dirs: Map.put(dirs, dir, %{page: page, listing: listing, error: error}),
      session: %{a.session | archived: archived}
    )
  end

  defp close_dir(dirs, dir) do
    Map.reject(dirs, fn {path, _} -> path == dir or String.starts_with?(path, dir <> "/") end)
  end

  defp next_page(page, _, "prev") when page > 0, do: page - 1
  defp next_page(page, %{next?: true}, "next") when page < 100_000, do: page + 1
  defp next_page(_, _, _), do: nil

  attr :dir, :string, required: true
  attr :dirs, :map, required: true
  attr :file, :map, required: true

  defp file_tree(assigns) do
    assigns = assign(assigns, :node, assigns.dirs[assigns.dir])

    ~H"""
    <div :if={@node} id={tree_id(@dir)}>
      <p :if={@node.error} class="review-hint muted" role="status">{@node.error}</p>
      <p :if={@node.listing && @node.listing.entries == []} class="review-hint muted">
        No reviewable files on this page.
      </p>
      <ul :if={@node.listing} class={["review-list", @dir != "" && "review-subtree"]}>
        <li :for={entry <- @node.listing.entries}>
          <%= if entry.type == "dir" do %>
            <% expanded? = Map.has_key?(@dirs, entry.path) %>
            <button
              type="button"
              class="review-file review-folder mono"
              phx-click="review_dir"
              phx-value-dir={entry.path}
              aria-expanded={to_string(expanded?)}
              aria-controls={if expanded?, do: tree_id(entry.path)}
              title={entry.path}
            ><span aria-hidden="true">{if expanded?, do: "▾", else: "▸"}</span>{entry.name}/</button>
            <.file_tree :if={expanded?} dir={entry.path} dirs={@dirs} file={@file} />
          <% else %>
            <button
              type="button"
              class="review-file review-tree-file mono"
              phx-click="review_open"
              phx-value-path={entry.path}
              aria-current={if @file && @file.path == entry.path, do: "true"}
              title={entry.path}
            >{entry.name}</button>
          <% end %>
        </li>
      </ul>
      <.pager page={@node.page} listing={@node.listing} event="review_page" dir={@dir} />
    </div>
    """
  end

  attr :page, :integer, required: true
  attr :listing, :map, required: true
  attr :event, :string, required: true
  attr :dir, :string, default: nil

  defp pager(assigns) do
    ~H"""
    <div :if={@page > 0 || (@listing && @listing.next?)} class="review-toolbar review-pager">
      <button
        type="button"
        class="btn btn-sm"
        phx-click={@event}
        phx-value-dir={@dir}
        phx-value-direction="prev"
        disabled={@page == 0}
      >Previous</button>
      <small class="muted">Page {@page + 1}</small>
      <button
        type="button"
        class="btn btn-sm"
        phx-click={@event}
        phx-value-dir={@dir}
        phx-value-direction="next"
        disabled={!@listing || !@listing.next?}
      >Next</button>
    </div>
    """
  end

  defp tree_id(dir), do: "review-dir-" <> Base.url_encode64(dir, padding: false)

  defp deleted?(%{status: status}), do: status == "D"

  defp deleted?(entry),
    do: entry[:working] == "D" || (entry[:staged] == "D" && !entry[:untracked])

  defp initial_file(path) do
    if ReviewPath.valid?(path),
      do: %{path: path, deleted?: false, changed?: false},
      else: nil
  end

  defp reveal_initial_file(%{assigns: %{file: %{path: path}}} = socket) do
    path
    |> Path.dirname()
    |> case do
      "." -> []
      dir -> dir |> Path.split() |> Enum.scan(&Path.join(&2, &1))
    end
    |> Enum.reduce(socket, fn dir, acc ->
      parent = Path.dirname(dir)
      parent = if parent == ".", do: "", else: parent

      if Enum.any?(
           get_in(acc.assigns.dirs, [parent, :listing, :entries]) || [],
           &(&1.path == dir && &1.type == "dir")
         ) do
        load_dir(acc, dir, 0)
      else
        acc
      end
    end)
  end

  defp reveal_initial_file(socket), do: socket

  defdelegate error_message(reason), to: FilePane
end
