defmodule Extensions.Analytics.Live.WorkspacesTab do
  @moduledoc """
  Stateless Phoenix component rendering the Workspaces tab (per-cwd cost,
  cache, and error breakdown plus focused workspace sessions table) for
  `Extensions.Analytics.Live`.
  """

  use Phoenix.Component

  alias Extensions.Analytics.Live.Format

  @doc """
  Renders the Workspaces analytics tab.
  """
  attr(:workspace_breakdown, :list, required: true)
  attr(:sessions, :list, required: true)
  attr(:filters, :map, required: true)

  def render(assigns) do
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
              class={["analytics-clickable-row", if(@filters.cwd == w.cwd, do: "is-focused")]}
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
              <td class="mono muted">{Format.format_day(w.last_active_at)}</td>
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
      :if={not is_nil(@filters.cwd)}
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
end
