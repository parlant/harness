defmodule Extensions.Analytics.Live.OverviewTab do
  @moduledoc """
  Stateless Phoenix component rendering the Overview tab (KPI summary grid,
  Vega-Lite charts, and sortable sessions table) for `Extensions.Analytics.Live`.
  """

  use Phoenix.Component

  alias Extensions.Analytics.Live.{Components, Format}

  @sort_columns [
    {"updated_at", "Updated"},
    {"cost", "Cost"},
    {"tokens", "Prompt Tokens"},
    {"p90_ms", "p90 Latency"},
    {"errors", "Errors"}
  ]

  @doc """
  Renders the Overview analytics tab.
  """
  attr(:kpis, :map, required: true)
  attr(:sessions, :list, required: true)
  attr(:filters, :map, required: true)
  attr(:charts, :map, required: true)

  def render(assigns) do
    assigns = assign(assigns, :sort_columns, @sort_columns)

    ~H"""
    <section id="analytics-kpis" class="analytics-kpis">
      <Components.kpi_card label="Sessions" value={@kpis.session_count}>
        {@kpis.sessions_by_source["native_active"]} active · {@kpis.sessions_by_source[
          "native_archived"
        ]} archived · {@kpis.sessions_by_source["imported_archive"]} imported
      </Components.kpi_card>

      <Components.kpi_card
        label="Turns & Reliability"
        value={"#{@kpis.completed_turns} / #{@kpis.turn_count}"}
      >
        {Format.format_tokens(@kpis.output_tokens)} out · {@kpis.error_turns + @kpis.aborted_turns} err/abort · {Format.format_ms(
          @kpis.wasted_ms
        )} wasted
      </Components.kpi_card>

      <Components.kpi_card label="Total Cost" value={Format.format_cost(@kpis.cost_usd)}>
        {if(@kpis.cost_usd == 0.0 and @kpis.turn_count > 0,
          do: "Includes zero-cost / subscription turns",
          else: "Recorded provider usage cost"
        )}
      </Components.kpi_card>

      <Components.kpi_card label="Prompt & Cache" value={Format.format_pct(@kpis.cache_hit_pct)}>
        {Format.format_tokens(@kpis.prompt_tokens)} prompt · {Format.format_tokens(
          @kpis.cached_tokens
        )} cached · {Format.format_tokens(@kpis.uncached_tokens)} uncached
      </Components.kpi_card>

      <Components.kpi_card
        label="Response Speed"
        value={"#{Format.format_seconds(@kpis.p50_turn_ms)} p50"}
      >
        {Format.format_seconds(@kpis.p90_turn_ms)} p90 · {Format.format_tps(@kpis.median_tps)} median
      </Components.kpi_card>

      <Components.kpi_card label="Tool Calls" value={@kpis.tool_calls}>
        {Format.format_pct(@kpis.tool_error_pct)} error ({@kpis.tool_errors}) · {Format.format_ms(
          @kpis.p50_tool_ms
        )} p50 · {Format.format_ms(@kpis.p90_tool_ms)} p90
      </Components.kpi_card>
    </section>

    <section class="analytics-charts-grid">
      <Components.chart_card
        id="chart-daily-spend"
        title="Daily Spend & Output Tokens"
        spec={Map.get(@charts, :daily_spend, "")}
      />

      <Components.chart_card
        id="chart-model-speed"
        title="Model Speed & Latency"
        subtitle="Click bar to drill down"
        click_event="chart_select_model"
        spec={Map.get(@charts, :model_speed, "")}
      />

      <Components.chart_card
        id="chart-context-band"
        title="Context Band × Cache Hit Latency"
        spec={Map.get(@charts, :context_band, "")}
      />

      <Components.chart_card
        id="chart-tool-volume"
        title="Tool Volume & Error Rate"
        subtitle="Click bar to drill down"
        click_event="chart_select_tool"
        spec={Map.get(@charts, :tool_volume, "")}
      />
    </section>

    <section class="card bg-base-100 border border-base-300 analytics-card">
      <div class="analytics-card-header">
        <h3>Sessions ({length(@sessions)})</h3>
        <div class="analytics-sort-bar">
          <span class="muted">Sort:</span>
          <button
            :for={{col, label} <- @sort_columns}
            id={"analytics-sort-#{col}"}
            type="button"
            class={[
              "btn btn-xs analytics-sort-btn",
              if(@filters.sort_by == col, do: "btn-primary btn-soft is-active", else: "btn-ghost")
            ]}
            phx-click="sort_sessions"
            phx-value-col={col}
          >
            {label}{if(@filters.sort_by == col, do: Format.sort_arrow(@filters.sort_dir), else: "")}
          </button>
        </div>
      </div>

      <div class="analytics-table-wrap">
        <table id="analytics-sessions-table" class="table table-sm analytics-table">
          <thead>
            <tr>
              <th>Session</th>
              <th>Source</th>
              <th>Workspace</th>
              <th>Models</th>
              <th class="num">Turns</th>
              <th class="num">Prompt</th>
              <th class="num">Cache %</th>
              <th class="num">p90</th>
              <th class="num">Errors</th>
              <th class="num">Cost</th>
              <th>Actions</th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@sessions == []}>
              <td colspan="11" class="muted">No sessions match the active filters.</td>
            </tr>
            <tr
              :for={s <- @sessions}
              id={"analytics-session-row-#{s.session_id}"}
              data-session-id={s.session_id}
            >
              <td>
                <div class="analytics-sess-title">{s.title || Format.short_id(s.session_id)}</div>
                <div class="mono muted analytics-sub-id">
                  {s.session_id}
                  <span :if={s.is_subsession} class="badge">sub</span>
                </div>
              </td>
              <td>
                <span class={["badge", Format.source_badge_class(s.source_kind)]}>
                  {Format.source_label(s.source_kind)}
                </span>
              </td>
              <td>
                <button
                  :if={s.cwd != ""}
                  type="button"
                  class="analytics-link-btn mono"
                  phx-click="filter_cwd"
                  phx-value-cwd={s.cwd}
                  title="Filter by workspace"
                >
                  {s.cwd}
                </button>
                <span :if={s.cwd == ""} class="muted">—</span>
              </td>
              <td class="mono">{Enum.join(s.models, ", ")}</td>
              <td class="num">{s.turn_count}</td>
              <td class="num">{Format.format_tokens(s.prompt_tokens)}</td>
              <td class="num">{Format.format_pct(Format.session_cache_pct(s))}</td>
              <td class="num">{Format.format_seconds(s.p90_turn_ms)}</td>
              <td class="num">{s.total_errors}</td>
              <td class="num">{Format.format_cost(s.cost_usd)}</td>
              <td class="analytics-row-actions">
                <.link
                  patch={Format.path_with_filters("/ext/analytics/sessions/#{s.session_id}", @filters)}
                  class="btn btn-sm"
                >
                  Inspect
                </.link>
                <.link navigate={"/sessions/#{s.session_id}"} class="btn btn-sm">
                  Open →
                </.link>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end
end
