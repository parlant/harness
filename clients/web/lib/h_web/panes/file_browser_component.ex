defmodule HWeb.Panes.FileBrowserComponent do
  @moduledoc """
  Reusable `Phoenix.LiveComponent` wrapping `HWeb.ReviewLive.State` and
  `HWeb.ReviewLive.Components` so the workspace file tree, Git working-tree
  changes, and commit history browser can be mounted inside any dynamic
  workbench pane or standalone browser tab.

  All tree expand/collapse, tab-switch, commit lookup, and pagination events
  target `@myself`. Selecting a file sends `{:workbench_open_file, payload}` to
  `self()` (or invokes `on_open_file.(payload)` when a 1-arity callback is
  provided).
  """

  use HWeb, :live_component

  alias HWeb.{Backend, CatalogState, ReviewNavigation}
  alias HWeb.ReviewLive.{Components, State}

  @optional %{
    conversation_id: "1",
    session: nil,
    initial_tab: "files",
    initial_commit: nil,
    selected_path: nil,
    on_open_file: nil
  }

  @doc false
  def fetch_initial_root_dir(lv_pid, dom_id, session_id, init_key) when is_pid(lv_pid) do
    result = Backend.review_workspace(session_id, %{dir: "", page: 0, changes?: false})

    Phoenix.LiveView.send_update(lv_pid, __MODULE__,
      id: dom_id,
      async_initial_dir: {init_key, result}
    )
  end

  @impl true
  def update(%{async_initial_dir: {init_key, result}}, socket) do
    if socket.assigns[:browser_init_key] == init_key do
      {review, next_archived?} =
        State.apply_root_dir_result(
          socket.assigns.review || State.new(),
          result,
          socket.assigns[:archived?] == true
        )

      {:ok,
       socket
       |> assign(review: review, archived?: next_archived?, loading_initial?: false)
       |> sync_active_file()}
    else
      {:ok, socket}
    end
  end

  @impl true
  def update(assigns, socket) do
    assigns = Map.merge(@optional, assigns)
    tab = normalize_tab(assigns.initial_tab)
    commit = normalize_commit(assigns.initial_commit)
    archived? = CatalogState.archived?(assigns.session)
    init_key = {assigns.session_id, tab, commit}

    socket =
      socket
      |> assign(
        id: assigns.id,
        session_id: assigns.session_id,
        conversation_id: assigns.conversation_id,
        session: assigns.session,
        initial_tab: tab,
        initial_commit: commit,
        selected_path: assigns.selected_path,
        on_open_file: assigns.on_open_file
      )
      |> assign_new(:commit_form, fn -> to_form(%{"ref" => ""}) end)
      |> assign_new(:loading_initial?, fn -> false end)

    socket =
      if socket.assigns[:browser_init_key] != init_key do
        init_browser_state(socket, %{
          session_id: assigns.session_id,
          tab: tab,
          commit: commit,
          archived?: archived?,
          init_key: init_key
        })
      else
        assign_new(socket, :archived?, fn -> archived? end)
      end

    {:ok, sync_active_file(socket)}
  end

  @impl true
  def handle_event("review_tab", %{"tab" => tab}, socket) when tab in ["changes", "files"] do
    a = socket.assigns
    {next_review, archived?} = State.select_tab(a.review, tab, a.session_id, a.archived?)

    {:noreply,
     socket
     |> assign(review: next_review, archived?: archived?)
     |> sync_active_file()}
  end

  @impl true
  def handle_event("review_history", _params, socket) do
    a = socket.assigns
    {next_review, archived?} = State.open_history(a.review, a.session_id, a.archived?)

    {:noreply,
     socket
     |> assign(review: next_review, archived?: archived?, commit_form: to_form(%{"ref" => ""}))
     |> sync_active_file()}
  end

  @impl true
  def handle_event("review_working", _params, socket) do
    a = socket.assigns
    {next_review, archived?} = State.open_working_tree(a.review, a.session_id, a.archived?)

    {:noreply,
     socket
     |> assign(review: next_review, archived?: archived?)
     |> sync_active_file()}
  end

  @impl true
  def handle_event(
        "review_history_page",
        %{"direction" => direction},
        %{assigns: %{review: %State{tab: "history"}} = a} = socket
      ) do
    case State.paginate_history(a.review, direction, a.session_id, a.archived?) do
      {:ok, next_review, archived?} ->
        {:noreply, assign(socket, review: next_review, archived?: archived?)}

      :noop ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event(
        "review_commit",
        %{"ref" => ref},
        %{assigns: %{review: %State{tab: "history"}} = a} = socket
      ) do
    case State.open_commit(a.review, a.session_id, ref, a.archived?) do
      {:ok, next_review, archived?} ->
        {:noreply,
         socket
         |> assign(
           review: next_review,
           archived?: archived?,
           commit_form: to_form(%{"ref" => ""})
         )
         |> sync_active_file()}

      {:error, next_review} ->
        {:noreply,
         assign(socket,
           review: next_review,
           commit_form: to_form(%{"ref" => if(is_binary(ref), do: ref, else: "")})
         )}
    end
  end

  @impl true
  def handle_event(
        "review_dir",
        %{"dir" => dir},
        %{assigns: %{review: %State{tab: "files"}} = a} = socket
      )
      when is_binary(dir) and byte_size(dir) in 1..4096 do
    case State.toggle_dir(a.review, dir, a.session_id, a.archived?) do
      {:ok, next_review, archived?} ->
        {:noreply, assign(socket, review: next_review, archived?: archived?)}

      {:error, next_review} ->
        {:noreply, assign(socket, review: next_review)}
    end
  end

  @impl true
  def handle_event(
        "review_page",
        %{"dir" => dir, "direction" => direction},
        %{assigns: %{review: %State{tab: "files"}} = a} = socket
      ) do
    case State.paginate_dir(a.review, dir, direction, a.session_id, a.archived?) do
      {:ok, next_review, archived?} ->
        {:noreply, assign(socket, review: next_review, archived?: archived?)}

      {:error, next_review} ->
        {:noreply, assign(socket, review: next_review)}

      :noop ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("review_open", %{"path" => path} = params, socket)
      when is_binary(path) and byte_size(path) in 1..4096 do
    case State.open_file(socket.assigns.review, path, params) do
      {:ok, next_review} ->
        file = next_review.file
        commit = next_review.commit

        payload = %{
          path: file.path,
          source: if(commit, do: commit.id, else: "working"),
          alternate_source:
            if(commit, do: commit.base, else: if(next_review.git_available?, do: "head")),
          changed?: file.changed?,
          deleted?: file.deleted?,
          commit: commit
        }

        notify_open_file(socket.assigns.on_open_file, payload)

        {:noreply,
         socket
         |> assign(:review, next_review)
         |> sync_active_file()}

      :noop ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("review_refresh", _params, socket) do
    a = socket.assigns
    {next_review, archived?} = State.refresh(a.review, a.session_id, a.archived?)
    {:noreply, assign(socket, review: next_review, archived?: archived?)}
  end

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="wb-file-browser" data-file-browser>
      <div class="wb-file-browser-head">
        <p :if={@session && @session.cwd} class="review-cwd mono muted" title={@session.cwd}>
          {@session.cwd}
        </p>
        <div class="review-toolbar" aria-label="Review source">
          <button
            :if={@review.git_available? and (not is_nil(@review.commit) or @review.tab == "history")}
            type="button"
            class="btn btn-sm"
            phx-click="review_working"
            phx-target={@myself}
          >
            ← Working tree
          </button>
          <button
            :if={@review.git_available? and @review.tab != "history"}
            type="button"
            class="btn btn-sm"
            phx-click="review_history"
            phx-target={@myself}
          >
            {if @review.commit, do: "← History", else: "History"}
          </button>
          <button
            :if={is_nil(@review.commit) and @review.tab != "history"}
            type="button"
            class="btn btn-sm"
            phx-click="review_refresh"
            phx-target={@myself}
            title="Refresh file listing"
          >
            Refresh
          </button>
        </div>
        <div :if={@review.commit} class="review-commit-summary">
          <strong>{@review.commit.subject}</strong>
          <small class="mono muted" title={@review.commit.id}>
            {String.slice(@review.commit.id, 0, 12)} · {@review.commit.date}
          </small>
        </div>
        <div :if={@review.tab != "history"} class="review-toolbar" aria-label="File listing">
          <button
            type="button"
            class="btn btn-sm"
            phx-click="review_tab"
            phx-target={@myself}
            phx-value-tab="files"
            aria-pressed={to_string(@review.tab == "files")}
          >
            Files
          </button>
          <button
            :if={@review.git_available?}
            type="button"
            class="btn btn-sm"
            phx-click="review_tab"
            phx-target={@myself}
            phx-value-tab="changes"
            aria-pressed={to_string(@review.tab == "changes")}
          >
            Git changes
          </button>
        </div>
      </div>

      <p :if={@review.browser_error} class="review-hint muted" role="status">
        {@review.browser_error}
      </p>

      <div class="wb-file-browser-body">
        <div :if={@review.tab == "history"} id={@id <> "-history"}>
          <.form
            for={@commit_form}
            id={@id <> "-commit-form"}
            phx-submit="review_commit"
            phx-target={@myself}
            class="review-toolbar review-commit-form"
          >
            <label for={@id <> "-commit-ref"} class="muted">Jump to a commit</label>
            <div>
              <input
                id={@id <> "-commit-ref"}
                class="input mono"
                name={@commit_form[:ref].name}
                value={@commit_form[:ref].value}
                placeholder="Commit hash"
                maxlength="64"
                required
              />
              <button type="submit" class="btn btn-sm">Open</button>
            </div>
          </.form>
          <p
            :if={not is_nil(@review.history) and @review.history.commits == []}
            class="review-hint muted"
          >
            No commits.
          </p>
          <ul :if={@review.history} class="review-list">
            <li :for={commit <- @review.history.commits}>
              <button
                type="button"
                class="review-file review-commit-summary"
                phx-click="review_commit"
                phx-target={@myself}
                phx-value-ref={commit.id}
              >
                <span>{commit.subject}</span>
                <small class="mono muted">{String.slice(commit.id, 0, 12)} · {commit.date}</small>
              </button>
            </li>
          </ul>
          <Components.pager
            page={@review.history_page}
            listing={@review.history}
            event="review_history_page"
            target={@myself}
          />
        </div>

        <div :if={@review.tab == "changes" and not is_nil(@review.browser)} id={@id <> "-changes"}>
          <p :if={@review.commit} class="review-hint muted">
            {commit_base_label(@review.commit.base)}
          </p>
          <%= if is_map(@review.browser.git) do %>
            <p
              :if={@review.browser.git.entries == [] and not @review.browser.git.truncated?}
              class="review-hint muted"
            >
              {if @review.commit, do: "No changes in this directory.", else: "No git changes."}
            </p>
            <p :if={@review.browser.git.truncated?} class="review-hint muted">
              Change list capped. Use Files for the full tree.
            </p>
            <ul class="review-list">
              <li :for={entry <- @review.browser.git.entries}>
                <Components.change_entry
                  entry={entry}
                  commit={@review.commit}
                  target={@myself}
                  current?={not is_nil(@active_file) and @active_file.path == entry.path}
                />
              </li>
            </ul>
          <% else %>
            <p :if={@review.browser.git != :parent_unavailable} class="review-hint muted">
              Git changes unavailable. Browse Files instead.
            </p>
          <% end %>
        </div>

        <div :if={@review.tab == "files"} id={@id <> "-files"}>
          <p :if={@loading_initial?} class="review-hint muted" role="status">Loading files…</p>
          <Components.file_tree
            :if={not @loading_initial?}
            dir=""
            dirs={@review.dirs}
            file={@active_file}
            target={@myself}
            id_prefix={@id}
          />
        </div>
      </div>
    </div>
    """
  end

  defp init_browser_state(
         socket,
         %{session_id: session_id, tab: "files", commit: nil, archived?: archived?, init_key: key}
       ) do
    if Backend.impl() == HWeb.Backend.HTTP and connected?(socket) and
         not is_nil(Process.whereis(HWeb.TaskSupervisor)) do
      dom_id = socket.assigns.id
      lv_pid = self()

      _ =
        Task.Supervisor.start_child(
          HWeb.TaskSupervisor,
          __MODULE__,
          :fetch_initial_root_dir,
          [lv_pid, dom_id, session_id, key]
        )

      assign(socket,
        browser_init_key: key,
        review: State.new(),
        archived?: archived?,
        loading_initial?: true
      )
    else
      result = Backend.review_workspace(session_id, %{dir: "", page: 0, changes?: false})
      {review, next_archived?} = State.apply_root_dir_result(State.new(), result, archived?)

      assign(socket,
        browser_init_key: key,
        review: review,
        archived?: next_archived?,
        loading_initial?: false
      )
    end
  end

  defp init_browser_state(
         socket,
         %{session_id: session_id, tab: tab, commit: commit, archived?: archived?, init_key: key}
       ) do
    cursor = %ReviewNavigation{tab: tab, commit: commit}

    {review, next_archived?} =
      State.restore_cursor(State.new(), session_id, archived?, cursor)

    assign(socket,
      browser_init_key: key,
      review: review,
      archived?: next_archived?,
      loading_initial?: false
    )
  end

  defp sync_active_file(socket) do
    selected_path = socket.assigns.selected_path

    active_file =
      cond do
        is_binary(selected_path) and selected_path != "" -> %{path: selected_path}
        not is_nil(socket.assigns.review.file) -> socket.assigns.review.file
        true -> nil
      end

    assign(socket, :active_file, active_file)
  end

  defp notify_open_file(callback, payload) when is_function(callback, 1) do
    callback.(payload)
  end

  defp notify_open_file(_callback, payload) do
    send(self(), {:workbench_open_file, payload})
  end

  defp normalize_tab(tab) when tab in ["files", "changes", "history"], do: tab
  defp normalize_tab(_), do: "files"

  defp normalize_commit(commit) when is_binary(commit) and commit != "", do: commit
  defp normalize_commit(_), do: nil

  defp commit_base_label("empty"), do: "Changes in the initial commit"

  defp commit_base_label(nil),
    do: "The parent isn't available locally. Use Files to browse this commit."

  defp commit_base_label(base), do: "Changes from first parent #{String.slice(base, 0, 12)}"
end
