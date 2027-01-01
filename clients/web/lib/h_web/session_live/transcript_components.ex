defmodule HWeb.SessionLive.TranscriptComponents do
  @moduledoc """
  Stateless function components for `HWeb.SessionLive` transcript stream rows,
  workspace lease wait cards, and unified directory recovery picker UI.
  """

  use HWeb, :html

  alias HWeb.{ConversationComponents, InboxFilter}
  alias HWeb.SessionLive.DirectoryPicker

  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :has_more, :boolean, default: false
  attr :entries, :any, required: true
  attr :review_link_fn, :any, required: true
  attr :catalog_by_id, :map, required: true
  attr :model_groups, :map, default: %{}
  attr :can_fork_entries?, :boolean, default: false
  attr :ephemeral_live, :map, required: true
  attr :inbox, :list, required: true
  attr :tail_activity, :any, default: nil
  attr :tasks, :list, default: []
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :session, :map, default: nil
  attr :cwd_missing?, :boolean, default: false
  attr :picker, DirectoryPicker, required: true
  attr :id_prefix, :string, default: ""
  attr :embedded_pane?, :boolean, default: false

  def transcript_viewport(assigns) do
    assigns =
      assign(
        assigns,
        :open_session_event,
        if(assigns.embedded_pane? and assigns.id_prefix != "", do: "open_embedded_session")
      )

    ~H"""
    <div
      id={@id_prefix <> "transcript-scroll"}
      class="transcript-scroll"
      tabindex="0"
      aria-label="Transcript"
      role="region"
      data-session-id={@session_id}
      data-conversation-id={@conversation_id}
      phx-hook="FollowTranscript"
    >
      <div id={@id_prefix <> "transcript-content"} class="transcript-content">
        <div :if={@has_more} class="load-earlier-wrap">
          <button
            id={@id_prefix <> "load-earlier-btn"}
            type="button"
            class="btn btn-sm"
            phx-click="load_earlier"
          >
            Load earlier
          </button>
        </div>

        <div id={@id_prefix <> "entries-stream"} phx-update="stream" class="entries-list">
          <.transcript_row
            :for={{dom_id, entry} <- @entries}
            id={dom_id}
            entry={entry}
            session_id={@session_id}
            review_link={@review_link_fn}
            catalog_by_id={@catalog_by_id}
            model_groups={@model_groups}
            can_fork?={@can_fork_entries?}
            open_session_event={@open_session_event}
          />
        </div>

        <.workspace_wait_card
          wait={@ephemeral_live["workspace_wait"]}
          inbox_filter={@inbox_filter}
          from_inbox?={@from_inbox?}
          id_prefix={@id_prefix}
          open_session_event={@open_session_event}
        />
        <ConversationComponents.live_region
          live={@ephemeral_live}
          inbox={@inbox}
          tail_activity={@tail_activity}
          tasks={@tasks}
          children={@catalog_by_id}
          id_prefix={@id_prefix}
          open_session_event={@open_session_event}
        />
        <.directory_recovery_pane
          session={@session}
          cwd_missing?={@cwd_missing?}
          picker={@picker}
          id_prefix={@id_prefix}
        />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :session_id, :string, required: true
  attr :review_link, :any, required: true
  attr :catalog_by_id, :map, required: true
  attr :model_groups, :map, default: %{}
  attr :can_fork?, :boolean, default: false
  attr :open_session_event, :string, default: nil

  def transcript_row(%{entry: %{"activity" => activity}} = assigns)
      when not is_nil(activity) do
    assigns = assign(assigns, :activity, activity)

    ~H"""
    <ConversationComponents.activity_line id={@id} activity={@activity} />
    """
  end

  def transcript_row(%{entry: %{"subagent" => card}} = assigns)
      when not is_nil(card) do
    assigns =
      assign(assigns,
        card: card,
        child: assigns.catalog_by_id[card.child_id]
      )

    ~H"""
    <ConversationComponents.subagent_card
      id={@id}
      card={@card}
      active_task_id={@card.active_task_id}
      child={@child}
      model_groups={@model_groups}
      can_fork?={@can_fork?}
      open_session_event={@open_session_event}
    />
    """
  end

  def transcript_row(%{entry: %{"kind" => "compaction"}} = assigns) do
    ~H"""
    <ConversationComponents.compaction_marker
      id={@id}
      entry={@entry}
      session_id={@session_id}
      review_link={@review_link}
      can_fork?={@can_fork?}
    />
    """
  end

  def transcript_row(assigns) do
    ~H"""
    <ConversationComponents.entry_card
      id={@id}
      entry={@entry}
      session_id={@session_id}
      review_link={@review_link}
      can_fork?={@can_fork?}
    />
    """
  end

  attr :wait, :map, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :id_prefix, :string, default: ""
  attr :open_session_event, :string, default: nil

  def workspace_wait_card(%{wait: nil} = assigns) do
    ~H"""
    """
  end

  def workspace_wait_card(assigns) do
    wait = assigns.wait
    file_review? = wait["holder_conversation_id"] == "file_review"

    holder_path =
      if not file_review? do
        InboxFilter.session_path(
          wait["holder_session_id"],
          assigns.inbox_filter,
          assigns.from_inbox?,
          wait["holder_conversation_id"]
        )
      end

    assigns = assign(assigns, file_review?: file_review?, holder_path: holder_path)

    ~H"""
    <div id={@id_prefix <> "workspace-wait"} class="entry-card entry-live" role="status">
      <p>
        Waiting for workspace held by <span :if={@file_review?}>a file review save</span>
        <button
          :if={not @file_review? and not is_nil(@open_session_event)}
          id={@id_prefix <> "workspace-holder-link"}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click={@open_session_event}
          phx-value-sid={@wait["holder_session_id"]}
          phx-value-cid={@wait["holder_conversation_id"]}
        >
          session <span class="mono">{@wait["holder_session_id"]}</span>,
          conversation #{@wait["holder_conversation_id"]}
        </button>
        <.link
          :if={not @file_review? and is_nil(@open_session_event)}
          id={@id_prefix <> "workspace-holder-link"}
          navigate={@holder_path}
        >
          session <span class="mono">{@wait["holder_session_id"]}</span>,
          conversation #{@wait["holder_conversation_id"]}
        </.link>.
      </p>
      <button
        id={@id_prefix <> "cancel-wait-btn"}
        type="button"
        class="btn btn-sm"
        phx-click="workspace_wait"
        phx-value-action="cancel"
        phx-value-task_id={@wait["task_id"]}
        phx-value-lease_id={@wait["lease_id"]}
      >
        Cancel wait
      </button>
      <button
        :if={not @file_review?}
        id={@id_prefix <> "stop-holder-btn"}
        type="button"
        class="btn btn-sm btn-danger"
        phx-click="workspace_wait"
        phx-value-action="stop_holder"
        phx-value-task_id={@wait["task_id"]}
        phx-value-lease_id={@wait["lease_id"]}
        data-confirm="Stop the holding conversation's active work and acquire its workspace after cleanup?"
      >
        Stop holder and acquire
      </button>
    </div>
    """
  end

  attr :session, :map, default: nil
  attr :cwd_missing?, :boolean, default: false
  attr :picker, DirectoryPicker, required: true
  attr :id_prefix, :string, default: ""

  def directory_recovery_pane(assigns) do
    mode = recovery_mode(assigns.session, assigns.cwd_missing?)
    archived_mode? = mode == :archived

    assigns =
      assign(assigns,
        mode: mode,
        archived_mode?: archived_mode?,
        show_picker?: mode == :missing_cwd or (archived_mode? and assigns.picker.open?),
        complete_id:
          assigns.id_prefix <>
            if(archived_mode?,
              do: "archive-picker-dir-complete",
              else: "missing-picker-dir-complete"
            ),
        show_archive_btn?: mode == :missing_cwd and not assigns.session.archived,
        picker_form: to_form(%{"path" => assigns.picker.path})
      )

    ~H"""
    <div :if={@mode} class="session-recovery">
      <div :if={@archived_mode?} class="archive-readonly-bar">
        <span class="muted">Archived {@session.harness_id} session · read only</span>
        <button
          :if={not @picker.open?}
          id={@id_prefix <> "open-archive-fork-picker-btn"}
          type="button"
          class="btn btn-sm"
          phx-click="open_fork_picker"
        >
          Fork into workspace…
        </button>
        <button
          :if={@picker.open?}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="close_fork_picker"
        >
          Close picker
        </button>
      </div>

      <div :if={@show_picker?} id={@id_prefix <> "missing-cwd-picker"} class="missing-cwd-picker">
        <div class="missing-cwd-header">
          <h3 :if={@archived_mode?} class="missing-cwd-title">
            Fork archived session into a workspace
          </h3>
          <p :if={@archived_mode?} class="muted missing-cwd-desc">
            Select an existing directory to fork this conversation into a new live session.
          </p>
          <h3 :if={not @archived_mode?} class="missing-cwd-title">
            Working directory no longer exists
          </h3>
          <p :if={not @archived_mode?} class="muted missing-cwd-desc">
            Working directory <span class="mono">{@session.cwd}</span>
            no longer exists. New work is paused in this session. Select an existing directory to fork and continue this conversation, or archive this session.
          </p>
        </div>

        <div class="missing-cwd-toolbar">
          <button
            id={@id_prefix <> "picker-parent-btn"}
            type="button"
            class="btn btn-sm"
            phx-click="picker_parent"
            disabled={is_nil(@picker.parent_path)}
          >
            ↑ Up
          </button>
          <.form
            for={@picker_form}
            id={@id_prefix <> "picker-go-form"}
            phx-submit="picker_go"
            class="path-form"
          >
            <div
              id={@complete_id}
              class="dir-complete-wrap"
              phx-hook="DirectoryComplete"
              data-event="complete_path"
              data-kind="picker_directory"
            >
              <input
                id={@id_prefix <> "picker-path-input"}
                type="text"
                name="path"
                value={@picker.path}
                aria-label="Target directory path"
                autocomplete="off"
                autocapitalize="off"
                autocorrect="off"
                aria-autocomplete="both"
                aria-controls={@id_prefix <> "picker-path-input-completion-list"}
                phx-mounted={JS.ignore_attributes("aria-activedescendant")}
                spellcheck="false"
                class="input mono dir-complete-input"
              />
              <.completion_layer id={@id_prefix <> "picker-path-input-completion"} />
            </div>
            <button type="submit" class="btn btn-sm">Go</button>
          </.form>
        </div>

        <div :if={@picker.error} id={@id_prefix <> "picker-error"} class="flash-banner flash-error">
          <span>{@picker.error}</span>
        </div>

        <ul :if={@picker.dirs != []} id={@id_prefix <> "picker-dir-list"} class="missing-cwd-dirs">
          <li :for={dir <- @picker.dirs}>
            <button
              type="button"
              class="missing-cwd-dir-btn mono"
              phx-click="picker_browse"
              phx-value-path={dir.path}
            >
              {dir.name}/
            </button>
          </li>
        </ul>

        <div class="missing-cwd-actions">
          <button
            id={@id_prefix <> "fork-to-cwd-btn"}
            type="button"
            class="btn btn-primary"
            phx-click="fork_to_directory"
            phx-value-cwd={@picker.path}
            disabled={@picker.path == ""}
          >
            Continue in <span class="mono">{@picker.path}</span> →
          </button>
          <button
            :if={@show_archive_btn?}
            id={@id_prefix <> "missing-cwd-archive-btn"}
            type="button"
            class="btn btn-ghost"
            phx-click="archive_current_session"
          >
            Archive session
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp recovery_mode(nil, _cwd_missing?), do: nil
  defp recovery_mode(%{status: "archived"}, _cwd_missing?), do: :archived

  defp recovery_mode(session, cwd_missing?) do
    if cwd_missing? or not session.cwd_exists, do: :missing_cwd
  end
end
