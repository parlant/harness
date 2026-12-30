defmodule HWeb.ReviewLive do
  @moduledoc """
  Workspace file tree, Git working-tree diff, and commit-history review LiveView
  scoped to a session and conversation.
  """
  use HWeb, :live_view

  alias HWeb.{
    Backend,
    CatalogState,
    FilePane,
    InboxFilter,
    Layouts,
    PageTitle,
    ReviewNavigation,
    Workbench
  }

  alias HWeb.ReviewLive.{Components, State}

  @refresh_ms 2500

  @impl true
  def mount(%{"session_id" => sid} = params, _session, socket) do
    requested_cid = params["conversation"]

    with {:ok, %{session: session, conversations: conversations}} <-
           Backend.get_session_detail(sid),
         cid = requested_cid || CatalogState.resume_conversation_id(session),
         :ok <- ensure_conversation(conversations, cid) do
      inbox_filter = InboxFilter.from_params(params)
      from_inbox? = params["from"] == "inbox"

      {:ok,
       assign(socket,
         page_title: PageTitle.review(session, sid, nil),
         session_id: sid,
         conversation_id: cid,
         session: session,
         inbox_filter: inbox_filter,
         from_inbox?: from_inbox?,
         session_path: InboxFilter.session_path(sid, inbox_filter, from_inbox?, cid),
         inbox_path: InboxFilter.inbox_path(inbox_filter),
         workspace_path: ~p"/workspaces?#{%{env_id: session.env_id, path: session.cwd}}",
         commit_form: to_form(%{"ref" => ""}),
         refresh_timer: nil,
         review: State.new()
       )}
    else
      {:error, _reason} ->
        {:ok,
         socket
         |> put_flash(:error, "Review session or conversation not found.")
         |> redirect(to: ~p"/inbox")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    cursor = ReviewNavigation.parse(params)
    a = socket.assigns

    {review, archived?} =
      if cursor == a.review.navigation do
        {a.review, a.session.archived}
      else
        State.restore_cursor(a.review, a.session_id, a.session.archived, cursor)
      end

    {:noreply,
     socket
     |> apply_review_state(State.put_navigation(review, cursor), archived?)
     |> assign(:page_title, PageTitle.review(socket.assigns.session, a.session_id, cursor.file))
     |> sync_refresh_timer()}
  end

  @impl true
  def terminate(_reason, socket) do
    if timer = socket.assigns[:refresh_timer], do: Process.cancel_timer(timer)
    :ok
  end

  @impl true
  def handle_info(:review_refresh, socket) do
    a = socket.assigns
    before_cursor = ReviewNavigation.from_state(a.review)
    {next_review, archived?} = State.refresh(a.review, a.session_id, a.session.archived)

    refreshed =
      socket
      |> assign(:refresh_timer, nil)
      |> apply_review_state(next_review, archived?)
      |> sync_refresh_timer()

    if ReviewNavigation.from_state(refreshed.assigns.review) == before_cursor do
      {:noreply, refreshed}
    else
      {:noreply, persist_navigation(refreshed)}
    end
  end

  @impl true
  def handle_event("review_tab", %{"tab" => tab}, socket) when tab in ["changes", "files"] do
    a = socket.assigns
    {next_review, archived?} = State.select_tab(a.review, tab, a.session_id, a.session.archived)

    {:noreply,
     socket
     |> apply_review_state(next_review, archived?)
     |> sync_refresh_timer()
     |> persist_navigation()}
  end

  @impl true
  def handle_event("review_history", _params, socket) do
    a = socket.assigns
    {next_review, archived?} = State.open_history(a.review, a.session_id, a.session.archived)

    {:noreply,
     socket
     |> apply_review_state(next_review, archived?)
     |> assign(:commit_form, to_form(%{"ref" => ""}))
     |> sync_refresh_timer()
     |> persist_navigation()}
  end

  @impl true
  def handle_event("review_working", _params, socket) do
    a = socket.assigns
    {next_review, archived?} = State.open_working_tree(a.review, a.session_id, a.session.archived)

    {:noreply,
     socket
     |> apply_review_state(next_review, archived?)
     |> sync_refresh_timer()
     |> persist_navigation()}
  end

  @impl true
  def handle_event(
        "review_history_page",
        %{"direction" => direction},
        %{assigns: %{review: %State{tab: "history"}} = a} = socket
      ) do
    case State.paginate_history(a.review, direction, a.session_id, a.session.archived) do
      {:ok, next_review, archived?} ->
        {:noreply,
         socket
         |> apply_review_state(next_review, archived?)
         |> persist_navigation()}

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
    case State.open_commit(a.review, a.session_id, ref, a.session.archived) do
      {:ok, next_review, archived?} ->
        {:noreply,
         socket
         |> apply_review_state(next_review, archived?)
         |> assign(:commit_form, to_form(%{"ref" => ""}))
         |> sync_refresh_timer()
         |> persist_navigation()}

      {:error, next_review} ->
        {:noreply,
         socket
         |> assign(:review, next_review)
         |> assign(:commit_form, to_form(%{"ref" => if(is_binary(ref), do: ref, else: "")}))}
    end
  end

  @impl true
  def handle_event(
        "review_dir",
        %{"dir" => dir},
        %{assigns: %{review: %State{tab: "files"}} = a} = socket
      )
      when is_binary(dir) and byte_size(dir) in 1..4096 do
    case State.toggle_dir(a.review, dir, a.session_id, a.session.archived) do
      {:ok, next_review, archived?} ->
        {:noreply,
         socket
         |> apply_review_state(next_review, archived?)
         |> persist_navigation()}

      {:error, next_review} ->
        {:noreply, assign(socket, :review, next_review)}
    end
  end

  @impl true
  def handle_event(
        "review_page",
        %{"dir" => dir, "direction" => direction},
        %{assigns: %{review: %State{tab: "files"}} = a} = socket
      ) do
    case State.paginate_dir(a.review, dir, direction, a.session_id, a.session.archived) do
      {:ok, next_review, archived?} ->
        {:noreply,
         socket
         |> apply_review_state(next_review, archived?)
         |> persist_navigation()}

      {:error, next_review} ->
        {:noreply, assign(socket, :review, next_review)}

      :noop ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("review_open", %{"path" => path} = params, socket)
      when is_binary(path) and byte_size(path) in 1..4096 do
    case State.open_file(socket.assigns.review, path, params) do
      {:ok, next_review} ->
        {:noreply,
         socket
         |> assign(:review, next_review)
         |> persist_navigation()}

      :noop ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp ensure_conversation(conversations, cid) when is_list(conversations) do
    if Enum.any?(conversations, &(&1.id == cid)) do
      :ok
    else
      {:error, :conversation_not_found}
    end
  end

  defp apply_review_state(socket, %State{} = review, archived?) do
    session = %{socket.assigns.session | archived: archived?}
    assign(socket, review: review, session: session)
  end

  defp persist_navigation(%{assigns: a} = socket) do
    cursor = ReviewNavigation.from_state(a.review)
    query = ReviewNavigation.params(cursor)
    query = Map.put(query, "conversation", a.conversation_id)
    query = Map.merge(InboxFilter.params(a.inbox_filter), query)
    query = if a.from_inbox?, do: Map.put(query, "from", "inbox"), else: query

    destination = ~p"/sessions/#{a.session_id}/review?#{query}"

    if byte_size(destination) <= 7_500 and ReviewNavigation.fits?(cursor) do
      socket
      |> assign(:review, State.put_navigation(a.review, cursor))
      |> push_patch(to: destination, replace: true)
    else
      previous_cursor = a.review.navigation || %ReviewNavigation{}

      {restored, archived?} =
        State.restore_cursor(a.review, a.session_id, a.session.archived, previous_cursor)

      errored =
        State.put_error(
          restored,
          "This review address is too long. Close folders or shorten the file path before navigating."
        )

      apply_review_state(socket, errored, archived?)
    end
  end

  defp sync_refresh_timer(%{assigns: a} = socket) do
    should_poll? = connected?(socket) and State.should_poll?(a.review, a.session.archived == true)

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
end
