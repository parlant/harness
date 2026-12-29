defmodule Extensions.Analytics.Live.Components do
  @moduledoc false

  use Phoenix.Component

  alias Extensions.Analytics.Live.Format
  alias Extensions.Analytics.Query

  attr(:filters, :map, required: true)
  attr(:filter_options, :map, required: true)

  def filter_bar(assigns) do
    ~H"""
    <section class="card bg-base-100 border border-base-300 analytics-card analytics-filters-card">
      <div class="analytics-window-pills" role="group" aria-label="Time window">
        <button
          :for={win <- ~w(24h 7d 30d 90d all)}
          id={"analytics-window-#{win}"}
          type="button"
          class={[
            "btn btn-xs rounded-full analytics-pill",
            if(@filters.window == win, do: "btn-primary is-active", else: "btn-soft")
          ]}
          phx-click="set_window"
          phx-value-window={win}
        >
          {Format.window_label(win)}
        </button>
      </div>

      <form id="analytics-filter-form" class="analytics-filter-form" phx-change="filter_change">
        <label class="analytics-filter-field">
          <span>Source</span>
          <select name="source" class="select select-sm analytics-select">
            <option
              :for={
                {val, label} <- [
                  {"all", "All sources"},
                  {"native", "Native (all)"},
                  {"native_active", "Native active"},
                  {"native_archived", "Native archived"},
                  {"imported_archive", "Imported archive"}
                ]
              }
              value={val}
              selected={@filters.source == val}
            >
              {label}
            </option>
          </select>
        </label>

        <label class="analytics-filter-field">
          <span>Hierarchy</span>
          <select name="subsessions" class="select select-sm analytics-select">
            <option
              :for={
                {val, label} <- [
                  {"all", "All sessions"},
                  {"roots_only", "Root sessions"},
                  {"subsessions_only", "Subsessions"}
                ]
              }
              value={val}
              selected={@filters.subsessions == val}
            >
              {label}
            </option>
          </select>
        </label>

        <label class="analytics-filter-field">
          <span>Provider</span>
          <select name="provider" class="select select-sm analytics-select">
            <option value="all" selected={is_nil(@filters.provider)}>All providers</option>
            <option
              :for={p <- @filter_options.providers}
              value={p}
              selected={@filters.provider == p}
            >
              {p}
            </option>
          </select>
        </label>

        <label class="analytics-filter-field">
          <span>Model</span>
          <select name="model" class="select select-sm analytics-select">
            <option value="all" selected={is_nil(@filters.model)}>All models</option>
            <option
              :for={m <- @filter_options.models}
              value={m}
              selected={@filters.model == m}
            >
              {m}
            </option>
          </select>
        </label>

        <label class="analytics-filter-field">
          <span>Workspace</span>
          <select name="cwd" class="select select-sm analytics-select">
            <option value="all" selected={is_nil(@filters.cwd)}>All workspaces</option>
            <option
              :for={w <- @filter_options.workspaces}
              value={w}
              selected={@filters.cwd == w}
            >
              {w}
            </option>
          </select>
        </label>

        <label class="analytics-filter-field">
          <span>Cache</span>
          <select name="cache" class="select select-sm analytics-select">
            <option
              :for={
                {val, label} <- [
                  {"all", "All cache"},
                  {"hit", "Cache hit"},
                  {"miss", "Cache miss"}
                ]
              }
              value={val}
              selected={@filters.cache == val}
            >
              {label}
            </option>
          </select>
        </label>

        <button
          :if={@filters != Query.default_filters()}
          id="analytics-reset-filters-btn"
          type="button"
          class="btn btn-sm"
          phx-click="reset_filters"
        >
          Reset
        </button>
      </form>
    </section>
    """
  end

  attr(:kpis, :map, required: true)
  attr(:sessions, :list, required: true)
  attr(:filters, :map, required: true)
  attr(:charts, :map, required: true)

  def overview_tab(assigns) do
    ~H"""
    <section id="analytics-kpis" class="analytics-kpis">
      <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
        <div class="analytics-kpi-label">Sessions</div>
        <div class="analytics-kpi-value">{@kpis.session_count}</div>
        <div class="analytics-kpi-sub">
          {@kpis.sessions_by_source["native_active"]} active ·
          {@kpis.sessions_by_source["native_archived"]} archived ·
          {@kpis.sessions_by_source["imported_archive"]} imported
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
        <div class="analytics-kpi-label">Turns &amp; Reliability</div>
        <div class="analytics-kpi-value">{@kpis.completed_turns} / {@kpis.turn_count}</div>
        <div class="analytics-kpi-sub">
          {Format.format_tokens(@kpis.output_tokens)} out ·
          {@kpis.error_turns + @kpis.aborted_turns} err/abort ·
          {Format.format_ms(@kpis.wasted_ms)} wasted
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
        <div class="analytics-kpi-label">Total Cost</div>
        <div class="analytics-kpi-value">{Format.format_cost(@kpis.cost_usd)}</div>
        <div class="analytics-kpi-sub">
          {if @kpis.cost_usd == 0.0 and @kpis.turn_count > 0,
            do: "Includes zero-cost / subscription turns",
            else: "Recorded provider usage cost"}
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
        <div class="analytics-kpi-label">Prompt &amp; Cache</div>
        <div class="analytics-kpi-value">{Format.format_pct(@kpis.cache_hit_pct)}</div>
        <div class="analytics-kpi-sub">
          {Format.format_tokens(@kpis.prompt_tokens)} prompt ·
          {Format.format_tokens(@kpis.cached_tokens)} cached ·
          {Format.format_tokens(@kpis.uncached_tokens)} uncached
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
        <div class="analytics-kpi-label">Response Speed</div>
        <div class="analytics-kpi-value">{Format.format_seconds(@kpis.p50_turn_ms)} p50</div>
        <div class="analytics-kpi-sub">
          {Format.format_seconds(@kpis.p90_turn_ms)} p90 ·
          {Format.format_tps(@kpis.median_tps)} median
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
        <div class="analytics-kpi-label">Tool Calls</div>
        <div class="analytics-kpi-value">{@kpis.tool_calls}</div>
        <div class="analytics-kpi-sub">
          {Format.format_pct(@kpis.tool_error_pct)} error ({@kpis.tool_errors}) ·
          {Format.format_ms(@kpis.p50_tool_ms)} p50 · {Format.format_ms(@kpis.p90_tool_ms)} p90
        </div>
      </div>
    </section>

    <section class="analytics-charts-grid">
      <div class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
        <div class="analytics-card-header">
          <h3>Daily Spend &amp; Output Tokens</h3>
        </div>
        <div
          id="chart-daily-spend"
          class="analytics-chart-host"
          phx-hook="AnalyticsVegaChart"
          phx-update="ignore"
          data-spec={@charts.daily_spend}
        >
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
        <div class="analytics-card-header">
          <h3>Model Speed &amp; Latency</h3>
          <span class="muted">Click bar to drill down</span>
        </div>
        <div
          id="chart-model-speed"
          class="analytics-chart-host"
          phx-hook="AnalyticsVegaChart"
          phx-update="ignore"
          data-click-event="chart_select_model"
          data-spec={@charts.model_speed}
        >
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
        <div class="analytics-card-header">
          <h3>Context Band × Cache Hit Latency</h3>
        </div>
        <div
          id="chart-context-band"
          class="analytics-chart-host"
          phx-hook="AnalyticsVegaChart"
          phx-update="ignore"
          data-spec={@charts.context_band}
        >
        </div>
      </div>

      <div class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
        <div class="analytics-card-header">
          <h3>Tool Volume &amp; Error Rate</h3>
          <span class="muted">Click bar to drill down</span>
        </div>
        <div
          id="chart-tool-volume"
          class="analytics-chart-host"
          phx-hook="AnalyticsVegaChart"
          phx-update="ignore"
          data-click-event="chart_select_tool"
          data-spec={@charts.tool_volume}
        >
        </div>
      </div>
    </section>

    <section class="card bg-base-100 border border-base-300 analytics-card">
      <div class="analytics-card-header">
        <h3>Sessions ({length(@sessions)})</h3>
        <div class="analytics-sort-bar">
          <span class="muted">Sort:</span>
          <button
            :for={
              {col, label} <- [
                {"updated_at", "Updated"},
                {"cost", "Cost"},
                {"tokens", "Prompt Tokens"},
                {"p90_ms", "p90 Latency"},
                {"errors", "Errors"}
              ]
            }
            type="button"
            class={[
              "btn btn-xs analytics-sort-btn",
              if(@filters.sort_by == col, do: "btn-primary btn-soft is-active", else: "btn-ghost")
            ]}
            phx-click="sort_sessions"
            phx-value-col={col}
          >
            {label}{if @filters.sort_by == col, do: Format.sort_arrow(@filters.sort_dir), else: ""}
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
            <tr :for={s <- @sessions} data-session-id={s.session_id}>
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

  attr(:model_breakdown, :list, required: true)
  attr(:focused_model_breakdown, :map, default: nil)
  attr(:focus_model, :string, default: nil)
  attr(:charts, :map, required: true)

  def models_tab(assigns) do
    ~H"""
    <section class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
      <div class="analytics-card-header">
        <h3>Model Speed &amp; Latency</h3>
        <span class="muted">p50 (solid) vs p90 (shaded) in seconds</span>
      </div>
      <div
        id="chart-models-tab"
        class="analytics-chart-host"
        phx-hook="AnalyticsVegaChart"
        phx-update="ignore"
        data-click-event="chart_select_model"
        data-spec={@charts.model_speed}
      >
      </div>
    </section>

    <section class="card bg-base-100 border border-base-300 analytics-card">
      <div class="analytics-card-header">
        <h3>Models Breakdown ({length(@model_breakdown)})</h3>
        <span class="muted">Click a row to inspect thinking &amp; context-band drill-down</span>
      </div>
      <div class="analytics-table-wrap">
        <table id="analytics-models-table" class="table table-sm analytics-table">
          <thead>
            <tr>
              <th>Provider</th>
              <th>Model</th>
              <th class="num">Turns</th>
              <th class="num">Cost</th>
              <th class="num">Prompt</th>
              <th class="num">Cache %</th>
              <th class="num">Output</th>
              <th class="num">Reasoning</th>
              <th class="num">p50</th>
              <th class="num">p90</th>
              <th class="num">tok/s</th>
              <th class="num">Errors</th>
              <th class="num">Aborts</th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@model_breakdown == []}>
              <td colspan="13" class="muted">No model turns match the active filters.</td>
            </tr>
            <tr
              :for={m <- @model_breakdown}
              class={["analytics-clickable-row", @focus_model == m.model && "is-focused"]}
              phx-click="focus_model"
              phx-value-model={m.model}
            >
              <td class="mono">{m.provider}</td>
              <td class="mono"><strong>{m.model}</strong></td>
              <td class="num">{m.turns}</td>
              <td class="num">{Format.format_cost(m.cost_usd)}</td>
              <td class="num">{Format.format_tokens(m.prompt_tokens)}</td>
              <td class="num">{Format.format_pct(m.cache_pct)}</td>
              <td class="num">{Format.format_tokens(m.output_tokens)}</td>
              <td class="num">{Format.format_tokens(m.reasoning_tokens)}</td>
              <td class="num">{Format.format_seconds(m.p50_ms)}</td>
              <td class="num">{Format.format_seconds(m.p90_ms)}</td>
              <td class="num">{Format.format_tps(m.median_tps)}</td>
              <td class="num">{m.errors}</td>
              <td class="num">{m.aborted}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <section
      :if={@focus_model && @focused_model_breakdown}
      id="analytics-focused-model"
      class="card bg-base-100 border border-base-300 analytics-card"
    >
      <div class="analytics-card-header">
        <h3>Focused Model Drill-Down: <span class="mono">{@focus_model}</span></h3>
        <button
          type="button"
          class="btn btn-sm"
          phx-click="focus_model"
          phx-value-model={@focus_model}
        >
          Clear focus
        </button>
      </div>

      <div class="analytics-drill-grid">
        <div>
          <h4>By Thinking Level</h4>
          <table class="table table-sm analytics-table">
            <thead>
              <tr>
                <th>Thinking</th>
                <th class="num">Turns</th>
                <th class="num">p50</th>
                <th class="num">p90</th>
                <th class="num">tok/s</th>
                <th class="num">Cost</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @focused_model_breakdown.by_thinking}>
                <td class="mono">{row.thinking}</td>
                <td class="num">{row.turns}</td>
                <td class="num">{Format.format_seconds(row.p50_ms)}</td>
                <td class="num">{Format.format_seconds(row.p90_ms)}</td>
                <td class="num">{Format.format_tps(row.median_tps)}</td>
                <td class="num">{Format.format_cost(row.cost_usd)}</td>
              </tr>
            </tbody>
          </table>
        </div>

        <div>
          <h4>By Context Band × Cache Hit</h4>
          <table class="table table-sm analytics-table">
            <thead>
              <tr>
                <th>Band</th>
                <th>Cache</th>
                <th class="num">Turns</th>
                <th class="num">p50</th>
                <th class="num">p90</th>
                <th class="num">tok/s</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @focused_model_breakdown.by_context_cache}>
                <td class="mono">{row.context_band}</td>
                <td>{if row.cache_hit, do: "Hit", else: "Miss"}</td>
                <td class="num">{row.turns}</td>
                <td class="num">{Format.format_seconds(row.p50_ms)}</td>
                <td class="num">{Format.format_seconds(row.p90_ms)}</td>
                <td class="num">{Format.format_tps(row.median_tps)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </section>
    """
  end

  attr(:tool_breakdown, :list, required: true)
  attr(:focused_tool_row, :map, default: nil)
  attr(:focus_tool, :string, default: nil)
  attr(:filters, :map, required: true)
  attr(:charts, :map, required: true)

  def tools_tab(assigns) do
    ~H"""
    <section class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
      <div class="analytics-card-header">
        <h3>Tool Volume &amp; Reliability</h3>
      </div>
      <div
        id="chart-tools-tab"
        class="analytics-chart-host"
        phx-hook="AnalyticsVegaChart"
        phx-update="ignore"
        data-click-event="chart_select_tool"
        data-spec={@charts.tool_volume}
      >
      </div>
    </section>

    <section class="card bg-base-100 border border-base-300 analytics-card">
      <div class="analytics-card-header">
        <h3>Tools Breakdown ({length(@tool_breakdown)})</h3>
        <span class="muted">Click a tool to inspect slowest &amp; failing sessions</span>
      </div>
      <div class="analytics-table-wrap">
        <table id="analytics-tools-table" class="table table-sm analytics-table">
          <thead>
            <tr>
              <th>Tool</th>
              <th class="num">Calls</th>
              <th class="num">Errors</th>
              <th class="num">Error %</th>
              <th class="num">p50</th>
              <th class="num">p90</th>
              <th class="num">Max</th>
              <th class="num">Total Time</th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@tool_breakdown == []}>
              <td colspan="8" class="muted">No tool calls match the active filters.</td>
            </tr>
            <tr
              :for={t <- @tool_breakdown}
              class={["analytics-clickable-row", @focus_tool == t.name && "is-focused"]}
              phx-click="focus_tool"
              phx-value-tool={t.name}
            >
              <td class="mono"><strong>{t.name}</strong></td>
              <td class="num">{t.count}</td>
              <td class="num">{t.errors}</td>
              <td class="num">{Format.format_pct(t.error_pct)}</td>
              <td class="num">{Format.format_ms(t.p50_ms)}</td>
              <td class="num">{Format.format_ms(t.p90_ms)}</td>
              <td class="num">{Format.format_ms(t.max_ms)}</td>
              <td class="num">{Format.format_ms(t.total_ms)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <section
      :if={@focused_tool_row}
      id="analytics-focused-tool"
      class="card bg-base-100 border border-base-300 analytics-card"
    >
      <div class="analytics-card-header">
        <h3>Focused Tool Drill-Down: <span class="mono">{@focused_tool_row.name}</span></h3>
        <button
          type="button"
          class="btn btn-sm"
          phx-click="focus_tool"
          phx-value-tool={@focused_tool_row.name}
        >
          Clear focus
        </button>
      </div>

      <div class="analytics-drill-grid">
        <div>
          <h4>Top Failing Sessions</h4>
          <table class="table table-sm analytics-table">
            <thead>
              <tr>
                <th>Session</th>
                <th class="num">Errors</th>
                <th class="num">Calls</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@focused_tool_row.top_failing_sessions == []}>
                <td colspan="4" class="muted">Zero tool errors recorded.</td>
              </tr>
              <tr :for={s <- @focused_tool_row.top_failing_sessions}>
                <td class="mono">{s.title || s.session_id}</td>
                <td class="num">{s.errors}</td>
                <td class="num">{s.count}</td>
                <td>
                  <.link
                    patch={Format.path_with_filters("/ext/analytics/sessions/#{s.session_id}", @filters)}
                    class="btn btn-sm"
                  >
                    Inspect
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div>
          <h4>Slowest Sessions</h4>
          <table class="table table-sm analytics-table">
            <thead>
              <tr>
                <th>Session</th>
                <th class="num">Max</th>
                <th class="num">Total</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@focused_tool_row.top_slow_sessions == []}>
                <td colspan="4" class="muted">No duration timings recorded.</td>
              </tr>
              <tr :for={s <- @focused_tool_row.top_slow_sessions}>
                <td class="mono">{s.title || s.session_id}</td>
                <td class="num">{Format.format_ms(s.max_ms)}</td>
                <td class="num">{Format.format_ms(s.total_ms)}</td>
                <td>
                  <.link
                    patch={Format.path_with_filters("/ext/analytics/sessions/#{s.session_id}", @filters)}
                    class="btn btn-sm"
                  >
                    Inspect
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </section>
    """
  end

  attr(:workspace_breakdown, :list, required: true)
  attr(:sessions, :list, required: true)
  attr(:filters, :map, required: true)

  def workspaces_tab(assigns) do
    ~H"""
    <section class="card bg-base-100 border border-base-300 analytics-card">
      <div class="analytics-card-header">
        <h3>Workspaces Breakdown ({length(@workspace_breakdown)})</h3>
        <span class="muted">Click a workspace to drill down or filter Overview</span>
      </div>
      <div class="analytics-table-wrap">
        <table id="analytics-workspaces-table" class="table table-sm analytics-table">
          <thead>
            <tr>
              <th>Workspace cwd</th>
              <th class="num">Sessions</th>
              <th class="num">Turns</th>
              <th class="num">Cost</th>
              <th class="num">Prompt Tokens</th>
              <th class="num">Cache %</th>
              <th class="num">Errors</th>
              <th>Last Active</th>
              <th>Action</th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@workspace_breakdown == []}>
              <td colspan="9" class="muted">No workspaces match the active filters.</td>
            </tr>
            <tr
              :for={w <- @workspace_breakdown}
              class={["analytics-clickable-row", @filters.cwd == w.cwd && "is-focused"]}
            >
              <td class="mono">
                <button
                  :if={w.cwd != ""}
                  type="button"
                  class="analytics-link-btn mono"
                  phx-click="drill_workspace"
                  phx-value-cwd={w.cwd}
                >
                  {w.cwd}
                </button>
                <span :if={w.cwd == ""} class="muted">(unspecified)</span>
              </td>
              <td class="num">{w.sessions}</td>
              <td class="num">{w.turns}</td>
              <td class="num">{Format.format_cost(w.cost_usd)}</td>
              <td class="num">{Format.format_tokens(w.prompt_tokens)}</td>
              <td class="num">{Format.format_pct(Format.workspace_cache_pct(w))}</td>
              <td class="num">{w.errors}</td>
              <td class="mono muted">{Format.format_day(Map.get(w, :last_active_at))}</td>
              <td>
                <button
                  :if={w.cwd != ""}
                  type="button"
                  class="btn btn-sm"
                  phx-click="filter_cwd"
                  phx-value-cwd={w.cwd}
                >
                  Filter
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <section
      :if={@filters.cwd}
      id="analytics-focused-workspace"
      class="card bg-base-100 border border-base-300 analytics-card"
    >
      <div class="analytics-card-header">
        <h3>Workspace Sessions: <span class="mono">{@filters.cwd}</span></h3>
        <.link patch={Format.path_with_filters("/ext/analytics", @filters)} class="btn btn-sm">
          View in Overview
        </.link>
      </div>
      <div class="analytics-table-wrap">
        <table class="table table-sm analytics-table">
          <thead>
            <tr>
              <th>Session</th>
              <th>Source</th>
              <th class="num">Turns</th>
              <th class="num">Cost</th>
              <th class="num">Errors</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={s <- @sessions}>
              <td class="mono">{s.title || s.session_id}</td>
              <td>
                <span class={["badge", Format.source_badge_class(s.source_kind)]}>
                  {Format.source_label(s.source_kind)}
                </span>
              </td>
              <td class="num">{s.turn_count}</td>
              <td class="num">{Format.format_cost(s.cost_usd)}</td>
              <td class="num">{s.total_errors}</td>
              <td>
                <.link
                  patch={Format.path_with_filters("/ext/analytics/sessions/#{s.session_id}", @filters)}
                  class="btn btn-sm"
                >
                  Inspect
                </.link>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  attr(:session_detail, :map, default: nil)
  attr(:session_error, :string, default: nil)
  attr(:filters, :map, required: true)
  attr(:charts, :map, required: true)

  def session_detail_tab(assigns) do
    ~H"""
    <section :if={@session_error} class="card bg-base-100 border border-base-300 analytics-card">
      <h3>Session unavailable</h3>
      <p class="muted">Could not inspect session: {@session_error}</p>
      <.link patch={Format.path_with_filters("/ext/analytics", @filters)} class="btn btn-sm">
        ← Back to Overview
      </.link>
    </section>

    <section :if={@session_detail} id="analytics-session-detail" class="analytics-detail-stack">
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
            :if={@session_detail.session.parent_session_id}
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
        <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
          <div class="analytics-kpi-label">Turns</div>
          <div class="analytics-kpi-value">{@session_detail.session.totals.turn_count}</div>
          <div class="analytics-kpi-sub">
            {@session_detail.session.totals.completed_turns} ok ·
            {@session_detail.session.totals.error_turns} err ·
            {@session_detail.session.totals.aborted_turns} abort
          </div>
        </div>

        <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
          <div class="analytics-kpi-label">Cost</div>
          <div class="analytics-kpi-value">
            {Format.format_cost(@session_detail.session.totals.cost_usd)}
          </div>
          <div class="analytics-kpi-sub">
            {Format.format_tokens(@session_detail.session.totals.prompt_tokens)} prompt ·
            {Format.format_tokens(@session_detail.session.totals.output_tokens)} out
          </div>
        </div>

        <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
          <div class="analytics-kpi-label">Tools</div>
          <div class="analytics-kpi-value">{@session_detail.session.totals.tool_calls}</div>
          <div class="analytics-kpi-sub">
            {@session_detail.session.totals.tool_errors} errors ·
            {Format.format_ms(@session_detail.session.totals.tool_duration_ms)} total
          </div>
        </div>

        <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
          <div class="analytics-kpi-label">Restarts</div>
          <div class="analytics-kpi-value">{@session_detail.session.totals.restarts}</div>
          <div class="analytics-kpi-sub">
            {Format.format_ms(@session_detail.session.totals.wasted_ms)} wasted on errors/aborts
          </div>
        </div>
      </section>

      <section class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
        <div class="analytics-card-header">
          <h3>Per-Turn Token &amp; Latency Waterfall</h3>
        </div>
        <div
          id="chart-session-waterfall"
          class="analytics-chart-host"
          phx-hook="AnalyticsVegaChart"
          phx-update="ignore"
          data-spec={@charts.session_waterfall}
        >
        </div>
      </section>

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
              <tr :for={ev <- @session_detail.events}>
                <td class="mono">#{ev.entry_id || "—"}</td>
                <td>
                  <span class={["badge", Format.event_badge_class(ev.kind, ev)]}>{ev.kind}</span>
                </td>
                <td class="mono">
                  <%= case ev.kind do %>
                    <% "assistant" -> %>
                      {ev.provider}:{ev.model}
                    <% "tool_result" -> %>
                      {ev.name}
                    <% _ -> %>
                      <span class="muted">{Map.get(ev, :preview, "")}</span>
                  <% end %>
                </td>
                <td class="mono">{if ev.kind == "assistant", do: ev.thinking, else: "—"}</td>
                <td class="num mono">
                  <%= if ev.kind == "assistant" do %>
                    {Format.format_tokens(ev.prompt_tokens)} / {Format.format_tokens(
                      ev.cache_read_tokens
                    )} / {Format.format_tokens(ev.output_tokens)}
                  <% else %>
                    —
                  <% end %>
                </td>
                <td class="num">
                  {if ev.kind == "assistant", do: Format.format_cost(ev.cost_usd), else: "—"}
                </td>
                <td class="num">
                  {if ev.kind in ["assistant", "tool_result"],
                    do: Format.format_ms(Map.get(ev, :duration_ms)),
                    else: "—"}
                </td>
                <td class="num">
                  {if ev.kind == "assistant", do: Format.format_tps(ev.tps), else: "—"}
                </td>
                <td>
                  <%= case ev.kind do %>
                    <% "assistant" -> %>
                      <span class={["badge", Format.outcome_badge_class(ev.outcome)]}>
                        {ev.finish_reason}
                      </span>
                    <% "tool_result" -> %>
                      <span
                        class={["badge", if(ev.is_error, do: "badge-danger", else: "badge-active")]}
                      >
                        {if ev.is_error, do: ev.diagnostic || "error", else: "ok"}
                      </span>
                    <% _ -> %>
                      <span class="muted">—</span>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>
    </section>
    """
  end
end
