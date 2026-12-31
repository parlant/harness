defmodule HWeb.AgentSettingsComponents do
  @moduledoc "Reusable tabbed Agent settings UI for session creation and configuration."

  use HWeb, :html

  alias HWeb.{AgentSettings, Layouts}
  alias HWeb.AgentSettings.SessionDraft

  attr :id, :string, required: true
  attr :title, :string, default: "Agent settings"
  attr :active_tab, :string, default: "agent"
  attr :tab_event, :string, default: nil
  attr :agents_available, :boolean, default: false
  slot :agent, required: true
  slot :policy
  slot :budget
  slot :agents
  slot :actions

  def dialog(assigns) do
    ~H"""
    <Layouts.panel id={@id} title={@title} wide>
      <.content
        active_tab={@active_tab}
        tab_event={@tab_event}
        agents_available={@agents_available}
      >
        <:agent>{render_slot(@agent)}</:agent>
        <:policy :if={@policy != []}>{render_slot(@policy)}</:policy>
        <:budget :if={@budget != []}>{render_slot(@budget)}</:budget>
        <:agents :if={@agents != []}>{render_slot(@agents)}</:agents>
        <:actions :if={@actions != []}>{render_slot(@actions)}</:actions>
      </.content>
    </Layouts.panel>
    """
  end

  attr :id, :string, default: nil
  attr :active_tab, :string, default: "agent"
  attr :tab_event, :string, default: nil
  attr :agents_available, :boolean, default: false
  slot :agent, required: true
  slot :policy
  slot :budget
  slot :agents
  slot :actions

  def content(assigns) do
    ~H"""
    <div id={@id} class="agent-settings-dialog">
      <div
        class="agent-settings-tabs"
        role="tablist"
        aria-label="Settings section"
        aria-orientation="vertical"
      >
        <button
          type="button"
          role="tab"
          class={["agent-settings-tab", @active_tab == "agent" && "is-active"]}
          aria-selected={to_string(@active_tab == "agent")}
          phx-click={@tab_event}
          phx-value-tab="agent"
        >
          Agent
        </button>
        <button
          :if={@policy != []}
          type="button"
          role="tab"
          class={["agent-settings-tab", @active_tab == "policy" && "is-active"]}
          aria-selected={to_string(@active_tab == "policy")}
          phx-click={@tab_event}
          phx-value-tab="policy"
        >
          Approvals
        </button>
        <button
          :if={@budget != []}
          type="button"
          role="tab"
          class={["agent-settings-tab", @active_tab == "budget" && "is-active"]}
          aria-selected={to_string(@active_tab == "budget")}
          phx-click={@tab_event}
          phx-value-tab="budget"
        >
          Run budget
        </button>
        <button
          :if={@agents_available}
          type="button"
          role="tab"
          class={["agent-settings-tab", @active_tab == "agents" && "is-active"]}
          aria-selected={to_string(@active_tab == "agents")}
          phx-click={@tab_event}
          phx-value-tab="agents"
        >
          AGENTS.md
        </button>
      </div>
      <div class="agent-settings-body">
        <div role="tabpanel" class="agent-settings-pane" hidden={@active_tab != "agent"}>
          {render_slot(@agent)}
        </div>
        <div
          :if={@policy != []}
          role="tabpanel"
          class="agent-settings-pane"
          hidden={@active_tab != "policy"}
        >
          {render_slot(@policy)}
        </div>
        <div
          :if={@budget != []}
          role="tabpanel"
          class="agent-settings-pane"
          hidden={@active_tab != "budget"}
        >
          {render_slot(@budget)}
        </div>
        <div
          :if={@agents_available}
          role="tabpanel"
          class="agent-settings-pane"
          hidden={@active_tab != "agents"}
        >
          {render_slot(@agents)}
        </div>
      </div>
      <div :if={@actions != []} class="agent-panel-actions agent-settings-actions">
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :id_prefix, :string, required: true
  attr :directory_id, :string, required: true
  attr :form_id, :string, required: true
  attr :codex_credits_id, :string, required: true
  attr :harness_select_id, :string, default: nil
  attr :session_id_input_id, :string, default: nil
  attr :draft, SessionDraft, default: nil
  attr :harnesses, :list, required: true
  attr :models, :list, required: true
  attr :thinking_levels, :list, default: AgentSettings.thinking_levels()

  def new_session_dialog(assigns) do
    ~H"""
    <.dialog
      :if={@draft}
      id={@id}
      title="New session"
      active_tab={@draft.tab}
      tab_event="select_session_settings_tab"
      agents_available={not is_nil(@draft.agents)}
    >
      <:agent>
        <p class="workspace-session-target">
          <span class="field-label">Directory · {@draft.env_id}</span>
          <span id={@directory_id} class="mono">{@draft.cwd}</span>
        </p>
        <.form
          for={@draft.form}
          id={@form_id}
          phx-change="edit_session_draft"
          phx-submit="start_session"
          class="workspace-new-session-form"
        >
          <p :if={@draft.error} class="flash-banner flash-error" role="alert">
            {@draft.error}
          </p>
          <label class="field-group">
            <span class="field-label">Harness</span>
            <select
              id={@harness_select_id || @id_prefix <> "-harness-select"}
              name="harness_id"
              class="select"
            >
              <option
                :for={harness <- @harnesses}
                value={harness.id}
                selected={harness.id == @draft.fields["harness_id"]}
              >
                {harness.name || harness.id}
              </option>
            </select>
          </label>
          <.agent_fields
            id_prefix={@id_prefix}
            models={@models}
            provider={@draft.fields["provider"]}
            model={@draft.fields["model"]}
            thinking={@draft.fields["thinking"]}
            use_defaults={true}
            thinking_levels={@thinking_levels}
          />
          <.codex_credits_toggle
            :if={
              not is_nil(@draft.codex_credits) and
                @draft.fields["provider"] in ["", "openai_codex"]
            }
            id={@codex_credits_id}
            allow_credits={@draft.codex_credits.allow_credits}
            status_note={@draft.codex_credits.status_note}
            error={@draft.codex_credits.error}
            event="toggle_session_codex_credits"
            compact
          />
          <label class="field-group">
            <span class="field-label">Session ID (optional)</span>
            <input
              id={@session_id_input_id || @id_prefix <> "-session-id-input"}
              type="text"
              name="session_id"
              value={@draft.fields["session_id"]}
              placeholder="auto-generated"
              class="input mono"
            />
          </label>
          <div class="new-session-actions">
            <button type="button" class="btn" data-close-panel>Cancel</button>
            <button type="submit" class="btn btn-primary" phx-disable-with="Starting…">
              Start session
            </button>
          </div>
        </.form>
      </:agent>
      <:agents :if={@draft.agents}>
        <.agents_editor
          id_prefix={@id_prefix}
          agents={@draft.agents}
          change_event="edit_session_agents"
          save_event="save_session_agents"
        />
      </:agents>
    </.dialog>
    """
  end

  attr :id_prefix, :string, required: true
  attr :models, :list, required: true
  attr :provider, :string, default: nil
  attr :model, :string, default: nil
  attr :thinking, :string, default: nil
  attr :use_defaults, :boolean, default: false
  attr :thinking_levels, :list, required: true
  attr :provider_select_id, :string, default: nil
  attr :model_select_id, :string, default: nil
  attr :thinking_select_id, :string, default: nil

  def agent_fields(assigns) do
    assigns = prepare_agent_select_assigns(assigns)

    ~H"""
    <.provider_select_field
      id={@provider_select_id}
      providers={@providers}
      selected_provider={@selected_provider}
      use_defaults={@use_defaults}
    />
    <.model_and_thinking_fields
      model_select_id={@model_select_id}
      thinking_select_id={@thinking_select_id}
      models_for_provider={@models_for_provider}
      model={@model}
      thinking={@thinking}
      thinking_levels={@thinking_levels}
      use_defaults={@use_defaults}
    />
    """
  end

  attr :id_prefix, :string, required: true
  attr :models, :list, required: true
  attr :provider, :string, default: nil
  attr :model, :string, default: nil
  attr :thinking, :string, default: nil
  attr :use_defaults, :boolean, default: false
  attr :thinking_levels, :list, required: true
  attr :change_event, :string, required: true
  attr :provider_event, :string, default: nil
  attr :provider_form_id, :string, default: nil
  attr :agent_form_id, :string, default: nil
  attr :provider_select_id, :string, default: nil
  attr :model_select_id, :string, default: nil
  attr :thinking_select_id, :string, default: nil

  def agent_picker(assigns) do
    assigns =
      assigns
      |> prepare_agent_select_assigns()
      |> assign(
        provider_event: assigns.provider_event || assigns.change_event,
        provider_form_id: assigns.provider_form_id || assigns.id_prefix <> "-provider-form",
        agent_form_id: assigns.agent_form_id || assigns.id_prefix <> "-agent-form",
        provider_form: to_form(%{}),
        agent_form: to_form(%{})
      )

    ~H"""
    <.form
      for={@provider_form}
      id={@provider_form_id}
      phx-change={@provider_event}
      class="field-group"
    >
      <.provider_select_field
        id={@provider_select_id}
        providers={@providers}
        selected_provider={@selected_provider}
        use_defaults={@use_defaults}
      />
    </.form>
    <.form
      for={@agent_form}
      id={@agent_form_id}
      phx-change={@change_event}
      phx-auto-recover="ignore"
      class="agent-config-fields"
    >
      <.model_and_thinking_fields
        model_select_id={@model_select_id}
        thinking_select_id={@thinking_select_id}
        models_for_provider={@models_for_provider}
        model={@model}
        thinking={@thinking}
        thinking_levels={@thinking_levels}
        use_defaults={@use_defaults}
      />
    </.form>
    """
  end

  attr :id, :string, default: "codex-credits-toggle"
  attr :allow_credits, :boolean, required: true
  attr :status_note, :string, default: nil
  attr :error, :string, default: nil
  attr :event, :string, required: true
  attr :compact, :boolean, default: false

  def codex_credits_toggle(assigns) do
    ~H"""
    <div id={@id} class={["codex-credits-box", @compact && "is-compact"]}>
      <div class="codex-credits-row">
        <div class="codex-credits-copy">
          <strong>Allow Codex workspace credits</strong>
          <small class="muted">
            When included Codex quota is exhausted, allow pooled or managed runs to spend workspace credits.
            Applies daemon-wide across clients.
          </small>
        </div>
        <button
          id={@id <> "-btn"}
          type="button"
          role="switch"
          aria-checked={to_string(@allow_credits)}
          class={["switch-toggle", @allow_credits && "is-on"]}
          phx-click={@event}
          phx-value-allow_credits={to_string(not @allow_credits)}
        >
          <span
            class="toggle toggle-primary toggle-xs"
            aria-checked={to_string(@allow_credits)}
            aria-hidden="true"
          ></span>
          <span class="switch-label">{if(@allow_credits, do: "Allowed", else: "Disabled")}</span>
        </button>
      </div>
      <p :if={@status_note} class="muted codex-credits-note">{@status_note}</p>
      <p :if={@error} role="alert" class="flash-banner flash-error">{@error}</p>
    </div>
    """
  end

  attr :id_prefix, :string, required: true
  attr :agents, :map, required: true
  attr :change_event, :string, required: true
  attr :save_event, :string, required: true

  def agents_editor(assigns) do
    assigns = assign(assigns, :agents_form, to_form(%{"text" => assigns.agents.text}))

    ~H"""
    <.form
      for={@agents_form}
      id={@id_prefix <> "-agents-form"}
      phx-change={@change_event}
      phx-submit={@save_event}
    >
      <p class="muted">This existing AGENTS.md is saved separately from the session settings.</p>
      <p :if={@agents.error} role="alert" class="flash-banner flash-error">{@agents.error}</p>
      <textarea
        id={@id_prefix <> "-agents-text"}
        name="text"
        class="textarea agent-settings-editor mono"
        spellcheck="false"
      >{@agents.text}</textarea>
      <div class="agent-settings-save-row">
        <span :if={@agents.text != @agents.saved_text} class="muted">Unsaved AGENTS.md changes</span>
        <button type="submit" class="btn" disabled={@agents.text == @agents.saved_text}>
          Save AGENTS.md
        </button>
      </div>
    </.form>
    """
  end

  attr :id, :string, required: true
  attr :providers, :list, required: true
  attr :selected_provider, :string, default: nil
  attr :use_defaults, :boolean, required: true

  defp provider_select_field(assigns) do
    ~H"""
    <label class="field-group">
      <span class="field-label">Provider</span>
      <select
        id={@id}
        name="provider"
        class="select"
        disabled={@providers == [] and not @use_defaults}
      >
        <option :if={@use_defaults} value="" selected={@selected_provider in [nil, ""]}>
          Use H defaults
        </option>
        <option :if={@providers == [] and not @use_defaults}>No providers</option>
        <option :for={{id, label} <- @providers} value={id} selected={id == @selected_provider}>
          {label}
        </option>
      </select>
    </label>
    """
  end

  attr :model_select_id, :string, required: true
  attr :thinking_select_id, :string, required: true
  attr :models_for_provider, :list, required: true
  attr :model, :string, default: nil
  attr :thinking, :string, default: nil
  attr :thinking_levels, :list, required: true
  attr :use_defaults, :boolean, required: true

  defp model_and_thinking_fields(assigns) do
    ~H"""
    <label class="field-group">
      <span class="field-label">Model</span>
      <select
        id={@model_select_id}
        name="model"
        class="select"
        disabled={@models_for_provider == [] and not @use_defaults}
      >
        <option :if={@use_defaults} value="" selected={@model in [nil, ""]}>
          Use H default model
        </option>
        <option :if={@models_for_provider == [] and not @use_defaults} value="">
          Choose a model
        </option>
        <option
          :if={
            not @use_defaults and @models_for_provider != [] and
              not Enum.any?(@models_for_provider, &(&1.id == @model))
          }
          value=""
          selected
          disabled
        >
          Choose a model
        </option>
        <option :for={item <- @models_for_provider} value={item.id} selected={item.id == @model}>
          {item.name || item.id}{if(item[:unavailable_reason], do: " · unavailable")}
        </option>
      </select>
    </label>
    <label class="field-group">
      <span class="field-label">Thinking</span>
      <select id={@thinking_select_id} name="thinking" class="select">
        <option :if={@use_defaults} value="" selected={@thinking in [nil, ""]}>
          Use H default
        </option>
        <option :for={level <- @thinking_levels} value={level} selected={level == @thinking}>
          {AgentSettings.thinking_label(level)}
        </option>
      </select>
      <small class="muted">
        Higher effort can take longer and use more tokens. Support varies by model.
      </small>
    </label>
    """
  end

  defp prepare_agent_select_assigns(assigns) do
    providers = AgentSettings.provider_options(assigns.models)

    selected_provider =
      cond do
        assigns.provider not in [nil, ""] ->
          assigns.provider

        assigns.use_defaults ->
          ""

        true ->
          case providers do
            [{first_id, _label} | _] -> first_id
            [] -> nil
          end
      end

    assign(assigns,
      providers: providers,
      selected_provider: selected_provider,
      models_for_provider: AgentSettings.models_for(assigns.models, selected_provider),
      provider_select_id: assigns.provider_select_id || assigns.id_prefix <> "-provider-select",
      model_select_id: assigns.model_select_id || assigns.id_prefix <> "-model-select",
      thinking_select_id: assigns.thinking_select_id || assigns.id_prefix <> "-thinking-select"
    )
  end
end
