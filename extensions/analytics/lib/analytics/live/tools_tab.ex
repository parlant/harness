defmodule Extensions.Analytics.Live.ToolsTab do
  @moduledoc """
  Stateless Phoenix component rendering the Tools tab (volume/reliability chart,
  per-tool latency/error breakdown table, and failing/slowest session drill-down)
  for `Extensions.Analytics.Live`.
  """

  use Phoenix.Component

  alias Extensions.Analytics.Live.{Components, Format}

  @doc """
  Renders the Tools analytics tab.
  """
  attr(:tool_breakdown, :list, required: true)
  attr(:focused_tool_row, :map, default: nil)
  attr(:focus_tool, :string, default: nil)
  attr(:filters, :map, required: true)
  attr(:charts, :map, required: true)

  def render(assigns) do
    ~H"""
    <Components.chart_card
      id="chart-tools-tab"
      title="Tool Volume & Reliability"
      click_event="chart_select_tool"
      spec={Map.get(@charts, :tool_volume, "")}
    />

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
              class={["analytics-clickable-row", if(@focus_tool == t.name, do: "is-focused")]}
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
      :if={not is_nil(@focused_tool_row)}
      id="analytics-focused-tool"
      class="card bg-base-100 border border-base-300 analytics-card"
    >
      <div class="analytics-card-header">
        <h3>Focused Tool Drill-Down: <span class="mono">{@focused_tool_row.name}</span></h3>
        <button
          id="analytics-clear-focus-tool-btn"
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
                    patch={
                      Format.path_with_filters("/ext/analytics/sessions/#{s.session_id}", @filters)
                    }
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
                    patch={
                      Format.path_with_filters("/ext/analytics/sessions/#{s.session_id}", @filters)
                    }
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
end
