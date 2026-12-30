defmodule Extensions.Analytics.Live.ModelsTab do
  @moduledoc """
  Stateless Phoenix component rendering the Models tab (speed/latency chart,
  provider/model breakdown table, and thinking/context-band drill-down) for
  `Extensions.Analytics.Live`.
  """

  use Phoenix.Component

  alias Extensions.Analytics.Live.{Components, Format}

  @doc """
  Renders the Models analytics tab.
  """
  attr(:model_breakdown, :list, required: true)
  attr(:focused_model_breakdown, :map, default: nil)
  attr(:focus_model, :string, default: nil)
  attr(:charts, :map, required: true)

  def render(assigns) do
    ~H"""
    <Components.chart_card
      id="chart-models-tab"
      title="Model Speed & Latency"
      subtitle="p50 (solid) vs p90 (shaded) in seconds"
      click_event="chart_select_model"
      spec={Map.get(@charts, :model_speed, "")}
    />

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
              class={["analytics-clickable-row", if(@focus_model == m.model, do: "is-focused")]}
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
      :if={not is_nil(@focus_model) and not is_nil(@focused_model_breakdown)}
      id="analytics-focused-model"
      class="card bg-base-100 border border-base-300 analytics-card"
    >
      <div class="analytics-card-header">
        <h3>Focused Model Drill-Down: <span class="mono">{@focus_model}</span></h3>
        <button
          id="analytics-clear-focus-model-btn"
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
                <td>{if(row.cache_hit, do: "Hit", else: "Miss")}</td>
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
end
