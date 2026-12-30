defmodule Extensions.Analytics.Live.Components do
  @moduledoc """
  Shared stateless UI primitives (filter bar, KPI cards, and Vega-Lite chart
  cards) for `Extensions.Analytics.Live` and its tab views.
  """

  use Phoenix.Component

  alias Extensions.Analytics.Live.Format

  @window_options ~w(24h 7d 30d 90d all)

  @source_options [
    {"all", "All sources"},
    {"native", "Native (all)"},
    {"native_active", "Native active"},
    {"native_archived", "Native archived"},
    {"imported_archive", "Imported archive"}
  ]

  @hierarchy_options [
    {"all", "All sessions"},
    {"roots_only", "Root sessions"},
    {"subsessions_only", "Subsessions"}
  ]

  @cache_options [
    {"all", "All cache"},
    {"hit", "Cache hit"},
    {"miss", "Cache miss"}
  ]

  @doc """
  Renders the time-window pill selector and filter dropdown bar.
  """
  attr(:filters, :map, required: true)
  attr(:filter_form, Phoenix.HTML.Form, required: true)
  attr(:filter_options, :map, required: true)
  attr(:filters_active?, :boolean, required: true)

  def filter_bar(assigns) do
    assigns =
      assign(assigns,
        window_options: @window_options,
        source_options: @source_options,
        hierarchy_options: @hierarchy_options,
        provider_options: [
          {"all", "All providers"} | pair_options(assigns.filter_options.providers)
        ],
        model_options: [{"all", "All models"} | pair_options(assigns.filter_options.models)],
        workspace_options: [
          {"all", "All workspaces"} | pair_options(assigns.filter_options.workspaces)
        ],
        cache_options: @cache_options
      )

    ~H"""
    <section class="card bg-base-100 border border-base-300 analytics-card analytics-filters-card">
      <div class="analytics-window-pills" role="group" aria-label="Time window">
        <button
          :for={win <- @window_options}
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

      <.form
        for={@filter_form}
        id="analytics-filter-form"
        class="analytics-filter-form"
        phx-change="filter_change"
      >
        <.filter_select
          id="analytics-filter-source"
          label="Source"
          field={@filter_form[:source]}
          options={@source_options}
        />
        <.filter_select
          id="analytics-filter-subsessions"
          label="Hierarchy"
          field={@filter_form[:subsessions]}
          options={@hierarchy_options}
        />
        <.filter_select
          id="analytics-filter-provider"
          label="Provider"
          field={@filter_form[:provider]}
          options={@provider_options}
        />
        <.filter_select
          id="analytics-filter-model"
          label="Model"
          field={@filter_form[:model]}
          options={@model_options}
        />
        <.filter_select
          id="analytics-filter-cwd"
          label="Workspace"
          field={@filter_form[:cwd]}
          options={@workspace_options}
        />
        <.filter_select
          id="analytics-filter-cache"
          label="Cache"
          field={@filter_form[:cache]}
          options={@cache_options}
        />

        <button
          :if={@filters_active?}
          id="analytics-reset-filters-btn"
          type="button"
          class="btn btn-sm"
          phx-click="reset_filters"
        >
          Reset
        </button>
      </.form>
    </section>
    """
  end

  @doc """
  Renders a single KPI summary card with label, primary metric value, and subtitle.
  """
  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  slot(:inner_block, required: true)

  def kpi_card(assigns) do
    ~H"""
    <div class="card bg-base-100 border border-base-300 analytics-card analytics-kpi">
      <div class="analytics-kpi-label">{@label}</div>
      <div class="analytics-kpi-value">{@value}</div>
      <div class="analytics-kpi-sub">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  @doc """
  Renders a Vega-Lite chart host card backed by the `AnalyticsVegaChart` LiveView hook.
  """
  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:subtitle, :string, default: nil)
  attr(:spec, :string, required: true)
  attr(:click_event, :string, default: nil)

  def chart_card(assigns) do
    ~H"""
    <div class="card bg-base-100 border border-base-300 analytics-card analytics-chart-card">
      <div class="analytics-card-header">
        <h3>{@title}</h3>
        <span :if={@subtitle} class="muted">{@subtitle}</span>
      </div>
      <div
        id={@id}
        class="analytics-chart-host"
        phx-hook="AnalyticsVegaChart"
        phx-update="ignore"
        data-click-event={@click_event}
        data-spec={@spec}
      >
      </div>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:field, Phoenix.HTML.FormField, required: true)
  attr(:options, :list, required: true)

  defp filter_select(assigns) do
    ~H"""
    <label for={@id} class="analytics-filter-field">
      <span>{@label}</span>
      <select id={@id} name={@field.name} class="select select-sm analytics-select">
        <option
          :for={{val, opt_label} <- @options}
          value={val}
          selected={@field.value == val}
        >
          {opt_label}
        </option>
      </select>
    </label>
    """
  end

  defp pair_options(values) when is_list(values) do
    Enum.map(values, &{&1, &1})
  end
end
