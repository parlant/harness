defmodule HWeb.ConversationComponents do
  @moduledoc "Stateless rendering for committed messages and in-flight conversation activity."
  use HWeb, :html

  alias HWeb.{Activity, AgentSettings, CodeMode, Markdown}

  def message?(%{"kind" => "user"}), do: true

  def message?(%{"kind" => "assistant", "data" => data}) do
    String.trim(message_text(data)) != "" or images(data) != [] or
      filtered_assistant_notice(data) != nil
  end

  def message?(_), do: false

  attr(:id, :string, required: true)
  attr(:compact, :boolean, default: false)

  def stop_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      class={["stop-run", if(@compact, do: "stop-run-compact", else: "btn")]}
      phx-click="abort"
      data-composer-stop-btn={if(not @compact, do: "true")}
      aria-label="Stop current run"
      title="Stop current run"
    >
      <.icon name={:square} class="icon-stop-fill" />
    </button>
    """
  end

  attr(:id, :string, required: true)
  attr(:entry, :map, required: true)
  attr(:session_id, :string, default: nil)
  attr(:review_link, :any, default: nil)
  attr(:can_fork?, :boolean, default: false)

  def entry_card(assigns) do
    data = assigns.entry["data"] || %{}
    text = message_text(data)

    assigns =
      assign(assigns,
        kind: assigns.entry["kind"],
        copy_text: if(String.trim(text) != "", do: text),
        status: entry_status(data)
      )

    ~H"""
    <article
      id={@id}
      class={["entry-card", "entry-#{@kind}", @status && "has-status"]}
    >
      <div class="entry-body">
        <.entry_body entry={@entry} session_id={@session_id} review_link={@review_link} />
      </div>
      <.entry_toolbar
        entry_id={@entry["id"]}
        copy_text={@copy_text}
        status={@status}
        can_fork?={@can_fork?}
        edit?={@kind == "user"}
      />
    </article>
    """
  end

  attr(:id, :string, required: true)
  attr(:entry, :map, required: true)
  attr(:session_id, :string, default: nil)
  attr(:review_link, :any, default: nil)
  attr(:can_fork?, :boolean, default: false)

  def compaction_marker(assigns) do
    data = assigns.entry["data"] || %{}
    summary = data["summary"] || data["text"]
    assigns = assign(assigns, :summary, if(is_binary(summary), do: summary, else: ""))

    ~H"""
    <article id={@id} class="entry-compaction">
      <details id={@id <> "-details"} phx-mounted={JS.ignore_attributes("open")}>
        <summary class="activity-caption">
          <.icon name={:chevron_right} class="activity-chevron toolbar-icon" />
          <span>Compacted</span>
        </summary>
        <div class="compaction-body entry-body">
          <.assistant_text
            :if={@summary != ""}
            text={@summary}
            session_id={@session_id}
            review_link={@review_link}
          />
          <p :if={@summary == ""} class="muted">No compaction summary available.</p>
        </div>
        <.entry_toolbar
          entry_id={@entry["id"]}
          copy_text={if(@summary != "", do: @summary)}
          copy_label="Copy compaction summary"
          can_fork?={@can_fork?}
        />
      </details>
    </article>
    """
  end

  attr(:entry, :map, required: true)
  attr(:session_id, :string, default: nil)
  attr(:review_link, :any, default: nil)

  def entry_body(assigns) do
    data = assigns.entry["data"] || %{}

    assigns =
      assign(assigns,
        kind: assigns.entry["kind"],
        text: message_text(data),
        filter_notice: filtered_assistant_notice(data),
        images: images(data)
      )

    ~H"""
    <div>
      <img
        :for={{media_type, encoded} <- @images}
        src={"data:" <> media_type <> ";base64," <> encoded}
        class="feedback-image"
        alt="Attached screenshot"
        loading="lazy"
      />
      <.assistant_text
        :if={@kind == "assistant" and @text != ""}
        text={@text}
        session_id={@session_id}
        review_link={@review_link}
      />
      <p :if={@kind == "assistant" and @text == "" and @filter_notice} class="muted">
        {@filter_notice}
      </p>
      <p :if={@kind == "user" and @text != ""} class="entry-text">{@text}</p>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:activity, :map, required: true)

  def activity_line(assigns) do
    %{count: count, tools: tools} = assigns.activity
    status = Map.get(assigns.activity, :status)

    label =
      case {count, tools, status} do
        {1, [], _} -> "1 activity"
        {count, [], _} when count > 0 -> "#{count} activities"
        {1, _, _} -> "1 tool call"
        {count, [_ | _], _} -> "#{count} tool calls"
        {0, _, :retrying} -> "Retrying…"
        {0, _, :waiting} -> "Waiting…"
        {0, _, _} -> "Working…"
      end

    assigns = assign(assigns, tools: tools, status: status, label: label)

    ~H"""
    <div id={@id} class="activity-line" data-activity-key={@activity[:id]} data-status={@status}>
      <details :if={@tools != []} id={@id <> "-details"} phx-mounted={JS.ignore_attributes("open")}>
        <summary class="activity-caption">
          <.activity_spinner status={@status} />
          {@label}
          <.icon name={:chevron_right} class="activity-chevron toolbar-icon" />
        </summary>
        <ol class="activity-tools" aria-label="Tool calls">
          <li :for={tool <- @tools}>
            <button
              type="button"
              class="btn btn-sm mono"
              phx-click="inspect_tool"
              phx-value-call_entry={tool.call_entry}
              phx-value-call_index={tool.call_index}
              phx-value-result_entry={tool.result_entry}
              phx-value-live_id={tool.live_id}
            >
              {tool.name || "Tool call"}{if tool[:label], do: " · #{tool.label}"}
            </button>
          </li>
        </ol>
      </details>
      <div :if={@tools == []} class="activity-caption">
        <.activity_spinner status={@status} />
        {@label}
      </div>
    </div>
    """
  end

  attr(:inspection, :map, required: true)

  def tool_inspection(assigns) do
    inspection = assigns.inspection
    result = inspection.result || %{}
    output = message_text(result)

    images =
      for %{"type" => "image", "data" => encoded} = image <- List.wrap(result["content"]),
          mime = image["media_type"] || image["mime_type"],
          mime in ["image/jpeg", "image/png", "image/webp", "image/gif"],
          is_binary(encoded),
          do: {mime, encoded}

    output =
      cond do
        is_nil(inspection.result) -> inspection.output
        output != "" -> output
        images != [] -> nil
        value = result["output"] || result["error"] || result["diagnostic"] -> format_json(value)
        true -> nil
      end

    arguments =
      case inspection.arguments do
        nil -> nil
        args when is_binary(args) -> args
        args -> Jason.encode!(args, pretty: true)
      end

    assigns =
      assign(assigns,
        output: output,
        images: images,
        arguments: arguments,
        execution: CodeMode.execution(inspection.name, result)
      )

    ~H"""
    <div class="tool-inspection">
      <h3>Arguments</h3>
      <pre :if={@arguments not in [nil, ""]}>{@arguments}</pre>
      <p :if={@arguments in [nil, ""]} class="muted">No arguments available in this view.</p>
      <h3>Output</h3>
      <pre :if={@output not in [nil, ""]}>{@output}</pre>
      <img
        :for={{mime, encoded} <- @images}
        src={"data:" <> mime <> ";base64," <> encoded}
        alt="Tool output image"
      />
      <p :if={@output in [nil, ""] and @images == []} class="muted">No output available.</p>
      <CodeMode.table :if={@execution} execution={@execution} />
      <p :if={@inspection.live? and is_nil(@inspection.result)} class="muted">
        Live snapshot. Reopen this call to see newer output.
      </p>
    </div>
    """
  end

  attr(:live, :map, required: true)
  attr(:inbox, :list, required: true)
  attr(:tail_activity, :any, default: nil)
  attr(:tasks, :list, default: [])
  attr(:children, :map, default: %{})
  attr(:id_prefix, :string, default: "")
  attr(:open_session_event, :string, default: nil)

  def live_region(assigns) do
    live = assigns.live || %{}
    gen = live["generation"] || %{}
    msg = gen["message"] || gen
    text = message_text(msg)
    streaming_text? = String.trim(text) != ""
    activity = Activity.live_summary(assigns.tail_activity, live, msg, streaming_text?)

    {failure, failure_label} =
      case {live["run_failure"], live["compaction_failure"]} do
        {%{"reason" => "budget_exceeded"} = run_failure, _} ->
          {run_failure, "Budget reached"}

        {run_failure, _} when not is_nil(run_failure) ->
          {run_failure, "Run paused"}

        {nil, %{"automatic" => true} = failure} ->
          {failure, "Run paused during automatic compaction"}

        {nil, failure} ->
          {failure, "Compaction failed"}
      end

    retry = get_in(live, ["generation", "retry"]) || get_in(live, ["compaction", "retry"])
    wait = get_in(live, ["generation", "wait"]) || get_in(live, ["compaction", "wait"])
    approvals = pending_approvals(live)
    active_tools = active_tool_slots(live)

    tool_controls =
      for slot <- active_tools,
          not (slot["name"] == "subagent" and slot["status"] == "waiting" and
                 non_empty_string(slot["child_session_id"]) != nil),
          task_id = slot_task_id(slot, approvals),
          do: %{slot: slot, task_id: task_id}

    waiting_signals =
      Enum.filter(active_tools, fn slot ->
        slot["name"] == "wait_signal" and slot["status"] == "waiting"
      end)

    subagent_waits =
      for slot <- active_tools,
          slot["name"] == "subagent",
          slot["status"] == "waiting",
          sid = non_empty_string(slot["child_session_id"]) do
        view = get_in(live, ["subagent_waits", slot["id"]]) || %{}
        child = assigns.children[sid]

        %{
          id: slot["id"],
          sid: sid,
          cid: view["conversation_id"],
          detail: view["detail"],
          title: (child && child.title) || sid,
          task_id: slot_task_id(slot, approvals)
        }
      end

    assigns =
      assign(assigns,
        activity: activity,
        streaming_text?: streaming_text?,
        text: text,
        failure: failure,
        failure_label: failure_label,
        budget_exceeded?: match?(%{"reason" => "budget_exceeded"}, failure),
        retry: retry,
        wait: wait,
        approvals: approvals,
        tool_controls: tool_controls,
        waiting_signals: waiting_signals,
        subagent_waits: subagent_waits
      )

    ~H"""
    <section
      :if={
        @streaming_text? || @activity || @inbox != [] || @failure || @retry || @wait ||
          @approvals != [] || @tool_controls != [] || @subagent_waits != []
      }
      id={@id_prefix <> "live-region"}
      class="live-region"
      aria-live="polite"
    >
      <.activity_line
        :if={@activity}
        id={@id_prefix <> "live-activity"}
        activity={@activity}
      />
      <div
        :if={@waiting_signals != []}
        id={@id_prefix <> "wait-signal-badges"}
        class="wait-signal-badges"
      >
        <span :for={slot <- @waiting_signals} class="badge badge-active mono">
          wait_signal · waiting
        </span>
      </div>
      <div :if={@approvals != []} id={@id_prefix <> "pending-approvals"} class="approval-list">
        <article
          :for={approval <- @approvals}
          id={"#{@id_prefix}approval-card-#{approval["task_id"]}"}
          class="approval-card"
          role="region"
          aria-label={"Approval required for #{approval["tool_name"]}"}
        >
          <div class="approval-card-head">
            <span class="badge badge-warn mono">approval</span>
            <strong class="mono">{approval["tool_name"]}</strong>
            <span class="muted mono">task #{approval["task_id"]}</span>
          </div>
          <div :if={approval["cwd"]} class="approval-cwd mono muted">
            cwd: {approval["cwd"]}
          </div>
          <pre :if={approval["arguments"]} class="approval-args mono">{format_json_pretty(approval["arguments"])}</pre>
          <div class="approval-actions">
            <button
              id={"approve-tool-#{approval["task_id"]}"}
              type="button"
              class="btn btn-sm btn-primary"
              phx-click="approve_tool"
              phx-value-task-id={approval["task_id"]}
              phx-value-decision="allow"
            >
              Approve
            </button>
            <button
              id={"deny-tool-#{approval["task_id"]}"}
              type="button"
              class="btn btn-sm btn-danger"
              phx-click="approve_tool"
              phx-value-task-id={approval["task_id"]}
              phx-value-decision="deny"
            >
              Deny
            </button>
            <button
              id={"abort-approval-task-#{approval["task_id"]}"}
              type="button"
              class="btn btn-sm btn-ghost"
              phx-click="abort_task"
              phx-value-task-id={approval["task_id"]}
            >
              Abort
            </button>
          </div>
        </article>
      </div>
      <div
        :if={@tool_controls != []}
        id={@id_prefix <> "live-active-tools"}
        class="active-tool-controls"
      >
        <div
          :for={control <- @tool_controls}
          id={"#{@id_prefix}active-tool-#{control.slot["id"]}"}
          class="active-tool-row"
        >
          <span class="mono">{control.slot["name"]}</span>
          <span class="badge mono">{control.slot["status"]}</span>
          <button
            id={"#{@id_prefix}abort-task-#{control.task_id}"}
            type="button"
            class="btn btn-sm btn-ghost"
            phx-click="abort_task"
            phx-value-task-id={control.task_id}
          >
            Abort
          </button>
        </div>
      </div>
      <div :if={@wait} id={@id_prefix <> "wait-banner"} class="retry-banner" role="status">
        <strong>{@wait["title"] || "Waiting to continue"}</strong>
        <p>{@wait["code"]}: {@wait["message"]}</p>
        <p :if={@wait["status"] == "waiting"}>
          <span :if={@wait["detail"]}>{@wait["detail"]}</span>
          <time
            :if={@wait["resumes_at"]}
            datetime={DateTime.from_unix!(@wait["resumes_at"], :millisecond) |> DateTime.to_iso8601()}
          >
            Estimated ready: {DateTime.from_unix!(@wait["resumes_at"], :millisecond)
            |> Calendar.strftime("%H:%M:%S UTC")}.
          </time>
          Stop remains available.
        </p>
        <p :if={@wait["status"] != "waiting"}>Rechecking availability…</p>
      </div>
      <div :if={@retry} id={@id_prefix <> "retry-banner"} class="retry-banner" role="status">
        <strong>Retrying after provider error · {@retry["attempt"]}/{@retry["max_attempts"]}</strong>
        <p>{@retry["code"]}: {@retry["message"]}</p>
        <p :if={@retry["status"] == "waiting"}>
          Waiting {ceil((@retry["delay_ms"] || 0) / 1_000)}s before retry.
          <time
            :if={@retry["until"]}
            datetime={DateTime.from_unix!(@retry["until"], :millisecond) |> DateTime.to_iso8601()}
          >
            Next attempt: {DateTime.from_unix!(@retry["until"], :millisecond)
            |> Calendar.strftime("%H:%M:%S UTC")}
          </time>
          Stop remains available.
        </p>
        <p :if={@retry["status"] != "waiting"}>Retry request in progress.</p>
      </div>
      <div
        :if={@subagent_waits != []}
        id={@id_prefix <> "subagent-waits"}
        class="retry-banner subagent-wait-banner"
        role="status"
      >
        <strong>Waiting on {length(@subagent_waits)} {if length(@subagent_waits) == 1,
          do: "subagent",
          else: "subagents"}</strong>
        <ul class="subagent-wait-list">
          <li :for={sub_wait <- @subagent_waits} id={"#{@id_prefix}subagent-wait-#{sub_wait.id}"}>
            <div class="subagent-wait-row">
              <button
                :if={@open_session_event}
                type="button"
                class="subagent-open-link"
                phx-click={@open_session_event}
                phx-value-sid={sub_wait.sid}
                phx-value-cid={sub_wait.cid}
                title="Open subsession"
              >
                {sub_wait.title}
              </button>
              <.link
                :if={is_nil(@open_session_event)}
                navigate={
                  if sub_wait.cid,
                    do: ~p"/sessions/#{sub_wait.sid}/conversations/#{sub_wait.cid}",
                    else: ~p"/sessions/#{sub_wait.sid}"
                }
                class="subagent-open-link"
                title="Open subsession"
              >
                {sub_wait.title}
              </.link>
              <button
                :if={sub_wait.task_id}
                id={"#{@id_prefix}abort-task-#{sub_wait.task_id}"}
                type="button"
                class="btn btn-sm btn-ghost"
                phx-click="abort_task"
                phx-value-task-id={sub_wait.task_id}
              >
                Abort
              </button>
            </div>
            <p :if={sub_wait.detail} class="muted">{sub_wait.detail}</p>
          </li>
        </ul>
      </div>
      <article
        :if={@streaming_text?}
        id={@id_prefix <> "live-generation"}
        class="entry-card entry-assistant entry-live"
      >
        <div class="entry-body">
          <.assistant_text text={@text} />
        </div>
        <footer class="entry-toolbar entry-live-status" role="status">
          <span class="live-pulse-dot" aria-hidden="true"></span>
          <span>Streaming…</span>
        </footer>
      </article>

      <div :if={@inbox != []} id={@id_prefix <> "live-inbox"} class="live-inbox">
        <div class="role-label">Queued ({length(@inbox)})</div>
        <div :for={item <- @inbox} class="inbox-item">
          {format_inbox_item(item)}
        </div>
      </div>

      <div
        :if={@failure}
        id={@id_prefix <> "run-failure-banner"}
        class={["run-failure-banner", @budget_exceeded? && "is-budget-exceeded"]}
        data-failure-reason={if(is_map(@failure), do: @failure["reason"])}
      >
        <div>
          <strong>{@failure_label}:</strong>
          <span>{format_failure(@failure)}</span>
          <span :if={@budget_exceeded? && @failure["limit"]} class="badge badge-warn mono">
            {@failure["limit"]}
          </span>
        </div>
        <p :if={@failure_label == "Compaction failed"}>
          History preserved. Retry with <code>/compact</code> in hi.
        </p>
        <button
          :if={@failure_label != "Compaction failed"}
          id={@id_prefix <> "continue-run-btn"}
          type="button"
          class="btn btn-sm btn-primary"
          phx-click="continue_run"
        >
          {if @budget_exceeded?, do: "Continue", else: "Continue Run"}
        </button>
      </div>
    </section>
    """
  end

  attr(:id, :string, required: true)
  attr(:card, :map, required: true)
  attr(:child, :map, default: nil)
  attr(:model_groups, :map, default: %{})
  attr(:can_fork?, :boolean, default: false)
  attr(:active_task_id, :string, default: nil)
  attr(:open_session_event, :string, default: nil)

  def subagent_card(assigns) do
    %{card: card, child: child} = assigns

    status =
      cond do
        card.status in ["failed", "aborted", "interrupted"] -> card.status
        child -> child.attention
        true -> card.status
      end

    status_class =
      cond do
        status in ["failed", "error", "quarantined"] -> "badge-danger"
        status in ["running", "sleeping", "retrying", "waiting"] -> "badge-active"
        true -> nil
      end

    assigns =
      assign(assigns,
        title: card.title || (child && child.title),
        prompt_preview: preview_text(card.prompt),
        status: status,
        status_class: status_class,
        status_icon: subagent_status_icon(status),
        model_profile: subagent_model_profile(card, assigns.model_groups),
        abortable_task_id: assigns.active_task_id
      )

    ~H"""
    <div
      id={@id}
      class="activity-line entry-subagent"
      data-child-session-id={@card.child_id}
      data-status={@status}
    >
      <details id={@id <> "-details"} phx-mounted={JS.ignore_attributes("open")}>
        <summary class="activity-caption">
          <.icon
            name={@status_icon}
            class={if @status_icon == :loader_circle, do: "activity-spinner", else: "toolbar-icon"}
          />
          <span class="subagent-activity-title" title={@title}>Subagent{if @title, do: " · #{@title}"}</span>
          <span class="subagent-activity-status">{@status}</span>
          <.icon name={:chevron_right} class="activity-chevron toolbar-icon" />
        </summary>
        <article class="entry-card">
          <div class="subagent-card">
            <div class="subagent-card-head">
              <span class={["badge mono subagent-status-pill", @status_class]}>{@status}</span>
              <span :if={@model_profile} class="subagent-model-profile mono" title={@model_profile}>
                {@model_profile}
              </span>
              <button
                :if={@abortable_task_id}
                id={"abort-subagent-#{@abortable_task_id}"}
                type="button"
                class="btn btn-sm btn-ghost"
                phx-click="abort_task"
                phx-value-task-id={@abortable_task_id}
              >
                Abort
              </button>
            </div>
            <div :if={@title} class="subagent-card-title">{@title}</div>
            <p :if={@prompt_preview} class="subagent-card-preview muted">{@prompt_preview}</p>
          </div>
          <.entry_toolbar
            entry_id={@card.entry_id}
            copy_text={@card.prompt}
            copy_label="Copy prompt"
            can_fork?={@can_fork?}
            child_sid={@card.child_id}
            open_session_event={@open_session_event}
          />
        </article>
      </details>
    </div>
    """
  end

  attr(:entry_id, :any, required: true)
  attr(:copy_text, :string, default: nil)
  attr(:status, :atom, default: nil)
  attr(:can_fork?, :boolean, required: true)
  attr(:edit?, :boolean, default: false)
  attr(:child_sid, :string, default: nil)
  attr(:open_session_event, :string, default: nil)
  attr(:copy_label, :string, default: "Copy message")

  defp entry_toolbar(assigns) do
    ~H"""
    <footer class="entry-toolbar">
      <span :if={@status == :aborted} class="entry-status is-warn">
        <.icon name={:x} class="toolbar-icon" />
        <span>Aborted</span>
      </span>
      <span :if={@status == :failed} class="entry-status is-danger">
        <.icon name={:triangle_alert} class="toolbar-icon" />
        <span>Failed</span>
      </span>

      <button
        :if={@copy_text}
        type="button"
        class="toolbar-btn copy-btn"
        data-copy-btn
        data-copy-text={@copy_text}
        aria-label={@copy_label}
        title="Copy"
      >
        <.icon name={:copy} class="toolbar-icon icon-copy" />
        <.icon name={:check} class="toolbar-icon icon-check" />
        <span class="copy-feedback" aria-live="polite">Copied</span>
      </button>

      <button
        :if={@can_fork? && @edit?}
        type="button"
        class="toolbar-btn edit-btn"
        phx-click="edit_entry"
        phx-value-entry_id={@entry_id}
        aria-label={"Edit prompt at step ##{@entry_id}"}
        title="Edit on a new branch"
      >
        <.icon name={:pencil} class="toolbar-icon" />
        <span>Edit</span>
      </button>
      <button
        :if={@can_fork? && !@edit?}
        type="button"
        class="toolbar-btn fork-btn"
        phx-click="fork_entry"
        phx-value-entry_id={@entry_id}
        aria-label={"Fork from step ##{@entry_id}"}
        title="Branch from here"
      >
        <.icon name={:git_branch} class="toolbar-icon" />
        <span>Fork</span>
      </button>
      <button
        :if={not is_nil(@child_sid) and not is_nil(@open_session_event)}
        type="button"
        class="toolbar-btn subagent-open-link"
        phx-click={@open_session_event}
        phx-value-sid={@child_sid}
      >
        Open subsession
      </button>
      <.link
        :if={not is_nil(@child_sid) and is_nil(@open_session_event)}
        navigate={~p"/sessions/#{@child_sid}"}
        class="toolbar-btn subagent-open-link"
      >
        Open subsession
      </.link>

      <span :if={@entry_id} class="entry-step-id mono">#{@entry_id}</span>
    </footer>
    """
  end

  attr(:text, :string, required: true)
  attr(:session_id, :string, default: nil)
  attr(:review_link, :any, default: nil)

  defp assistant_text(assigns) do
    ~H"""
    <div class="markdown">{Markdown.render(@text, @session_id, @review_link)}</div>
    """
  end

  attr(:status, :atom, required: true)

  defp activity_spinner(assigns) do
    ~H"""
    <.icon
      :if={@status in [:working, :retrying]}
      name={:loader_circle}
      class="activity-spinner"
      role="img"
      aria-hidden={nil}
      aria-label={if @status == :retrying, do: "Retrying", else: "Working"}
    />
    """
  end

  defp subagent_model_profile(%{model: model, thinking: thinking}, groups)
       when is_binary(model) do
    match =
      Enum.find_value(groups, fn {provider, models} ->
        if found = Enum.find(models, &(&1.id == model)), do: {provider, found}
      end)

    {provider, label} =
      case match do
        {provider, found} -> {AgentSettings.provider_label(provider, [found]), found.name}
        nil -> {subagent_provider_from_id(model), model}
      end

    [provider, label, if(is_binary(thinking), do: AgentSettings.thinking_label(thinking))]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp subagent_model_profile(_, _), do: nil

  defp subagent_provider_from_id(model) do
    case String.split(model, [":", "/"], parts: 2) do
      [provider, _]
      when provider in ~w(openai openai_codex anthropic google google_vertex deepseek openrouter) ->
        AgentSettings.provider_label(provider, [])

      _ ->
        nil
    end
  end

  defp subagent_status_icon(status) when status in ["pending", "running", "sleeping", "retrying"],
    do: :loader_circle

  defp subagent_status_icon("waiting"), do: :clock

  defp subagent_status_icon(status) when status in ["failed", "error", "quarantined"],
    do: :triangle_alert

  defp subagent_status_icon(status) when status in ["aborted", "interrupted"], do: :circle_stop
  defp subagent_status_icon(_), do: :check

  defp entry_status(data) when is_map(data) do
    cond do
      data["aborted"] == true or data["stop_reason"] == "aborted" -> :aborted
      data["is_error"] == true or not is_nil(data["error"]) -> :failed
      true -> nil
    end
  end

  defp entry_status(_), do: nil

  defp preview_text(val) when is_binary(val) do
    cleaned =
      val
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    cond do
      cleaned == "" -> nil
      String.length(cleaned) > 160 -> String.slice(cleaned, 0, 159) <> "…"
      true -> cleaned
    end
  end

  defp preview_text(_), do: nil

  defp non_empty_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty_string(_), do: nil

  defp images(data) do
    for %{
          "type" => "image",
          "media_type" => media_type,
          "data" => encoded
        } = image <- List.wrap(data["content"]),
        Map.get(image, "encoding", "base64") == "base64",
        media_type in ["image/jpeg", "image/png", "image/webp"],
        is_binary(encoded),
        do: {media_type, encoded}
  end

  defp message_text(data) do
    text =
      data["content"]
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => text} when is_binary(text) -> [text]
        text when is_binary(text) -> [text]
        _ -> []
      end)
      |> Enum.join("\n")

    if text == "" and is_binary(data["text"]), do: data["text"], else: text
  end

  defp format_inbox_item(item) when is_map(item) do
    text = message_text(item)
    mode = if item["when_busy"], do: "[#{item["when_busy"]}] ", else: ""
    mode <> if(text != "", do: text, else: format_json(item))
  end

  defp format_inbox_item(other), do: format_json(other)

  defp format_failure(failure) when is_binary(failure), do: failure

  defp format_failure(failure) when is_map(failure) do
    failure["message"] || failure["detail"] || failure["reason"] || format_json(failure)
  end

  defp format_failure(other), do: inspect(other)

  defp filtered_assistant_notice(%{"finish_reason" => "content_filter"} = data) do
    meta = if is_map(data["provider_meta"]), do: data["provider_meta"], else: %{}
    raw = non_empty_string(meta["finish_reason_raw"])
    msg = non_empty_string(meta["finish_message"])

    cond do
      raw != nil and msg != nil -> "Output blocked by provider content filter (#{raw}): #{msg}"
      msg != nil -> "Output blocked by provider content filter: #{msg}"
      raw != nil -> "Output blocked by provider content filter (#{raw})."
      true -> "Output blocked by provider content filter."
    end
  end

  defp filtered_assistant_notice(_), do: nil

  defp format_json(value) when is_binary(value), do: value

  defp format_json(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> encoded
      {:error, _} -> inspect(value)
    end
  end

  defp format_json_pretty(value) when is_binary(value), do: value

  defp format_json_pretty(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, encoded} -> encoded
      {:error, _} -> format_json(value)
    end
  end

  defp pending_approvals(%{"approvals" => approvals}) when is_map(approvals) do
    approvals
    |> Map.values()
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(fn rec -> to_string(rec["task_id"] || "") end)
  end

  defp pending_approvals(_), do: []

  defp active_tool_slots(%{"tools" => tools}) when is_map(tools) do
    tools
    |> Enum.map(fn {id, slot} -> Map.put_new(slot, "id", id) end)
    |> Enum.filter(fn slot ->
      is_map(slot) and slot["status"] in ["pending", "running", "waiting", "retrying"]
    end)
    |> Enum.sort_by(fn slot -> to_string(slot["task_id"] || slot["id"] || "") end)
  end

  defp active_tool_slots(%{"tools" => tools}) when is_list(tools) do
    tools
    |> Enum.filter(fn slot ->
      is_map(slot) and slot["status"] in ["pending", "running", "waiting", "retrying"]
    end)
    |> Enum.sort_by(fn slot -> to_string(slot["task_id"] || slot["id"] || "") end)
  end

  defp active_tool_slots(_), do: []

  defp slot_task_id(slot, approvals) when is_map(slot) do
    slot["task_id"] ||
      Enum.find_value(approvals, fn rec ->
        if rec["call_id"] && rec["call_id"] == slot["id"], do: rec["task_id"]
      end)
  end

  defp slot_task_id(_, _), do: nil
end
