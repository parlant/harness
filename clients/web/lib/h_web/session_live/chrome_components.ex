defmodule HWeb.SessionLive.ChromeComponents do
  @moduledoc """
  Stateless function components for `HWeb.SessionLive` top-level chrome:
  application bar, session actions popover menu, and running context pane.
  """

  use HWeb, :html

  alias HWeb.{CatalogState, InboxComponents, InboxFilter, Layouts, Markdown, PageTitle}

  attr :session, :map, default: nil
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :inbox_filter, InboxFilter, required: true
  attr :inbox_neighbors, :map, default: nil
  attr :running_context_md, :string, default: nil
  attr :show_running_context_pane?, :boolean, default: false
  attr :workspace, :map, default: nil
  attr :workspace_presets, :map, default: nil
  attr :extension_panes, :list, default: nil

  def session_app_bar(assigns) do
    has_session? = is_binary(assigns.session_id) and assigns.session_id != ""

    title =
      if has_session?,
        do: PageTitle.session(assigns.session, assigns.session_id),
        else: "Workbench"

    has_context? = has_session? and not is_nil(assigns.running_context_md)

    title_hint =
      if has_context? do
        if assigns.show_running_context_pane?,
          do: "#{title} — click to hide running context",
          else: "#{title} — click to show running context"
      end

    tracking_label =
      if has_session? do
        "#{title} · ##{assigns.conversation_id || "1"}"
      else
        "No active session"
      end

    assigns =
      assign(assigns,
        has_session?: has_session?,
        title: title,
        tracking_label: tracking_label,
        inbox_path: InboxFilter.inbox_path(assigns.inbox_filter),
        title_click: if(has_context?, do: toggle_running_context_js()),
        title_expanded: if(has_context?, do: assigns.show_running_context_pane?),
        title_controls: if(has_context?, do: "running-context-pane"),
        title_hint: title_hint
      )

    ~H"""
    <Layouts.app_bar
      id="session-app-bar"
      title={@title}
      section={:session}
      inbox_path={@inbox_path}
      title_click={@title_click}
      title_expanded={@title_expanded}
      title_controls={@title_controls}
      title_hint={@title_hint}
      workspace={@workspace}
      workspace_presets={@workspace_presets}
      extension_panes={@extension_panes}
      session_id={@session_id}
      conversation_id={@conversation_id}
    >
      <:before_title :if={@has_session? and @inbox_neighbors}>
        <InboxComponents.inbox_caret
          direction={:previous}
          neighbor={@inbox_neighbors.previous}
          filter={@inbox_filter}
        />
      </:before_title>
      <:after_title :if={@has_session? and @inbox_neighbors}>
        <InboxComponents.inbox_caret
          direction={:next}
          neighbor={@inbox_neighbors.next}
          filter={@inbox_filter}
        />
      </:after_title>
      <:actions>
        <span
          id="wb-active-context-indicator"
          class={["badge badge-xs mono wb-context-badge", not @has_session? && "muted"]}
          data-tracking-session-id={@session_id || ""}
          data-tracking-conversation-id={if(@has_session?, do: @conversation_id, else: "")}
          title={
            if(@has_session?,
              do: "Contextual panes are tracking #{@tracking_label}",
              else: "No active session selected"
            )
          }
        >
          {@tracking_label}
        </span>
        <button
          :if={@has_session?}
          id="session-actions-button"
          type="button"
          class="bar-button"
          popovertarget="session-actions"
          aria-label="Session actions"
          title="Session actions"
        >
          <.icon name={:ellipsis} />
        </button>
      </:actions>
    </Layouts.app_bar>
    """
  end

  attr :session, :map, default: nil
  attr :cwd_missing?, :boolean, default: false
  attr :run_active?, :boolean, default: false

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
        aria-controls="session-tree-panel"
        phx-click="open_session_tree"
        data-dismiss-menu
      >
        <span>Tree</span><kbd>/tree</kbd>
      </button>
      <button
        :if={@can_review?}
        id="session-review-link"
        type="button"
        phx-click="wb_open_review_workbench"
        data-dismiss-menu
      >
        <span>Review files</span><kbd>/review</kbd>
      </button>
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
  attr :id_prefix, :string, default: ""

  def running_context_pane(assigns) do
    ~H"""
    <section
      :if={@markdown}
      id={@id_prefix <> "running-context-pane"}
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

  defp toggle_running_context_js do
    %JS{}
    |> JS.toggle_attribute({"hidden", ""}, to: "#running-context-pane")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#app-bar-title-toggle")
  end
end
