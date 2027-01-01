defmodule HWeb.SessionLive.SidebarComponents do
  @moduledoc """
  Stateless function components for the modular `HWeb.SessionLive` details
  pane (`aside#session-details`), built-in sections, conversation branch
  switcher pane, and extension sidebar slots.
  """

  use HWeb, :html

  alias HWeb.{CatalogState, Extensions, InboxComponents, InboxFilter}

  @builtin_sidebar_items [
    %{id: "session-agent", kind: :builtin},
    %{id: "session-meta", kind: :builtin},
    %{id: "session-lineage", kind: :builtin},
    %{id: "session-tags", kind: :builtin},
    %{id: "session-conversations", kind: :builtin},
    %{id: "session-inbox-switcher", kind: :builtin}
  ]

  @excluded_sidebar_ids ["session-conversations", "session-inbox-switcher"]

  @doc "Returns ordered built-in and extension sidebar items."
  @spec ordered_items() :: [map()]
  def ordered_items do
    Extensions.order_sidebar_items(@builtin_sidebar_items, Extensions.sidebar_items())
  end

  @doc "Formats extension status namespaces and sorted `k=v` pairs into a single-line summary."
  @spec format_extension_status_summary(term()) :: String.t()
  def format_extension_status_summary(%{"extensions" => extensions})
      when is_map(extensions) and map_size(extensions) > 0 do
    extensions
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join(" · ", fn {ns, data} ->
      details =
        if is_map(data) do
          data
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
        else
          inspect(data)
        end

      if details == "", do: ns, else: "#{ns} (#{details})"
    end)
  end

  def format_extension_status_summary(_), do: ""

  attr :sidebar_items, :list, required: true
  attr :sidebar_context, :map, required: true
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :session, :map, default: nil
  attr :session_parent, :map, default: nil
  attr :session_tags, :list, default: []
  attr :tag_error, :string, default: nil
  attr :profile, :map, default: nil
  attr :cursor_seq, :any, default: nil
  attr :usage_summary, :string, default: nil
  attr :usage_details, :map, default: %{}
  attr :extension_status_summary, :string, default: ""
  attr :error_banner, :string, default: nil

  def session_sidebar(assigns) do
    visible_items =
      Enum.reject(assigns.sidebar_items, fn item ->
        item[:kind] == :builtin and item[:id] in @excluded_sidebar_ids
      end)

    assigns =
      assign(assigns,
        visible_items: visible_items,
        has_active_session?: is_binary(assigns.session_id) and assigns.session_id != ""
      )

    ~H"""
    <aside
      id="session-details"
      class="session-sidebar is-docked"
      data-pane-docked="true"
      aria-label="Session details"
    >
      <%= if @has_active_session? do %>
        <p :if={@error_banner} class="flash-banner flash-error session-sidebar-error" role="alert">
          {@error_banner}
        </p>
        <.sidebar_item
          :for={item <- @visible_items}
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
        />
      <% else %>
        <div class="wb-pane-empty" data-contextual-empty="sidebar">
          <p class="muted">No active session selected — open or focus a session pane.</p>
        </div>
      <% end %>
    </aside>
    """
  end

  attr :conversations, :list, default: []
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :session, :map, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :open_pane_event, :string, default: nil

  def conversations_pane(assigns) do
    assigns =
      assign(
        assigns,
        :has_active_session?,
        is_binary(assigns.session_id) and assigns.session_id != ""
      )

    ~H"""
    <div id="session-conversations-pane" class="wb-sidebar-pane">
      <%= if @has_active_session? do %>
        <ul id="branches-list" class="branch-list">
          <.conversation_branch_item
            :for={conv <- @conversations}
            conv={conv}
            session_id={@session_id}
            current_conversation_id={@conversation_id}
            session={@session}
            inbox_filter={@inbox_filter}
            from_inbox?={@from_inbox?}
            open_pane_event={@open_pane_event}
          />
        </ul>
      <% else %>
        <div class="wb-pane-empty" data-contextual-empty="conversations">
          <p class="muted">No active session selected — open or focus a session pane.</p>
        </div>
      <% end %>
    </div>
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
        aria-controls="agent-options"
        phx-click="open_agent_settings"
      >
        <.icon name={:settings} />
      </button>
    </section>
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
  attr :open_pane_event, :string, default: nil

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
      <div :if={@open_pane_event && not @active?} class="wb-row-quick-actions">
        <button
          type="button"
          class="bar-button wb-row-quick-btn"
          phx-click={@open_pane_event}
          phx-value-session_id={@session_id}
          phx-value-conversation_id={@conv.id}
          phx-value-position="tab"
          title="Open branch as tab"
          aria-label={"Open branch ##{@conv.id} as tab"}
        >
          <.icon name={:plus} class="icon-xs" />
        </button>
        <button
          type="button"
          class="bar-button wb-row-quick-btn"
          phx-click={@open_pane_event}
          phx-value-session_id={@session_id}
          phx-value-conversation_id={@conv.id}
          phx-value-position="right"
          title="Open branch side by side"
          aria-label={"Open branch ##{@conv.id} side by side"}
        >
          <.icon name={:columns_2} class="icon-xs" />
        </button>
      </div>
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
        open_pane_event={@open_pane_event}
        active?={@active?}
      />
    </li>
    """
  end
end
