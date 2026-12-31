defmodule HWeb.SessionLive.SidebarComponents do
  @moduledoc """
  Stateless function components for the `HWeb.SessionLive` right-hand details
  sidebar (`aside#session-details`), built-in sections, conversation branch
  switcher rows, and extension sidebar slots.
  """

  use HWeb, :html

  alias HWeb.{CatalogState, InboxComponents, InboxFilter}
  alias HWeb.SessionLive.FolderNav

  attr :sidebar_items, :list, required: true
  attr :sidebar_context, :map, required: true
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :session, :map, default: nil
  attr :session_parent, :map, default: nil
  attr :session_tags, :list, default: []
  attr :tag_error, :string, default: nil
  attr :profile, :map, default: nil
  attr :cursor_seq, :any, default: nil
  attr :usage_summary, :string, default: nil
  attr :usage_details, :map, default: %{}
  attr :extension_status_summary, :string, default: ""
  attr :conversations, :list, default: []
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :folder_nav, FolderNav, required: true
  attr :error_banner, :string, default: nil
  attr :docked?, :boolean, default: false
  attr :show_dock_action?, :boolean, default: true

  def session_sidebar(assigns) do
    ~H"""
    <aside
      id="session-details"
      class={["session-sidebar", @docked? && "is-docked"]}
      data-pane-docked={if(@docked?, do: "true")}
      aria-labelledby="session-details-title"
      hidden={not @docked?}
    >
      <header class="app-panel-header">
        <h2 id="session-details-title">Session details</h2>
        <div class="session-sidebar-header-actions">
          <button
            :if={not @docked? and @show_dock_action?}
            id="session-details-dock-button"
            type="button"
            class="bar-button"
            phx-click="wb_open_pane"
            phx-value-kind="sidebar"
            phx-value-position="right"
            phx-value-ratio="0.72"
            aria-label="Dock session sidebar as pane"
            title="Dock as movable pane"
          >
            <.icon name={:columns_2} class="icon-xs" />
          </button>
          <button
            :if={not @docked?}
            type="button"
            class="bar-button"
            data-session-sidebar-toggle
            aria-label="Close session sidebar"
            title="Close"
          >
            <.icon name={:x} />
          </button>
        </div>
      </header>
      <p :if={@error_banner} class="flash-banner flash-error session-sidebar-error" role="alert">
        {@error_banner}
      </p>
      <.sidebar_item
        :for={item <- @sidebar_items}
        item={item}
        sidebar_context={if(item[:kind] != :builtin, do: @sidebar_context)}
        session_id={@session_id}
        conversation_id={@conversation_id}
        session={@session}
        session_parent={@session_parent}
        session_tags={@session_tags}
        tag_error={@tag_error}
        profile={@profile}
        cursor_seq={@cursor_seq}
        usage_summary={@usage_summary}
        usage_details={@usage_details}
        extension_status_summary={@extension_status_summary}
        conversations={@conversations}
        inbox_filter={@inbox_filter}
        from_inbox?={@from_inbox?}
        folder_nav={@folder_nav}
      />
    </aside>
    """
  end

  attr :item, :map, required: true
  attr :sidebar_context, :map, default: nil
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :session, :map, default: nil
  attr :session_parent, :map, default: nil
  attr :session_tags, :list, default: []
  attr :tag_error, :string, default: nil
  attr :profile, :map, default: nil
  attr :cursor_seq, :any, default: nil
  attr :usage_summary, :string, default: nil
  attr :usage_details, :map, default: %{}
  attr :extension_status_summary, :string, default: ""
  attr :conversations, :list, default: []
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :folder_nav, FolderNav, required: true

  def sidebar_item(%{item: %{kind: :builtin, id: "session-meta"}} = assigns) do
    ~H"""
    <div class="sidebar-section">
      <div :if={@session && @session.archived} class="session-detail-badges">
        <span id="hdr-archived-badge" class="badge badge-warn">archived</span>
      </div>
      <div class="session-meta-lines mono muted">
        <div class="session-id-label">id: {@session_id}</div>
        <div :if={@session} id="hdr-harness" class="session-harness">
          harness: {@session.harness_id || "coding"}
        </div>
        <div :if={@session} class="session-cwd">{@session.env_id}: {@session.cwd}</div>
        <div :if={@usage_summary} id="hdr-usage">{@usage_summary}</div>
        <div id="hdr-cost">{@usage_details[:cost]}</div>
        <div id="hdr-cache">{@usage_details[:cache]}</div>
        <div id="hdr-coverage">{@usage_details[:coverage]}</div>
        <div class="session-usage-scope">Cumulative conversation usage · current run unavailable</div>
        <div :if={@extension_status_summary != ""} id="hdr-extension-status">
          extensions: {@extension_status_summary}
        </div>
        <div>
          <span id="hdr-conv">conv: #{@conversation_id}</span>
          <span :if={not is_nil(@cursor_seq)} id="hdr-seq"> · seq: {@cursor_seq}</span>
        </div>
      </div>
    </div>
    """
  end

  def sidebar_item(%{item: %{kind: :builtin, id: "session-lineage"}} = assigns) do
    ~H"""
    <div
      :if={@session_parent}
      id="sidebar-parent-lineage"
      class="session-parent-meta muted mono sidebar-section"
    >
      <span>Spawned from</span>
      <.link
        id="header-parent-session-link"
        navigate={
          ~p"/sessions/#{@session_parent.session_id}/conversations/#{@session_parent.conversation_id}"
        }
        class="session-parent-link"
      >
        {@session_parent.session_id} conv #{@session_parent.conversation_id}
        <span :if={@session_parent.at_entry_id}> @ entry #{@session_parent.at_entry_id}</span>
      </.link>
    </div>
    """
  end

  def sidebar_item(%{item: %{kind: :builtin, id: "session-tags"}} = assigns) do
    ~H"""
    <.tag_input :if={@session} id="session-tags" tags={@session_tags} error={@tag_error} />
    """
  end

  def sidebar_item(%{item: %{kind: :builtin, id: "session-agent"}} = assigns) do
    ~H"""
    <section
      :if={@profile}
      id="session-agent"
      class="sidebar-section session-agent-bar"
      aria-label="Agent"
    >
      <span
        class="session-agent-summary"
        title={"#{@profile.provider_label} · #{@profile.model_label} · #{@profile.thinking}"}
      >
        <span class="session-agent-provider muted">{@profile.provider_label}</span>
        <span class="muted" aria-hidden="true">·</span>
        <strong class="session-agent-model">{@profile.model_label}</strong>
        <span class="muted" aria-hidden="true">·</span>
        <span class="session-agent-effort muted">{@profile.thinking}</span>
      </span>
      <button
        id="session-agent-settings"
        type="button"
        class="bar-button"
        aria-label="Change agent settings"
        title="Change agent settings"
        aria-haspopup="dialog"
        aria-controls="agent-options"
        phx-click="open_agent_settings"
        data-open-panel="agent-options"
      >
        <.icon name={:settings} />
      </button>
    </section>
    """
  end

  def sidebar_item(%{item: %{kind: :builtin, id: "session-conversations"}} = assigns) do
    ~H"""
    <div class="sidebar-section sidebar-divider">
      <h3 class="section-title">Conversations</h3>
      <ul id="branches-list" class="branch-list">
        <.conversation_branch_item
          :for={conv <- @conversations}
          conv={conv}
          session_id={@session_id}
          current_conversation_id={@conversation_id}
          session={@session}
          inbox_filter={@inbox_filter}
          from_inbox?={@from_inbox?}
        />
      </ul>
    </div>
    """
  end

  def sidebar_item(%{item: %{kind: :builtin, id: "session-inbox-switcher"}} = assigns) do
    ~H"""
    <div id="session-inbox-switcher" class="sidebar-section sidebar-divider">
      <div class="sidebar-section-head">
        <h3 class="section-title">Sessions in this folder</h3>
        <button
          :if={@folder_nav.subsessions_count > 0}
          id="session-sidebar-subsessions-toggle"
          type="button"
          aria-pressed={to_string(@folder_nav.show_subsessions?)}
          class={["inbox-pill inbox-pill-xs", @folder_nav.show_subsessions? && "is-active"]}
          phx-click="toggle_folder_subsessions"
        >
          Subsessions <span class="inbox-pill-count mono">{@folder_nav.subsessions_count}</span>
        </button>
      </div>
      <InboxComponents.workspace_tree
        id="session-sidebar-inbox-tree"
        groups={@folder_nav.groups}
        current_session_id={@session_id}
        inbox_filter={@folder_nav.filter}
        compact={true}
        show_workspace_header={false}
        empty_message="No sessions in this folder."
      />
    </div>
    """
  end

  def sidebar_item(%{item: ext_item} = assigns) do
    assigns = assign(assigns, :ext_item, ext_item)

    ~H"""
    <div id={"ext-sidebar-" <> @ext_item.id} class="ext-sidebar-slot">
      {apply(@ext_item.module, @ext_item.function, [
        %{id: @ext_item.id, ext_id: @ext_item.ext_id, sidebar: @sidebar_context}
      ])}
    </div>
    """
  end

  attr :conv, :map, required: true
  attr :session_id, :string, required: true
  attr :current_conversation_id, :string, required: true
  attr :session, :map, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false

  def conversation_branch_item(assigns) do
    conv = assigns.conv
    session = assigns.session
    branch = if session, do: CatalogState.branch(session, conv.id)
    default_title = if conv.parent, do: "Branch", else: "Original branch"
    title = (branch && branch.title) || default_title

    visible? =
      InboxFilter.show_branch?(
        assigns.inbox_filter,
        branch || %{archived: false}
      )

    can_rename? =
      not is_nil(session) and not session.archived and session.status == "ok" and
        not is_nil(branch)

    can_act? =
      not is_nil(session) and session.status == "ok" and not is_nil(branch)

    assigns =
      assign(assigns,
        branch: branch,
        title: title,
        visible?: visible?,
        can_rename?: can_rename?,
        can_act?: can_act?,
        active?: to_string(conv.id) == assigns.current_conversation_id,
        branch_path:
          InboxFilter.session_path(
            assigns.session_id,
            assigns.inbox_filter,
            assigns.from_inbox?,
            conv.id
          )
      )

    ~H"""
    <li :if={@visible?} class="branch-switcher-item">
      <.link patch={@branch_path} class={["branch-link mono", @active? && "is-active"]}>
        <span class="branch-link-main">
          <span class="branch-link-name" title={@title}>{@title}</span>
          <span class="branch-link-id">#{@conv.id}</span>
        </span>
        <span
          :if={@conv.parent}
          class="branch-link-origin muted"
          title={"from ##{@conv.parent.conversation_id}@#{@conv.parent.at}"}
        >
          from #{@conv.parent.conversation_id}@#{@conv.parent.at}
        </span>
      </.link>
      <InboxComponents.name_action
        :if={@can_rename?}
        session={@session}
        branch={@branch}
        menu_id={"session-branch-rename-#{@conv.id}"}
      />
      <InboxComponents.row_actions
        :if={@can_act?}
        session={@session}
        branch={@branch}
        menu_id={"session-branch-actions-#{@conv.id}"}
        inbox_filter={@inbox_filter}
        from_inbox={@from_inbox?}
      />
    </li>
    """
  end
end
