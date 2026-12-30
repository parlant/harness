defmodule Extensions.Analytics.Live.SessionDetailTab do
  @moduledoc """
  Stateless Phoenix component rendering the single-session drill-down view
  (session header, summary KPIs, per-turn token waterfall chart, and
  chronological event table) for `Extensions.Analytics.Live`.
  """

  use Phoenix.Component

  alias Extensions.Analytics.Live.{Components, Format}

  @doc """
  Renders the Session Waterfall drill-down tab.
  """
  attr(:session_detail, :map, default: nil)
  attr(:session_error, :string, default: nil)
  attr(:filters, :map, required: true)
  attr(:charts, :map, required: true)

  def render(assigns) do
    ~H"""
    <section
      :if={not is_nil(@session_error)}
      id="analytics-session-error"
      class="card bg-base-100 border border-base-300 analytics-card"
    >
      <h3>Session unavailable</h3>
      <p class="muted">Could not inspect session: {@session_error}</p>
      <.link patch={Format.path_with_filters("/ext/analytics", @filters)} class="btn btn-sm">
        ← Back to Overview
      </.link>
    </section>

    <section
      :if={not is_nil(@session_detail)}
      id="analytics-session-detail"
      class="analytics-detail-stack"
    >
      <div class="card bg-base-100 border border-base-300 analytics-card analytics-detail-header">
        <div>
          <div class="analytics-detail-title">
            <h2>{@session_detail.session.title || @session_detail.session.session_id}</h2>
            <span class={["badge", Format.source_badge_class(@session_detail.session.source_kind)]}>
              {Format.source_label(@session_detail.session.source_kind)}
            </span>
          </div>
          <div class="mono muted analytics-sub-id">
            {@session_detail.session.session_id} · {@session_detail.session.cwd}
          </div>
        </div>

        <div class="analytics-row-actions">
          <.link patch={Format.path_with_filters("/ext/analytics", @filters)} class="btn btn-sm">
            ← Overview
          </.link>
          <.link
            :if={not is_nil(@session_detail.session.parent_session_id)}
            patch={
              Format.path_with_filters(
                "/ext/analytics/sessions/#{@session_detail.session.parent_session_id}",
                @filters
              )
            }
            class="btn btn-sm"
          >
            Parent Session
          </.link>
          <.link
            navigate={"/sessions/#{@session_detail.session.session_id}"}
            class="btn btn-sm btn-primary"
          >
            Open Session
          </.link>
        </div>
      </div>

      <section class="analytics-kpis">
        <Components.kpi_card label="Turns" value={@session_detail.session.totals.turn_count}>
          {@session_detail.session.totals.completed_turns} ok · {@session_detail.session.totals.error_turns} err · {@session_detail.session.totals.aborted_turns} abort
        </Components.kpi_card>

        <Components.kpi_card
          label="Cost"
          value={Format.format_cost(@session_detail.session.totals.cost_usd)}
        >
          {Format.format_tokens(@session_detail.session.totals.prompt_tokens)} prompt · {Format.format_tokens(
            @session_detail.session.totals.output_tokens
          )} out
        </Components.kpi_card>

        <Components.kpi_card label="Tools" value={@session_detail.session.totals.tool_calls}>
          {@session_detail.session.totals.tool_errors} errors · {Format.format_ms(
            @session_detail.session.totals.tool_duration_ms
          )} total
        </Components.kpi_card>

        <Components.kpi_card label="Restarts" value={@session_detail.session.totals.restarts}>
          {Format.format_ms(@session_detail.session.totals.wasted_ms)} wasted on errors/aborts
        </Components.kpi_card>
      </section>

      <Components.chart_card
        id="chart-session-waterfall"
        title="Per-Turn Token & Latency Waterfall"
        spec={Map.get(@charts, :session_waterfall, "")}
      />

      <section class="card bg-base-100 border border-base-300 analytics-card">
        <div class="analytics-card-header">
          <h3>Chronological Waterfall ({length(@session_detail.events)} events)</h3>
        </div>
        <div class="analytics-table-wrap">
          <table id="analytics-waterfall-table" class="table table-sm analytics-table">
            <thead>
              <tr>
                <th>#</th>
                <th>Kind</th>
                <th>Model / Tool</th>
                <th>Thinking</th>
                <th class="num">Prompt (in / cache / out)</th>
                <th class="num">Cost</th>
                <th class="num">Duration</th>
                <th class="num">tok/s</th>
                <th>Outcome</th>
              </tr>
            </thead>
            <tbody>
              <.waterfall_event_row :for={ev <- @session_detail.events} event={ev} />
            </tbody>
          </table>
        </div>
      </section>
    </section>
    """
  end

  attr(:event, :map, required: true)

  defp waterfall_event_row(assigns) do
    ~H"""
    <%= case @event.kind do %>
      <% "assistant" -> %>
        <tr>
          <td class="mono">#{@event.entry_id || "—"}</td>
          <td>
            <span class={["badge", Format.event_badge_class("assistant", @event)]}>assistant</span>
          </td>
          <td class="mono">{@event.provider}:{@event.model}</td>
          <td class="mono">{@event.thinking}</td>
          <td class="num mono">
            {Format.format_tokens(@event.prompt_tokens)} / {Format.format_tokens(
              @event.cache_read_tokens
            )} / {Format.format_tokens(@event.output_tokens)}
          </td>
          <td class="num">{Format.format_cost(@event.cost_usd)}</td>
          <td class="num">{Format.format_ms(@event.duration_ms)}</td>
          <td class="num">{Format.format_tps(@event.tps)}</td>
          <td>
            <span class={["badge", Format.outcome_badge_class(@event.outcome)]}>
              {@event.finish_reason}
            </span>
          </td>
        </tr>
      <% "tool_result" -> %>
        <tr>
          <td class="mono">#{@event.entry_id || "—"}</td>
          <td>
            <span class={["badge", Format.event_badge_class("tool_result", @event)]}>
              tool_result
            </span>
          </td>
          <td class="mono">{@event.name}</td>
          <td class="mono">—</td>
          <td class="num mono">—</td>
          <td class="num">—</td>
          <td class="num">{Format.format_ms(@event.duration_ms)}</td>
          <td class="num">—</td>
          <td>
            <span class={["badge", if(@event.is_error, do: "badge-danger", else: "badge-active")]}>
              {if(@event.is_error, do: @event.diagnostic || "error", else: "ok")}
            </span>
          </td>
        </tr>
      <% kind -> %>
        <tr>
          <td class="mono">#{@event.entry_id || "—"}</td>
          <td>
            <span class={["badge", Format.event_badge_class(kind, @event)]}>{kind}</span>
          </td>
          <td class="mono">
            <span class="muted">{@event.preview}</span>
          </td>
          <td class="mono">—</td>
          <td class="num mono">—</td>
          <td class="num">—</td>
          <td class="num">—</td>
          <td class="num">—</td>
          <td>
            <span class="muted">—</span>
          </td>
        </tr>
    <% end %>
    """
  end
end
