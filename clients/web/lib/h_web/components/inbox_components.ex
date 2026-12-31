defmodule HWeb.InboxComponents do
  @moduledoc """
  Shared stateless function components for rendering the directory-rooted
  multi-session inbox tree, status indicators, and attention filter controls
  across `InboxLive`, `WorkspaceLive`, and `SessionLive`.
  """

  use Phoenix.Component
  import HWeb.CoreComponents, only: [icon: 1]

  alias HWeb.{CatalogState, InboxFilter}

  attr :direction, :atom, values: [:previous, :next], required: true
  attr :neighbor, :map, required: true
  attr :filter, InboxFilter, required: true

  def inbox_caret(assigns) do
    label =
      if assigns.direction == :previous, do: "Previous inbox session", else: "Next inbox session"

    icon_name = if assigns.direction == :previous, do: :chevron_left, else: :chevron_right
    assigns = assign(assigns, label: label, icon_name: icon_name)

    ~H"""
    <.link
      :if={@neighbor}
      id={"inbox-#{@direction}-session"}
      navigate={InboxFilter.session_path(@neighbor.session_id, @filter)}
      class="bar-button inbox-caret"
      aria-label={@label}
      title={@label <> ": " <> (@neighbor.title || @neighbor.session_id)}
    >
      <.icon name={@icon_name} />
    </.link>
    <button
      :if={!@neighbor}
      type="button"
      class="bar-button inbox-caret"
      aria-label={@label}
      disabled
    >
      <.icon name={@icon_name} />
    </button>
    """
  end

  attr :id, :string, default: "inbox-filter-bar"
  attr :counts, :map, required: true
  attr :filter_mode, :string, default: "inbox"
  attr :filter_event, :string, default: "set_filter"
  attr :show_subsessions, :boolean, default: false
  attr :toggle_subsessions_event, :string, default: nil
  attr :compact, :boolean, default: false
  attr :modes, :list, default: ~w(inbox attention archived all)
  attr :labels, :map, default: %{}

  def filter_bar(assigns) do
    subsessions_count = Map.get(assigns.counts, :subsessions, 0)

    labels =
      Map.merge(
        %{
          "inbox" => "Inbox",
          "attention" => "Needs Attention",
          "running" => "Running",
          "archived" => "Archived",
          "all" => "All"
        },
        assigns.labels
      )

    assigns = assign(assigns, subsessions_count: subsessions_count, labels: labels)

    ~H"""
    <div id={@id} class={["inbox-filter-bar", if(@compact, do: "is-compact")]}>
      <div class="inbox-filter-pills" role="tablist" aria-label="Session filter">
        <button
          :if={"inbox" in @modes}
          id={"#{@id}-inbox"}
          type="button"
          role="tab"
          aria-selected={to_string(@filter_mode == "inbox")}
          class={["inbox-pill", if(@filter_mode == "inbox", do: "is-active")]}
          phx-click={@filter_event}
          phx-value-mode="inbox"
        >
          <span>{@labels["inbox"]}</span>
          <span class="inbox-pill-count mono">{@counts.inbox}</span>
        </button>

        <button
          :if={"attention" in @modes}
          id={"#{@id}-attention"}
          type="button"
          role="tab"
          aria-selected={to_string(@filter_mode == "attention")}
          class={[
            "inbox-pill",
            if(@filter_mode == "attention", do: "is-active"),
            if(@counts.attention > 0, do: "has-attention")
          ]}
          phx-click={@filter_event}
          phx-value-mode="attention"
        >
          <span>{@labels["attention"]}</span>
          <span class={["inbox-pill-count mono", if(@counts.error > 0, do: "is-error")]}>
            {@counts.attention}
          </span>
        </button>

        <button
          :if={"running" in @modes}
          id={"#{@id}-running"}
          type="button"
          role="tab"
          aria-selected={to_string(@filter_mode == "running")}
          class={["inbox-pill", if(@filter_mode == "running", do: "is-active")]}
          phx-click={@filter_event}
          phx-value-mode="running"
        >
          <span :if={@counts.processing > 0} class="inbox-spinner inbox-spinner-xs" aria-hidden="true"></span>
          <span>{@labels["running"]}</span>
          <span class="inbox-pill-count mono">{@counts.processing}</span>
        </button>

        <button
          :if={"archived" in @modes}
          id={"#{@id}-archived"}
          type="button"
          role="tab"
          aria-selected={to_string(@filter_mode == "archived")}
          class={["inbox-pill", if(@filter_mode == "archived", do: "is-active")]}
          phx-click={@filter_event}
          phx-value-mode="archived"
        >
          <span>{@labels["archived"]}</span>
          <span class="inbox-pill-count mono">{@counts.archived}</span>
        </button>

        <button
          :if={"all" in @modes}
          id={"#{@id}-all"}
          type="button"
          role="tab"
          aria-selected={to_string(@filter_mode == "all")}
          class={["inbox-pill", if(@filter_mode == "all", do: "is-active")]}
          phx-click={@filter_event}
          phx-value-mode="all"
        >
          <span>{@labels["all"]}</span>
          <span class="inbox-pill-count mono">{@counts.all}</span>
        </button>

        <button
          :if={@toggle_subsessions_event && (@subsessions_count > 0 or @show_subsessions)}
          id={"#{@id}-subsessions"}
          type="button"
          aria-pressed={to_string(@show_subsessions)}
          class={["inbox-pill inbox-subsessions-pill", if(@show_subsessions, do: "is-active")]}
          phx-click={@toggle_subsessions_event}
        >
          <span>Subsessions</span>
          <span class="inbox-pill-count mono">{@subsessions_count}</span>
        </button>

        <span :if={"running" not in @modes and @counts.processing > 0} class="inbox-running-pill mono">
          <span class="inbox-spinner inbox-spinner-xs" aria-hidden="true"></span>
          <span>Running {@counts.processing}</span>
        </span>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :filter, InboxFilter, required: true
  attr :options, :map, required: true
  attr :clear_path, :string, required: true

  def scope_controls(assigns) do
    ~H"""
    <form
      id={"#{@id}-search-form"}
      phx-change="filter_inbox"
      phx-submit="filter_inbox"
      class="inbox-scope-controls"
      aria-label="Inbox filters"
    >
      <select name="workspace" class="select select-sm mono" aria-label="Working directory">
        <option value="" selected={is_nil(@filter.workspace)}>All directories</option>
        <%!-- Keep a bookmarked filter selected without offering archived-only directories. --%>
        <option
          :for={{label, value} <- List.wrap(@options.selected_workspace)}
          value={value}
          selected
          hidden
        >
          {label}
        </option>
        <option
          :for={{label, value} <- @options.workspaces}
          value={value}
          selected={InboxFilter.workspace_value(@filter.workspace) == value}
        >
          {label}
        </option>
      </select>
      <select name="tag" class="select select-sm" aria-label="Session tag">
        <option value="" selected={is_nil(@filter.tag)}>All tags</option>
        <option :for={tag <- @options.tags} value={tag} selected={@filter.tag == tag}>{tag}</option>
      </select>
      <input
        id={"#{@id}-search-input"}
        type="search"
        name="q"
        value={@filter.query}
        placeholder="Filter sessions or folders…"
        aria-label="Filter sessions or folders"
        class="input input-sm"
        autocomplete="off"
        phx-debounce="250"
      />
      <.link
        :if={InboxFilter.params(@filter) != %{}}
        patch={@clear_path}
        replace={true}
        class="btn btn-sm btn-ghost"
      >
        Clear filters
      </.link>
    </form>
    """
  end

  attr :id, :string, default: "inbox-tree"
  attr :groups, :list, required: true
  attr :show_branches, :boolean, default: false
  attr :current_session_id, :string, default: nil
  attr :from_inbox, :boolean, default: true
  attr :inbox_filter, InboxFilter, default: %InboxFilter{}
  attr :compact, :boolean, default: false
  attr :show_workspace_header, :boolean, default: true
  attr :new_session_event, :string, default: nil
  attr :review_event, :string, default: nil
  attr :open_pane_event, :string, default: nil
  attr :empty_message, :string, default: "No sessions match the current filter."

  def workspace_tree(assigns) do
    ~H"""
    <div id={@id} class={["inbox-tree", if(@compact, do: "is-compact")]}>
      <p :if={@groups == []} class="muted inbox-empty">
        {@empty_message}
      </p>

      <section
        :for={group <- @groups}
        class={[
          "inbox-group",
          if(group.counts.error > 0, do: "has-error"),
          if(group.counts.attention == 0 and group.counts.processing > 0, do: "is-processing-only")
        ]}
        data-workspace-root={group.cwd}
        data-env-id={group.env_id}
      >
        <header :if={@show_workspace_header} class="inbox-group-header">
          <div class="inbox-group-title">
            <span class="inbox-group-path mono" title={group.cwd}>{group.label}</span>
            <span class="inbox-group-meta mono">
              <span :if={group.counts.error > 0} class="inbox-meta-error">
                {group.counts.error}!
              </span>
              <span :if={group.counts.idle > 0} class="inbox-meta-idle">
                {group.counts.idle} attention
              </span>
              <span :if={group.counts.processing > 0} class="inbox-meta-running">
                {group.counts.processing} running
              </span>
            </span>
          </div>

          <button
            :if={@review_event}
            type="button"
            class="btn btn-sm btn-ghost"
            phx-click={@review_event}
            phx-value-cwd={group.cwd}
            phx-value-env_id={group.env_id}
          >
            Files
          </button>
          <button
            :if={@new_session_event}
            type="button"
            class="btn btn-sm btn-ghost inbox-new-btn"
            phx-click={@new_session_event}
            phx-value-cwd={group.cwd}
            phx-value-env_id={group.env_id}
            title={"Start new session in #{group.label}"}
          >
            + New
          </button>
        </header>

        <p :if={group.sessions == []} class="muted inbox-empty">
          {@empty_message}
        </p>

        <ul :if={group.sessions != []} class="inbox-session-list">
          <li :for={s <- group.sessions} :key={s.session_id} class="inbox-session-item">
            <.session_node
              session={s}
              current_session_id={@current_session_id}
              from_inbox={@from_inbox}
              inbox_filter={@inbox_filter}
              compact={@compact}
              show_branches={@show_branches}
              open_pane_event={@open_pane_event}
              menu_id_prefix={"#{@id}-actions-"}
            />
          </li>
        </ul>
      </section>
    </div>
    """
  end

  attr :session, :map, required: true
  attr :current?, :boolean, default: false
  attr :from_inbox, :boolean, default: true
  attr :inbox_filter, InboxFilter, default: %InboxFilter{}
  attr :compact, :boolean, default: false
  attr :parent_cwd, :string, default: nil
  attr :menu_id_prefix, :string, default: "inbox-row-actions-"
  attr :open_pane_event, :string, default: nil
  attr :branches_visible?, :boolean, default: false

  def session_row(assigns) do
    session = assigns.session
    subsession? = CatalogState.subsession?(session)
    needs_attention? = CatalogState.needs_attention?(session)
    attention_branch = CatalogState.attention_branch(session)

    attention_target? =
      needs_attention? and not (assigns.branches_visible? and attention_branch != nil)

    processing? = CatalogState.processing?(session)

    status =
      if match?(%{attention: "error"}, attention_branch), do: attention_branch, else: session

    error? =
      not session.archived and
        (CatalogState.attention_error?(session) or
           (subsession? and session.attention in ["error", "quarantined"]))

    status_classes = row_status_classes(session.archived, needs_attention?, error?, processing?)
    imported_archive? = session.status == "archived"
    missing_cwd? = not imported_archive? and session.cwd_exists == false
    parent = Map.get(session, :parent)
    at_entry_id = if is_map(parent), do: parent.at_entry_id, else: nil

    worktree_label =
      if subsession? and is_binary(assigns.parent_cwd) and assigns.parent_cwd != session.cwd do
        CatalogState.format_workspace_label(session.env_id, session.cwd, System.user_home())
      else
        nil
      end

    href = InboxFilter.session_path(session.session_id, assigns.inbox_filter, assigns.from_inbox)
    actions_menu_id = "#{assigns.menu_id_prefix}#{session.session_id}"

    assigns =
      assigns
      |> assign(:status_attention, status.attention)
      |> assign(:subsession?, subsession?)
      |> assign(:needs_attention?, needs_attention?)
      |> assign(:attention_target?, attention_target?)
      |> assign(:processing?, processing?)
      |> assign(:status_classes, status_classes)
      |> assign(:imported_archive?, imported_archive?)
      |> assign(:missing_cwd?, missing_cwd?)
      |> assign(:at_entry_id, at_entry_id)
      |> assign(:worktree_label, worktree_label)
      |> assign(:href, href)
      |> assign(:actions_menu_id, actions_menu_id)

    ~H"""
    <div
      class={[
        "inbox-row-wrap",
        if(@compact, do: "is-compact"),
        if(@subsession?, do: "is-subsession"),
        if(@current?, do: "is-current"),
        @status_classes
      ]}
      data-session-row={@session.session_id}
    >
      <.link
        navigate={@href}
        data-inbox-row="true"
        data-inbox-row-id={"session:#{@session.session_id}"}
        data-session-id={@session.session_id}
        data-attention={@session.attention}
        data-needs-attention={to_string(@needs_attention?)}
        data-attention-target={to_string(@attention_target?)}
        data-subsession={to_string(@subsession?)}
        data-archived={to_string(@session.archived)}
        aria-current={if @current?, do: "page"}
        class={[
          "inbox-row",
          if(@compact, do: "is-compact"),
          if(@subsession?, do: "is-subsession"),
          if(@current?, do: "is-current"),
          @status_classes
        ]}
      >
        <.status_indicator
          attention={@status_attention}
          needs_attention={@needs_attention?}
          subsession?={@subsession?}
          archived={@session.archived}
        />

        <div class="inbox-row-main">
          <div class="inbox-row-top">
            <span :if={@subsession?} class="inbox-lineage-prefix mono muted" aria-hidden="true">↳</span>
            <span class="inbox-row-name" title={@session.title || @session.session_id}>
              {@session.title || @session.session_id}
            </span>
            <span :if={@session.title} class="inbox-row-sid mono muted" title={@session.session_id}>
              {@session.session_id}
            </span>
            <span :for={tag <- @session.tags} class="badge mono inbox-session-tag" title={tag}>
              {tag}
            </span>
          </div>
        </div>

        <div class="inbox-row-tail">
          <span
            :if={@missing_cwd?}
            class="badge badge-warn mono inbox-missing-cwd-badge"
            title={"Directory missing: #{@session.cwd}"}
          >
            missing dir
          </span>

          <span
            :if={@session.queued_count > 0}
            class="inbox-queued-badge mono"
            title="Queued messages"
          >
            +{@session.queued_count}
          </span>

          <span :if={@session.archived} class="inbox-archived-tag mono">
            archived
          </span>
          <span
            :if={@subsession? && @at_entry_id}
            class="inbox-step-badge mono muted"
            title={"Spawned at parent entry ##{@at_entry_id}"}
          >
            @{@at_entry_id}
          </span>
          <span
            :if={@worktree_label}
            class="inbox-worktree-badge mono muted"
            title={@session.cwd}
          >
            {@worktree_label}
          </span>
        </div>
      </.link>

      <div :if={@open_pane_event && not @current?} class="wb-row-quick-actions">
        <button
          type="button"
          class="bar-button wb-row-quick-btn"
          phx-click={@open_pane_event}
          phx-value-session_id={@session.session_id}
          phx-value-position="tab"
          title="Open session as tab"
          aria-label={"Open #{@session.title || @session.session_id} as tab"}
        >
          <.icon name={:plus} class="icon-xs" />
        </button>
        <button
          type="button"
          class="bar-button wb-row-quick-btn"
          phx-click={@open_pane_event}
          phx-value-session_id={@session.session_id}
          phx-value-position="right"
          title="Open session side by side"
          aria-label={"Open #{@session.title || @session.session_id} side by side"}
        >
          <.icon name={:columns_2} class="icon-xs" />
        </button>
      </div>
      <.name_action
        :if={not @session.archived and @session.status == "ok"}
        session={@session}
        menu_id={"#{@menu_id_prefix}rename-#{@session.session_id}"}
      />
      <.row_actions
        :if={not @compact and not @imported_archive?}
        session={@session}
        menu_id={@actions_menu_id}
        inbox_filter={@inbox_filter}
        from_inbox={@from_inbox}
        open_pane_event={@open_pane_event}
        active?={@current?}
      />
    </div>
    """
  end

  attr :session, :map, required: true
  attr :branch, :map, default: nil
  attr :menu_id, :string, required: true
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox, :boolean, required: true
  attr :open_pane_event, :string, default: nil
  attr :active?, :boolean, default: false

  def row_actions(assigns) do
    session = assigns.session
    branch = assigns.branch
    branch? = not is_nil(branch)
    target = branch || session
    processing? = CatalogState.processing?(target)

    needs_attention? =
      if branch?, do: target.needs_attention, else: CatalogState.needs_attention?(session)

    marked? =
      if branch?, do: target.needs_attention, else: CatalogState.marked_for_attention?(session)

    archived? = if branch?, do: target.archived, else: session.archived
    subsession? = CatalogState.subsession?(session)
    editable? = not session.archived and session.status == "ok"
    missing_cwd? = session.cwd_exists == false
    label = if branch?, do: "Branch ##{branch.id}", else: "Session #{session.session_id}"

    assigns =
      assign(assigns,
        branch?: branch?,
        processing?: processing?,
        needs_attention?: needs_attention?,
        marked?: marked?,
        archived?: archived?,
        subsession?: subsession?,
        editable?: editable?,
        missing_cwd?: missing_cwd?,
        label: label
      )

    ~H"""
    <div class={["inbox-row-actions", @branch? && "branch-row-actions"]}>
      <button
        type="button"
        class="bar-button inbox-row-menu-button"
        popovertarget={@menu_id}
        aria-haspopup="menu"
        aria-controls={@menu_id}
        aria-label={
          if @branch?,
            do: "Branch actions for ##{@branch.id}",
            else: "Session actions for #{@session.session_id}"
        }
        title={if @branch?, do: "Branch actions", else: "Session actions"}
      >
        <.icon name={:ellipsis} />
      </button>
      <div
        id={@menu_id}
        class="app-menu row-actions-popover"
        popover
        role="menu"
        aria-label={"Actions for #{@label}"}
      >
        <button
          :if={@open_pane_event && not @active?}
          type="button"
          role="menuitem"
          class="inbox-action-btn"
          phx-click={@open_pane_event}
          phx-value-session_id={@session.session_id}
          phx-value-conversation_id={if @branch?, do: @branch.id}
          phx-value-position="tab"
          data-dismiss-menu
        >
          Open as tab
        </button>
        <button
          :if={@open_pane_event && not @active?}
          type="button"
          role="menuitem"
          class="inbox-action-btn"
          phx-click={@open_pane_event}
          phx-value-session_id={@session.session_id}
          phx-value-conversation_id={if @branch?, do: @branch.id}
          phx-value-position="right"
          data-dismiss-menu
        >
          Open side by side
        </button>
        <.link
          :if={not @missing_cwd? and @session.status != "quarantined"}
          navigate={
            InboxFilter.review_path(
              @session.session_id,
              @inbox_filter,
              @from_inbox,
              if(@branch?, do: @branch.id)
            )
          }
          class="inbox-action-btn"
          role="menuitem"
          aria-label={"Review files for #{@label}"}
        >Files</.link>
        <button
          :if={
            not @archived? and
              if @branch?,
                do: @editable? and (not @processing? or @needs_attention?),
                else: not @subsession? and (not @processing? or @needs_attention?)
          }
          type="button"
          role="menuitem"
          class={["inbox-action-btn", @needs_attention? && "is-attention-on"]}
          phx-click={if @branch?, do: "triage_branch", else: "toggle_attention"}
          phx-value-sid={@session.session_id}
          phx-value-cid={if @branch?, do: @branch.id}
          phx-value-needs_attention={if @branch?, do: to_string(!@marked?)}
          phx-value-needs-attention={if not @branch?, do: to_string(!@marked?)}
          data-dismiss-menu
          title={if @marked?, do: "Mark as not needing attention", else: "Mark as needing attention"}
          aria-label={
            if @marked?,
              do: "Mark #{@label} as not needing attention",
              else: "Mark #{@label} as needing attention"
          }
        >
          {if @marked?, do: "✓ Done", else: "● Attention"}
        </button>
        <button
          :if={not @branch? and @processing?}
          type="button"
          role="menuitem"
          class="inbox-action-btn is-danger"
          phx-click="stop_session"
          phx-value-sid={@session.session_id}
          data-dismiss-menu
          title="Stop active work in this session"
          aria-label={"Stop #{@session.session_id}"}
        >Stop</button>
        <button
          :if={not @archived? and (not @branch? or (@editable? and not @processing?))}
          type="button"
          role="menuitem"
          class="inbox-action-btn"
          phx-click={if @branch?, do: "triage_branch", else: "archive_session"}
          phx-value-sid={@session.session_id}
          phx-value-cid={if @branch?, do: @branch.id}
          phx-value-archived={if @branch?, do: "true"}
          phx-value-stop={if not @branch?, do: to_string(@processing?)}
          data-dismiss-menu
          title={if @branch?, do: "Archive branch", else: "Archive and unload session"}
          aria-label={"Archive #{@label}"}
        >Archive</button>
        <button
          :if={@archived? and (not @branch? or @session.status == "ok")}
          type="button"
          role="menuitem"
          class="inbox-action-btn"
          phx-click={if @branch?, do: "triage_branch", else: "unarchive_session"}
          phx-value-sid={@session.session_id}
          phx-value-cid={if @branch?, do: @branch.id}
          phx-value-archived={if @branch?, do: "false"}
          data-dismiss-menu
          title={"Restore #{@label}"}
          aria-label={"Unarchive #{@label}"}
        >Unarchive</button>
      </div>
    </div>
    """
  end

  attr :session, :map, required: true
  attr :branch, :map, default: nil
  attr :menu_id, :string, required: true

  def name_action(assigns) do
    branch? = not is_nil(assigns.branch)

    assigns =
      assign(assigns,
        branch?: branch?,
        label:
          if(branch?,
            do: "branch ##{assigns.branch.id}",
            else: "session #{assigns.session.session_id}"
          ),
        title: if(branch?, do: assigns.branch.title, else: assigns.session.title)
      )

    ~H"""
    <div class="name-action">
      <button
        type="button"
        class="bar-button inbox-row-menu-button"
        popovertarget={@menu_id}
        aria-label={"Rename #{@label}"}
        title={"Rename #{@label}"}
      ><.icon name={:pencil} /></button>
      <div
        id={@menu_id}
        class="app-menu row-actions-popover name-popover"
        popover
        aria-label={"Rename #{@label}"}
      >
        <form phx-submit={if @branch?, do: "triage_branch", else: "rename_session"} class="name-form">
          <input type="hidden" name="sid" value={@session.session_id} />
          <input :if={@branch?} type="hidden" name="cid" value={@branch && @branch.id} />
          <label for={@menu_id <> "-title"}>{if @branch?, do: "Branch name", else: "Session name"}</label>
          <input
            id={@menu_id <> "-title"}
            name="title"
            value={@title || ""}
            placeholder={"Name #{if @branch?, do: "branch", else: "session"}"}
            maxlength={if @branch?, do: "120", else: "200"}
          />
          <button type="submit" data-dismiss-menu>Save name</button>
        </form>
      </div>
    </div>
    """
  end

  attr :attention, :string, required: true
  attr :needs_attention, :boolean, default: true
  attr :subsession?, :boolean, default: false
  attr :archived, :boolean, default: false
  attr :gate?, :boolean, default: false

  def status_indicator(%{archived: true} = assigns) do
    ~H"""
    <span class="inbox-status inbox-status-muted" title="Archived" aria-label="archived">○</span>
    """
  end

  def status_indicator(%{attention: att} = assigns)
      when att in ["error", "quarantined"] and (assigns.needs_attention or assigns.subsession?) do
    ~H"""
    <span
      class="inbox-status inbox-status-error mono"
      title={if @attention == "quarantined", do: "Quarantined", else: "Error — needs attention"}
      aria-label={@attention}
    >!</span>
    """
  end

  def status_indicator(%{attention: "idle", subsession?: true} = assigns) do
    ~H"""
    <span
      class="inbox-status inbox-status-subsession-idle"
      title="Subsession idle"
      aria-label="idle"
    >○</span>
    """
  end

  def status_indicator(%{attention: "idle", needs_attention: true} = assigns) do
    ~H"""
    <span
      class="inbox-status inbox-status-idle"
      title="Idle — ready for direction"
      aria-label="idle"
    >●</span>
    """
  end

  def status_indicator(%{gate?: true} = assigns) do
    ~H"""
    <span class="inbox-status inbox-status-idle" title="Needs action" aria-label="needs action">◆</span>
    """
  end

  def status_indicator(%{attention: "running"} = assigns) do
    ~H"""
    <span class="inbox-status inbox-status-running" title="Running" aria-label="running">
      <span class="inbox-spinner" aria-hidden="true"></span>
    </span>
    """
  end

  def status_indicator(%{attention: "retrying"} = assigns) do
    ~H"""
    <span
      class="inbox-status inbox-status-retrying"
      title="Retrying after provider error"
      aria-label="retrying"
    >↻</span>
    """
  end

  def status_indicator(%{attention: "sleeping"} = assigns) do
    ~H"""
    <span class="inbox-status inbox-status-sleeping" title="Retrying / sleeping" aria-label="sleeping">◷</span>
    """
  end

  def status_indicator(assigns) do
    ~H"""
    <span
      class="inbox-status inbox-status-muted"
      title="Does not need attention"
      aria-label={@attention}
    >○</span>
    """
  end

  attr :session, :map, required: true
  attr :current_session_id, :string, default: nil
  attr :from_inbox, :boolean, default: true
  attr :inbox_filter, InboxFilter, default: %InboxFilter{}
  attr :compact, :boolean, default: false
  attr :parent_cwd, :string, default: nil
  attr :menu_id_prefix, :string, default: "inbox-row-actions-"
  attr :open_pane_event, :string, default: nil
  attr :show_branches, :boolean, required: true

  defp session_node(assigns) do
    children = Map.get(assigns.session, :children, [])

    visible_branches =
      case assigns.session.branches do
        [] ->
          if assigns.session.archived and assigns.session.status == "ok" do
            [CatalogState.branch(assigns.session, assigns.session.root_conversation_id)]
          else
            []
          end

        branches ->
          branches
      end
      |> Enum.filter(&InboxFilter.show_branch?(assigns.inbox_filter, &1))

    assigns = assign(assigns, children: children, visible_branches: visible_branches)

    ~H"""
    <.session_row
      session={@session}
      current?={@current_session_id == @session.session_id}
      from_inbox={@from_inbox}
      inbox_filter={@inbox_filter}
      compact={@compact}
      parent_cwd={@parent_cwd}
      menu_id_prefix={@menu_id_prefix}
      open_pane_event={@open_pane_event}
      branches_visible?={@show_branches and @visible_branches != []}
    />
    <ul
      :if={@show_branches and @visible_branches != []}
      class="inbox-branch-list"
      aria-label="Branches"
    >
      <li :for={branch <- @visible_branches} :key={branch.id}>
        <.branch_row
          session={@session}
          branch={branch}
          from_inbox={@from_inbox}
          inbox_filter={@inbox_filter}
          menu_id_prefix={@menu_id_prefix}
        />
      </li>
    </ul>
    <ul :if={@children != []} class="inbox-subsession-list">
      <li :for={child <- @children} :key={child.session_id} class="inbox-subsession-item">
        <.session_node
          session={child}
          current_session_id={@current_session_id}
          from_inbox={@from_inbox}
          inbox_filter={@inbox_filter}
          compact={@compact}
          show_branches={@show_branches}
          parent_cwd={@session.cwd}
          menu_id_prefix={@menu_id_prefix}
          open_pane_event={@open_pane_event}
        />
      </li>
    </ul>
    """
  end

  attr :session, :map, required: true
  attr :branch, :map, required: true
  attr :from_inbox, :boolean, required: true
  attr :inbox_filter, InboxFilter, required: true
  attr :menu_id_prefix, :string, required: true

  defp branch_row(assigns) do
    %{session: session, branch: branch, from_inbox: from_inbox, inbox_filter: filter} = assigns
    processing? = CatalogState.processing?(branch)
    archived? = branch.attention == "archived"
    gate? = branch.needs_attention and processing?
    error? = branch.needs_attention and branch.attention == "error"

    assigns =
      assign(assigns,
        href: InboxFilter.session_path(session.session_id, filter, from_inbox, branch.id),
        label:
          if(branch.id == session.root_conversation_id, do: "Original branch", else: "Branch"),
        resume?: branch.id == session.resume_conversation_id,
        detail: CatalogState.status_detail(branch),
        status_classes:
          row_status_classes(archived?, branch.needs_attention, error?, processing?),
        archived?: archived?,
        gate?: gate?
      )

    ~H"""
    <div class={["inbox-row-wrap is-branch", @status_classes]}>
      <.link
        navigate={@href}
        data-inbox-row="true"
        data-inbox-row-id={"branch:#{@session.session_id}:#{@branch.id}"}
        data-branch-session-id={@session.session_id}
        data-branch-id={@branch.id}
        data-attention={@branch.attention}
        data-needs-attention={to_string(@branch.needs_attention)}
        data-attention-target={to_string(@branch.needs_attention and is_nil(@session.parent))}
        data-archived={to_string(@archived?)}
        class={["inbox-row inbox-row-main", @status_classes]}
      >
        <.status_indicator
          attention={@branch.attention}
          needs_attention={@branch.needs_attention}
          archived={@archived?}
          gate?={@gate?}
        />
        <div class="inbox-row-top">
          <span class="inbox-row-name">{@branch.title || @label}
          <span class="mono">#{@branch.id}</span></span>
          <span :if={@resume?} class="inbox-row-sid muted" title="Opens when you select the session">Default</span>
        </div>
      </.link>
      <div class="inbox-row-tail">
        <span :if={@gate?} class="inbox-ready-tag mono">Needs action</span>
        <span
          :if={@detail && (not @gate? or @branch.activity_label)}
          class="inbox-detail-badge mono"
        >
          {@detail}
        </span>
        <span
          :if={@branch.needs_attention and @branch.attention == "idle"}
          class="inbox-ready-tag mono"
        >ready</span>
        <span :if={@archived?} class="inbox-archived-tag mono">archived</span>
      </div>
      <.name_action
        :if={not @session.archived and @session.status == "ok"}
        session={@session}
        branch={@branch}
        menu_id={"#{@menu_id_prefix}rename-branch-#{@session.session_id}-#{@branch.id}"}
      />
      <.row_actions
        :if={@session.status == "ok"}
        session={@session}
        branch={@branch}
        menu_id={"#{@menu_id_prefix}branch-#{@session.session_id}-#{@branch.id}"}
        inbox_filter={@inbox_filter}
        from_inbox={@from_inbox}
      />
    </div>
    """
  end

  # The presentation prioritizes attention, but active work still drives Stop
  # and Archive actions even when the row is highlighted rather than dimmed.
  defp row_status_classes(archived?, needs_attention?, error?, processing?) do
    cond do
      archived? -> ["is-archived"]
      error? -> ["is-error", needs_attention? && "needs-attention"]
      needs_attention? -> ["needs-attention"]
      processing? -> ["is-processing"]
      true -> ["is-cleared"]
    end
  end
end
