defmodule HWeb.SessionLive.ChromeComponents do
  @moduledoc """
  Stateless function components for `HWeb.SessionLive` top-level chrome:
  application bar, session actions popover menu, running context pane, and
  split-pane file review aside.
  """

  use HWeb, :html

  alias HWeb.{CatalogState, InboxComponents, InboxFilter, Layouts, Markdown, PageTitle}

  attr :session, :map, default: nil
  attr :session_id, :string, required: true
  attr :inbox_filter, InboxFilter, required: true
  attr :inbox_neighbors, :map, default: nil
  attr :running_context_md, :string, default: nil
  attr :show_running_context_pane?, :boolean, default: false
  attr :review_file, :string, default: nil
  attr :sidebar_docked?, :boolean, default: false

  def session_app_bar(assigns) do
    title = PageTitle.session(assigns.session, assigns.session_id)
    has_context? = not is_nil(assigns.running_context_md)

    title_hint =
      if has_context? do
        if assigns.show_running_context_pane?,
          do: "#{title} — click to hide running context",
          else: "#{title} — click to show running context"
      end

    assigns =
      assign(assigns,
        title: title,
        inbox_path: InboxFilter.inbox_path(assigns.inbox_filter),
        title_click: if(has_context?, do: toggle_running_context_js()),
        title_expanded: if(has_context?, do: assigns.show_running_context_pane?),
        title_controls: if(has_context?, do: "running-context-pane"),
        title_hint: title_hint
      )

    ~H"""
    <Layouts.app_bar
      title={@title}
      section={:session}
      inbox_path={@inbox_path}
      title_click={@title_click}
      title_expanded={@title_expanded}
      title_controls={@title_controls}
      title_hint={@title_hint}
    >
      <:before_title :if={@inbox_neighbors}>
        <InboxComponents.inbox_caret
          direction={:previous}
          neighbor={@inbox_neighbors.previous}
          filter={@inbox_filter}
        />
      </:before_title>
      <:after_title :if={@inbox_neighbors}>
        <InboxComponents.inbox_caret
          direction={:next}
          neighbor={@inbox_neighbors.next}
          filter={@inbox_filter}
        />
      </:after_title>
      <:actions>
        <button
          id="session-layout-button"
          type="button"
          class="bar-button"
          popovertarget="session-layout-menu"
          aria-label="Workspace layout"
          title="Workspace layout & presets"
        >
          <.icon name={:layout_grid} />
        </button>
        <button
          id="session-actions-button"
          type="button"
          class="bar-button"
          popovertarget="session-actions"
          aria-label="Session actions"
          title="Session actions"
        >
          <.icon name={:ellipsis} />
        </button>
        <button
          id="session-details-button"
          type="button"
          class="bar-button"
          aria-controls="session-details"
          aria-expanded={to_string(@sidebar_docked?)}
          data-session-sidebar-toggle
          aria-label="Session sidebar"
          title="Session sidebar"
          hidden={not is_nil(@review_file) or @sidebar_docked?}
        >
          <.icon name={:panel_right} />
        </button>
      </:actions>
    </Layouts.app_bar>
    """
  end

  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :session, :map, default: nil
  attr :cwd_missing?, :boolean, default: false
  attr :run_active?, :boolean, default: false
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false

  def session_actions_menu(assigns) do
    session = assigns.session
    live_session? = not is_nil(session) and session.status != "archived"

    assigns =
      assign(assigns,
        can_create_new?: not is_nil(session) and not assigns.cwd_missing?,
        can_review?: live_session? and not assigns.cwd_missing?,
        can_triage_or_archive?: live_session? and not session.archived,
        can_unarchive?: live_session? and session.archived,
        attention_label:
          if(not is_nil(session) and CatalogState.marked_for_attention?(session),
            do: "Mark as read",
            else: "Mark for attention"
          ),
        review_path:
          InboxFilter.review_path(
            assigns.session_id,
            assigns.inbox_filter,
            assigns.from_inbox?,
            assigns.conversation_id
          )
      )

    ~H"""
    <div
      id="session-actions"
      class="app-menu session-actions-menu"
      popover
      aria-label="Session actions"
    >
      <button
        id="session-new-button"
        type="button"
        phx-click="new_session"
        disabled={not @can_create_new?}
        data-dismiss-menu
      >
        <span>New</span><kbd>/new</kbd>
      </button>
      <button
        id="session-tree-button"
        type="button"
        aria-haspopup="dialog"
        aria-controls="session-tree-panel"
        phx-click="open_session_tree"
        data-dismiss-menu
      >
        <span>Tree</span><kbd>/tree</kbd>
      </button>
      <.link :if={@can_review?} id="session-review-link" navigate={@review_path}>
        <span>Review files</span><kbd>/review</kbd>
      </.link>
      <button
        :if={@can_triage_or_archive?}
        id="session-attention-toggle"
        type="button"
        phx-click="toggle_session_attention"
        disabled={@run_active?}
        data-dismiss-menu
      >
        <span>{@attention_label}</span><kbd>/attention</kbd>
      </button>
      <button
        :if={@can_triage_or_archive?}
        id="archive-session-btn"
        type="button"
        phx-click="archive_current_session"
        title="Archive and unload this session"
        data-dismiss-menu
      >
        <span>Archive</span><kbd>/archive</kbd>
      </button>
      <button
        :if={@can_unarchive?}
        id="unarchive-session-btn"
        type="button"
        phx-click="unarchive_current_session"
        data-dismiss-menu
      >
        <span>Unarchive</span><kbd>/archive off</kbd>
      </button>
    </div>
    """
  end

  attr :session_id, :string, required: true
  attr :markdown, :string, default: nil
  attr :open?, :boolean, default: false

  def running_context_pane(assigns) do
    ~H"""
    <section
      :if={@markdown}
      id="running-context-pane"
      class="running-context-pane"
      aria-label="Running context"
      hidden={not @open?}
      phx-mounted={JS.ignore_attributes(["hidden"])}
    >
      <div class="running-context-pane-inner markdown running-context-body">
        {Markdown.render(@markdown, @session_id)}
      </div>
    </section>
    """
  end

  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :review_file, :string, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :close_review_path, :string, required: true

  def file_review_aside(assigns) do
    full_review_path =
      if assigns.review_file do
        InboxFilter.review_path(
          assigns.session_id,
          assigns.inbox_filter,
          assigns.from_inbox?,
          assigns.conversation_id,
          assigns.review_file
        )
      end

    assigns = assign(assigns, :full_review_path, full_review_path)

    ~H"""
    <aside
      :if={@review_file}
      id="session-file-review"
      class="session-file-pane"
      data-review-file={@review_file}
      aria-labelledby="session-file-review-title"
    >
      <header class="app-panel-header">
        <h2 id="session-file-review-title" tabindex="-1">File review</h2>
        <div class="session-file-actions">
          <.link class="btn btn-sm" navigate={@full_review_path}>Open full review</.link>
          <.link
            id="close-session-file-review"
            class="bar-button"
            patch={@close_review_path}
            replace
            aria-label="Close file review"
            title="Close file review"
          >
            <.icon name={:x} />
          </.link>
        </div>
      </header>
      <.live_component
        module={HWeb.FilePane}
        id="session-file-pane"
        session_id={@session_id}
        conversation_id={@conversation_id}
        path={@review_file}
        source="working"
        source_label="Working file"
        readonly?={true}
      />
    </aside>
    """
  end

  defp toggle_running_context_js do
    JS.toggle_attribute({"hidden", ""}, to: "#running-context-pane")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#app-bar-title-toggle")
  end
end
