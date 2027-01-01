defmodule HWeb.SessionLive.DialogComponents do
  @moduledoc """
  Stateless function components for `HWeb.SessionLive` modal panels and dialogs:
  tool call inspection, tabbed Agent settings, turn-step session tree, and slash
  commands help.
  """

  use HWeb, :html

  alias HWeb.{
    AgentSettings,
    AgentSettingsComponents,
    ConversationComponents,
    InboxFilter,
    Layouts,
    SlashCommands
  }

  alias HWeb.SessionLive.{AgentModal, TreeState}

  @tree_filter_modes [
    {"default", "Default"},
    {"no-tools", "No tools"},
    {"user-only", "User only"},
    {"all", "All"}
  ]

  attr :tool_inspection, :map, default: nil
  attr :id_prefix, :string, default: ""

  def tool_inspection_pane(assigns) do
    ~H"""
    <div id={@id_prefix <> "tool-inspection"} class="wb-utility-pane wb-tool-inspection-pane">
      <.tool_inspection_body tool_inspection={@tool_inspection} />
    </div>
    """
  end

  attr :tool_inspection, :map, default: nil
  attr :id_prefix, :string, default: ""

  def tool_inspection_panel(assigns) do
    title = if assigns.tool_inspection, do: assigns.tool_inspection.name, else: "Tool call"
    assigns = assign(assigns, :title, title)

    ~H"""
    <Layouts.panel id={@id_prefix <> "tool-inspection"} title={@title} wide>
      <.tool_inspection_body tool_inspection={@tool_inspection} />
    </Layouts.panel>
    """
  end

  attr :profile, :map, default: nil
  attr :harnesses, :list, required: true
  attr :harness_id, :string, required: true
  attr :harness_configurable?, :boolean, required: true
  attr :agent_modal, AgentModal, required: true
  attr :models, :list, required: true
  attr :agent, :map, required: true
  attr :thinking_levels, :list, required: true
  attr :error_banner, :string, default: nil
  attr :id_prefix, :string, default: ""
  attr :workbench_settings?, :boolean, default: true
  attr :close_event, :string, default: nil

  def agent_settings_pane(assigns) do
    assigns = assign_agent_settings_derived(assigns)

    ~H"""
    <div class="wb-utility-pane wb-agent-settings-pane">
      <AgentSettingsComponents.content
        :if={@profile}
        id={@id_prefix <> "agent-options"}
        active_tab={@agent_modal.tab}
        tab_event="select_agent_settings_tab"
        agents_available={not is_nil(@agent_modal.agents_file)}
      >
        <:agent>
          <.agent_settings_agent_tab
            id_prefix={@id_prefix}
            harnesses={@harnesses}
            harness_id={@harness_id}
            harness_configurable?={@harness_configurable?}
            profile={@profile}
            models={@models}
            active_model={@active_model}
            thinking_levels={@thinking_levels}
            show_codex_credits?={@show_codex_credits?}
            agent_modal={@agent_modal}
            error_banner={@error_banner}
          />
        </:agent>
        <:policy>
          <.agent_settings_policy_tab
            id_prefix={@id_prefix}
            formatted_policy={@formatted_policy}
            policy_form={@policy_form}
          />
        </:policy>
        <:budget>
          <.agent_settings_budget_tab
            id_prefix={@id_prefix}
            budget_summary={@budget_summary}
            monetary_budget?={@monetary_budget?}
            budget_form={@budget_form}
            max_turns={@max_turns}
            max_cost_usd={@max_cost_usd}
            max_elapsed_ms={@max_elapsed_ms}
          />
        </:budget>
        <:agents :if={@agent_modal.agents_file}>
          <AgentSettingsComponents.agents_editor
            id_prefix={@id_prefix <> "session-agent"}
            agents={@agent_modal.agents_file}
            change_event="edit_agent_instructions"
            save_event="save_agent_instructions"
          />
        </:agents>
        <:actions>
          <button
            :if={@workbench_settings?}
            id={@id_prefix <> "provider-settings-link"}
            type="button"
            class="btn btn-sm btn-ghost"
            phx-click="wb_open_pane"
            phx-value-kind="settings"
            phx-value-position="tab"
          >
            Manage settings
          </button>
          <.link
            :if={not @workbench_settings?}
            id={@id_prefix <> "provider-settings-link"}
            navigate={~p"/settings"}
          >
            Manage settings
          </.link>
          <button :if={@close_event} type="button" class="btn btn-sm" phx-click={@close_event}>
            Done
          </button>
        </:actions>
      </AgentSettingsComponents.content>
      <p :if={is_nil(@profile)} class="muted">Agent settings are unavailable for this session.</p>
    </div>
    """
  end

  attr :profile, :map, default: nil
  attr :harnesses, :list, required: true
  attr :harness_id, :string, required: true
  attr :harness_configurable?, :boolean, required: true
  attr :agent_modal, AgentModal, required: true
  attr :models, :list, required: true
  attr :agent, :map, required: true
  attr :thinking_levels, :list, required: true
  attr :error_banner, :string, default: nil
  attr :id_prefix, :string, default: ""

  def agent_settings_dialog(assigns) do
    assigns = assign_agent_settings_derived(assigns)

    ~H"""
    <AgentSettingsComponents.dialog
      :if={@profile}
      id={@id_prefix <> "agent-options"}
      title="Agent settings"
      active_tab={@agent_modal.tab}
      tab_event="select_agent_settings_tab"
      agents_available={not is_nil(@agent_modal.agents_file)}
    >
      <:agent>
        <.agent_settings_agent_tab
          id_prefix={@id_prefix}
          harnesses={@harnesses}
          harness_id={@harness_id}
          harness_configurable?={@harness_configurable?}
          profile={@profile}
          models={@models}
          active_model={@active_model}
          thinking_levels={@thinking_levels}
          show_codex_credits?={@show_codex_credits?}
          agent_modal={@agent_modal}
          error_banner={@error_banner}
        />
      </:agent>
      <:policy>
        <.agent_settings_policy_tab
          id_prefix={@id_prefix}
          formatted_policy={@formatted_policy}
          policy_form={@policy_form}
        />
      </:policy>
      <:budget>
        <.agent_settings_budget_tab
          id_prefix={@id_prefix}
          budget_summary={@budget_summary}
          monetary_budget?={@monetary_budget?}
          budget_form={@budget_form}
          max_turns={@max_turns}
          max_cost_usd={@max_cost_usd}
          max_elapsed_ms={@max_elapsed_ms}
        />
      </:budget>
      <:agents :if={@agent_modal.agents_file}>
        <AgentSettingsComponents.agents_editor
          id_prefix={@id_prefix <> "session-agent"}
          agents={@agent_modal.agents_file}
          change_event="edit_agent_instructions"
          save_event="save_agent_instructions"
        />
      </:agents>
      <:actions>
        <.link id={@id_prefix <> "provider-settings-link"} navigate={~p"/settings"}>
          Manage settings
        </.link>
        <button type="button" class="btn" data-close-panel>Done</button>
      </:actions>
    </AgentSettingsComponents.dialog>
    """
  end

  attr :tree, TreeState, required: true
  attr :session_id, :string, default: nil
  attr :session, :map, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :id_prefix, :string, default: ""
  attr :embedded_pane?, :boolean, default: false

  def session_tree_pane(assigns) do
    has_active_session? = is_binary(assigns.session_id) and assigns.session_id != ""

    assigns =
      assigns
      |> assign_session_tree_derived()
      |> assign(:has_active_session?, has_active_session?)

    ~H"""
    <div id={@id_prefix <> "session-tree-panel"} class="wb-utility-pane wb-session-tree-pane">
      <%= if @has_active_session? do %>
        <.session_tree_body
          tree={@tree}
          session_id={@session_id}
          inbox_filter={@inbox_filter}
          from_inbox?={@from_inbox?}
          id_prefix={@id_prefix}
          embedded_pane?={@embedded_pane?}
          filter_modes={@filter_modes}
          can_fork?={@can_fork?}
          search_form={@search_form}
        />
      <% else %>
        <div class="wb-pane-empty" data-contextual-empty="session_tree">
          <p class="muted">
            No active session selected — open or focus a session pane to inspect its tree.
          </p>
        </div>
      <% end %>
    </div>
    """
  end

  attr :tree, TreeState, required: true
  attr :session_id, :string, required: true
  attr :session, :map, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :id_prefix, :string, default: ""
  attr :embedded_pane?, :boolean, default: false

  def session_tree_panel(assigns) do
    assigns = assign_session_tree_derived(assigns)

    ~H"""
    <Layouts.panel id={@id_prefix <> "session-tree-panel"} title="Session tree" wide>
      <.session_tree_body
        tree={@tree}
        session_id={@session_id}
        inbox_filter={@inbox_filter}
        from_inbox?={@from_inbox?}
        id_prefix={@id_prefix}
        embedded_pane?={@embedded_pane?}
        filter_modes={@filter_modes}
        can_fork?={@can_fork?}
        search_form={@search_form}
      />
    </Layouts.panel>
    """
  end

  attr :id_prefix, :string, default: ""

  def slash_commands_help_pane(assigns) do
    assigns = assign(assigns, :commands, SlashCommands.all())

    ~H"""
    <div id={@id_prefix <> "slash-commands-help"} class="wb-utility-pane wb-slash-help-pane">
      <.slash_commands_help_body commands={@commands} id_prefix={@id_prefix} />
    </div>
    """
  end

  attr :id_prefix, :string, default: ""

  def slash_commands_help_panel(assigns) do
    assigns = assign(assigns, :commands, SlashCommands.all())

    ~H"""
    <Layouts.panel id={@id_prefix <> "slash-commands-help"} title="Slash commands" wide>
      <.slash_commands_help_body commands={@commands} id_prefix={@id_prefix} />
    </Layouts.panel>
    """
  end

  # Private helpers & subcomponents

  attr :tool_inspection, :map, default: nil

  defp tool_inspection_body(assigns) do
    ~H"""
    <ConversationComponents.tool_inspection
      :if={@tool_inspection}
      inspection={@tool_inspection}
    />
    <p :if={is_nil(@tool_inspection)} class="muted">Tool call details are no longer available.</p>
    """
  end

  defp assign_agent_settings_derived(assigns) do
    profile = assigns.profile
    modal = assigns.agent_modal
    agent = assigns.agent
    active_model = agent["model"]
    formatted_policy = AgentSettings.format_approval_policy(Map.get(agent, "approval_policy"))
    budget = Map.get(agent, "budget")

    show_codex_credits? =
      not is_nil(profile) and not is_nil(modal.codex_credits) and
        (profile.provider == "openai_codex" or
           String.starts_with?(active_model || "", "openai_codex:"))

    assign(assigns,
      active_model: active_model,
      formatted_policy: formatted_policy,
      budget_summary: AgentSettings.format_budget_summary(budget),
      monetary_budget?: is_map(budget) and is_number(budget["max_cost_usd"]),
      max_turns: get_in(agent, ["budget", "max_turns"]),
      max_cost_usd: get_in(agent, ["budget", "max_cost_usd"]),
      max_elapsed_ms: get_in(agent, ["budget", "max_elapsed_ms"]),
      show_codex_credits?: show_codex_credits?,
      policy_form: to_form(%{"approval_policy" => formatted_policy}),
      budget_form: to_form(%{})
    )
  end

  defp agent_settings_agent_tab(assigns) do
    ~H"""
    <label class="field-group" for={@id_prefix <> "settings-harness-select"}>
      <span class="field-label">Harness</span>
      <select
        id={@id_prefix <> "settings-harness-select"}
        name="harness_id"
        class="select"
        phx-change="select_empty_harness"
        disabled={not @harness_configurable?}
      >
        <option
          :for={harness <- @harnesses}
          value={harness.id}
          selected={harness.id == @harness_id}
        >
          {harness.name || harness.id}
        </option>
      </select>
    </label>
    <p :if={not @harness_configurable?} class="muted agent-note">
      Harness is fixed after the first message.
    </p>
    <div class="agent-current">
      <span class="section-title">Active in this conversation</span>
      <strong>{@profile.model_label}</strong>
      <small class="muted">
        {@profile.provider_label} · {@profile.thinking_label} reasoning
      </small>
    </div>
    <AgentSettingsComponents.agent_picker
      id_prefix={@id_prefix <> "session-agent"}
      models={@models}
      provider={@profile.provider}
      model={@active_model}
      thinking={@profile.thinking}
      thinking_levels={@thinking_levels}
      provider_event="select_provider"
      change_event="configure"
      provider_form_id={@id_prefix <> "provider-filter-form"}
      agent_form_id={@id_prefix <> "agent-config-form"}
      provider_select_id={@id_prefix <> "provider-select"}
      model_select_id={@id_prefix <> "model-select"}
      thinking_select_id={@id_prefix <> "thinking-select"}
    />
    <p
      :if={@active_model && not @profile.current_visible?}
      id={@id_prefix <> "active-model-note"}
      class="muted agent-note"
    >
      Browsing does not switch the active model (<code>{@active_model}</code>). Choose a model to switch.
    </p>
    <p
      :if={@profile.unavailable_reason}
      id={@id_prefix <> "model-unavailable-note"}
      class="muted agent-note"
    >
      {@profile.unavailable_reason}
    </p>
    <AgentSettingsComponents.codex_credits_toggle
      :if={@show_codex_credits?}
      id={@id_prefix <> "session-codex-credits"}
      allow_credits={@agent_modal.codex_credits.allow_credits}
      status_note={@agent_modal.codex_credits.status_note}
      error={@agent_modal.codex_credits.error}
      event="toggle_codex_credits"
      compact
    />
    <p :if={@error_banner} role="alert" class="flash-banner flash-error">{@error_banner}</p>
    """
  end

  defp agent_settings_policy_tab(assigns) do
    ~H"""
    <div class="agent-policy-section">
      <div class="agent-current">
        <span class="section-title">Tool approval policy</span>
        <span class="mono" id={@id_prefix <> "current-approval-policy"}>{@formatted_policy}</span>
      </div>
      <.form
        for={@policy_form}
        id={@id_prefix <> "approval-policy-form"}
        phx-submit="configure_approval_policy"
        class="agent-config-fields"
      >
        <label class="field-group">
          <span class="field-label">Approval policy</span>
          <input
            id={@id_prefix <> "approval-policy-input"}
            type="text"
            name="approval_policy"
            value={@formatted_policy}
            placeholder="never | mutating | tools=bash,write_file"
            class="input mono"
          />
        </label>
        <button id={@id_prefix <> "save-approval-policy-btn"} type="submit" class="btn btn-sm">
          Apply policy
        </button>
      </.form>
    </div>
    """
  end

  defp agent_settings_budget_tab(assigns) do
    ~H"""
    <div class="agent-budget-section">
      <div class="agent-current">
        <span class="section-title">Run budget</span>
        <span class="mono" id={@id_prefix <> "current-run-budget"}>{@budget_summary}</span>
      </div>
      <p :if={@monetary_budget?} id={@id_prefix <> "monetary-budget-warning"} class="muted">
        Monetary budget checks recorded cost at turn boundaries, including model-priced
        estimates where available. Missing usage or unknown prices mean the limit is not
        guaranteed to prevent charges; subscription and child-session usage are not reserved.
      </p>
      <.form
        for={@budget_form}
        id={@id_prefix <> "budget-config-form"}
        phx-submit="configure_budget"
        class="agent-config-fields"
      >
        <label class="field-group">
          <span class="field-label">Max turns</span>
          <input
            id={@id_prefix <> "budget-max-turns"}
            type="number"
            min="1"
            name="max_turns"
            value={@max_turns}
            class="input mono"
          />
        </label>
        <label class="field-group">
          <span class="field-label">Max cost (USD)</span>
          <input
            id={@id_prefix <> "budget-max-cost"}
            type="number"
            step="any"
            min="0.0001"
            name="max_cost_usd"
            value={@max_cost_usd}
            class="input mono"
          />
        </label>
        <label class="field-group">
          <span class="field-label">Max elapsed (ms)</span>
          <input
            id={@id_prefix <> "budget-max-elapsed"}
            type="number"
            min="1"
            name="max_elapsed_ms"
            value={@max_elapsed_ms}
            class="input mono"
          />
        </label>
        <div class="agent-budget-actions">
          <button id={@id_prefix <> "save-budget-btn"} type="submit" class="btn btn-sm">
            Apply budget
          </button>
          <button
            id={@id_prefix <> "clear-budget-btn"}
            type="button"
            class="btn btn-sm btn-ghost"
            phx-click="configure_budget"
            phx-value-clear="true"
          >
            Clear
          </button>
        </div>
      </.form>
    </div>
    """
  end

  defp assign_session_tree_derived(assigns) do
    can_fork? = not is_nil(assigns.session) and assigns.session.status != "archived"

    assign(assigns,
      filter_modes: @tree_filter_modes,
      can_fork?: can_fork?,
      search_form: to_form(%{"query" => assigns.tree.query})
    )
  end

  defp session_tree_body(assigns) do
    ~H"""
    <div class="tree-controls">
      <div class="tree-filter-pills" role="tablist" aria-label="Tree filter mode">
        <button
          :for={{mode, label} <- @filter_modes}
          id={"#{@id_prefix}tree-filter-#{mode}"}
          type="button"
          class={["inbox-pill inbox-pill-xs", @tree.filter == mode && "is-active"]}
          aria-pressed={to_string(@tree.filter == mode)}
          phx-click="tree_filter"
          phx-value-filter={mode}
        >
          {label}
        </button>
      </div>
      <div class="tree-search-row">
        <.form
          for={@search_form}
          id={@id_prefix <> "tree-search-form"}
          phx-change="tree_search"
          phx-submit="tree_search"
          class="tree-search-form"
        >
          <input
            id={@id_prefix <> "tree-search-input"}
            type="search"
            name="query"
            value={@tree.query}
            placeholder="Search steps…"
            aria-label="Search tree steps"
            autocomplete="off"
            class="input"
          />
        </.form>
        <button
          id={@id_prefix <> "tree-refresh-btn"}
          type="button"
          class="btn btn-sm"
          phx-click="tree_refresh"
          title="Refresh session tree"
        >
          Refresh
        </button>
      </div>
    </div>

    <div
      :if={@tree.error}
      id={@id_prefix <> "tree-error-banner"}
      role="alert"
      class="flash-banner flash-error"
    >
      <span>{@tree.error}</span>
    </div>

    <div class="tree-meta muted">
      <span>
        Showing {@tree.view.visible_count} of {@tree.view.total_nodes} steps · {length(
          @tree.view.conversations
        )} conversation(s)
      </span>
      <span :if={@tree.view.truncated?} class="badge badge-warn">truncated</span>
    </div>

    <div
      id={@id_prefix <> "session-tree-list"}
      class="tree-list"
      role="tree"
      aria-label="Session turn steps"
    >
      <p :if={@tree.view.rows == []} class="muted tree-empty">
        No matching turn steps in this session.
      </p>
      <.tree_step_row
        :for={row <- @tree.view.rows}
        row={row}
        session_id={@session_id}
        inbox_filter={@inbox_filter}
        from_inbox?={@from_inbox?}
        can_fork?={@can_fork?}
        id_prefix={@id_prefix}
        embedded_pane?={@embedded_pane?}
      />
    </div>
    """
  end

  defp slash_commands_help_body(assigns) do
    ~H"""
    <p class="muted slash-help-intro">
      Type <span class="mono">/</span>
      in the composer for auto-completion and ghost hints, <span class="mono">@</span>
      for workspace files, <span class="mono">/cwd &lt;dir&gt;</span>
      for directory completion, or <span class="mono">!cmd</span>
      / <span class="mono">!!cmd</span> for shell commands.
    </p>
    <ul id={@id_prefix <> "slash-commands-help-list"} class="slash-help-list">
      <li :for={cmd <- @commands} class="slash-help-item">
        <span class="mono slash-help-usage">{cmd.usage}</span>
        <span class="muted">{cmd.description}</span>
      </li>
    </ul>
    """
  end

  attr :row, :map, required: true
  attr :session_id, :string, required: true
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :can_fork?, :boolean, default: false
  attr :id_prefix, :string, default: ""
  attr :embedded_pane?, :boolean, default: false

  defp tree_step_row(assigns) do
    row = assigns.row

    switchable_tips =
      for tip <- row.conversation_tips, not tip.current? do
        %{
          id: tip.id,
          path:
            InboxFilter.session_path(
              assigns.session_id,
              assigns.inbox_filter,
              assigns.from_inbox?,
              tip.id
            )
        }
      end

    assigns =
      assign(assigns,
        kind_label: TreeState.kind_label(row.kind),
        switchable_tips: switchable_tips
      )

    ~H"""
    <div
      id={"#{@id_prefix}tree-node-#{@row.id}"}
      class={[
        "tree-row",
        @row.active_path? && "is-active-path",
        @row.current_leaf? && "is-current-leaf"
      ]}
      role="treeitem"
    >
      <div class="tree-row-main">
        <span :if={@row.prefix != ""} class="tree-prefix mono" aria-hidden="true">
          {@row.prefix}
        </span>
        <button
          :if={@row.foldable?}
          type="button"
          class="tree-fold-btn mono"
          phx-click="tree_toggle_fold"
          phx-value-entry_id={@row.id}
          aria-label={
            if(@row.folded?,
              do: "Expand branch ##{@row.id}",
              else: "Collapse branch ##{@row.id}"
            )
          }
          title={
            if(@row.folded?,
              do: "Expand (#{@row.hidden_descendants} hidden)",
              else: "Collapse branch"
            )
          }
        >
          {if(@row.folded?, do: "⊞", else: "⊟")}
        </button>
        <span
          class={["tree-active-dot", @row.active_path? && "is-on"]}
          aria-hidden="true"
          title={if(@row.active_path?, do: "On current conversation path")}
        >
          {if(@row.active_path?, do: "•", else: " ")}
        </span>
        <span class="tree-id mono muted">#{@row.id}</span>
        <span class={[
          "tree-kind-badge",
          "tree-kind-#{@row.kind}",
          @row.is_error && "is-error",
          @row.aborted && "is-aborted"
        ]}>
          {@kind_label}
        </span>
        <span class="tree-preview" title={@row.preview}>{@row.preview}</span>
        <span
          :if={@row.folded? and @row.hidden_descendants > 0}
          class="badge mono tree-folded-count"
        >
          +{@row.hidden_descendants}
        </span>
        <span
          :for={tip <- @row.conversation_tips}
          class={["badge mono tree-conv-tip", tip.current? && "badge-active"]}
        >
          conv #{tip.id}{if(tip.current?, do: " (current)", else: "")}
        </span>
      </div>
      <div class="tree-row-actions">
        <%= if @embedded_pane? do %>
          <button
            :for={tip <- @switchable_tips}
            type="button"
            class="btn btn-sm"
            phx-click="tree_switch_conversation"
            phx-value-cid={tip.id}
          >
            Switch to #{tip.id}
          </button>
        <% else %>
          <.link
            :for={tip <- @switchable_tips}
            data-panel-navigate
            patch={tip.path}
            class="btn btn-sm"
          >
            Switch to #{tip.id}
          </.link>
        <% end %>
        <button
          :if={@can_fork?}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="tree_branch_at"
          phx-value-entry_id={@row.id}
          phx-value-source_cid={@row.conversation_id}
        >
          Branch here
        </button>
        <button
          :if={@can_fork? and @row.kind == "user"}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="tree_edit_user_step"
          phx-value-entry_id={@row.id}
          phx-value-source_cid={@row.conversation_id}
        >
          Edit &amp; fork
        </button>
      </div>
    </div>
    """
  end
end
