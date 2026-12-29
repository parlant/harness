defmodule Extensions.Analytics.Live do
  @moduledoc """
  Full Analytics LiveView page for `Extensions.Analytics`, supporting
  Overview, Models, Tools, Workspaces, and Session Waterfall drill-downs.
  """

  @behaviour HWeb.Extension.Page

  use Phoenix.Component

  import Phoenix.LiveView, only: [push_patch: 2]

  alias Extensions.Analytics.{Charts, Query, Store}
  alias Extensions.Analytics.Live.{Components, Format}

  @impl HWeb.Extension.Page
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       daemon_opts: HWeb.Backend.InVM.daemon_opts(),
       tab: :overview,
       session_id: nil,
       filters: Query.default_filters(),
       query_result: nil,
       index_stats: %{status: :offline, total: 0, cached: 0, dirty: 0, errors: 0},
       indexed_count: 0,
       focus_model: nil,
       focus_tool: nil,
       focused_tool_row: nil,
       session_detail: nil,
       session_error: nil,
       charts: %{}
     )}
  end

  @impl HWeb.Extension.Page
  def handle_params(params, _uri, socket) do
    {tab, session_id} = resolve_route(Map.get(params, "subpath", []))

    socket =
      socket
      |> assign(
        tab: tab,
        session_id: session_id,
        filters: Query.normalize_filters(params),
        focus_model: non_empty(params["focus_model"]),
        focus_tool: non_empty(params["focus_tool"])
      )
      |> reload_analytics()

    {:noreply, socket}
  end

  @impl HWeb.Extension.Page
  def handle_event("refresh_index", _params, socket) do
    server = Keyword.get(socket.assigns.daemon_opts, :analytics_store, Store)
    _ = Store.sync_now(server)
    {:noreply, reload_analytics(socket)}
  end

  def handle_event("filter_change", params, socket) do
    next_filters =
      socket.assigns.filters
      |> Format.merge_filter_params(params)
      |> Query.normalize_filters()

    {:noreply,
     push_patch(socket,
       to:
         Format.path_with_filters(
           Format.current_base_path(socket.assigns),
           next_filters,
           Format.extra_params(socket.assigns)
         )
     )}
  end

  def handle_event("set_window", %{"window" => window}, socket) do
    next_filters = Query.normalize_filters(Map.put(socket.assigns.filters, :window, window))

    {:noreply,
     push_patch(socket,
       to:
         Format.path_with_filters(
           Format.current_base_path(socket.assigns),
           next_filters,
           Format.extra_params(socket.assigns)
         )
     )}
  end

  def handle_event("reset_filters", _params, socket) do
    {:noreply, push_patch(socket, to: Format.current_base_path(socket.assigns))}
  end

  def handle_event("sort_sessions", %{"col" => col}, socket) do
    cur = socket.assigns.filters

    next_dir =
      if cur.sort_by == col do
        if cur.sort_dir == "desc", do: "asc", else: "desc"
      else
        "desc"
      end

    next_filters = Query.normalize_filters(%{cur | sort_by: col, sort_dir: next_dir})

    {:noreply,
     push_patch(socket,
       to:
         Format.path_with_filters(
           Format.current_base_path(socket.assigns),
           next_filters,
           Format.extra_params(socket.assigns)
         )
     )}
  end

  def handle_event("filter_cwd", %{"cwd" => cwd}, socket) do
    next_filters = Query.normalize_filters(Map.put(socket.assigns.filters, :cwd, cwd))
    {:noreply, push_patch(socket, to: Format.path_with_filters("/ext/analytics", next_filters))}
  end

  def handle_event("drill_workspace", %{"cwd" => cwd}, socket) do
    next_filters = Query.normalize_filters(Map.put(socket.assigns.filters, :cwd, cwd))

    {:noreply,
     push_patch(socket, to: Format.path_with_filters("/ext/analytics/workspaces", next_filters))}
  end

  def handle_event("focus_model", %{"model" => model}, socket) do
    next = if socket.assigns.focus_model == model, do: nil, else: model
    extra = if next, do: %{"focus_model" => next}, else: %{}

    {:noreply,
     push_patch(socket,
       to: Format.path_with_filters("/ext/analytics/models", socket.assigns.filters, extra)
     )}
  end

  def handle_event("chart_select_model", %{"datum" => %{"model" => model}}, socket)
      when is_binary(model) do
    {:noreply,
     push_patch(socket,
       to:
         Format.path_with_filters("/ext/analytics/models", socket.assigns.filters, %{
           "focus_model" => model
         })
     )}
  end

  def handle_event("chart_select_model", _params, socket), do: {:noreply, socket}

  def handle_event("focus_tool", %{"tool" => tool}, socket) do
    next = if socket.assigns.focus_tool == tool, do: nil, else: tool
    extra = if next, do: %{"focus_tool" => next}, else: %{}

    {:noreply,
     push_patch(socket,
       to: Format.path_with_filters("/ext/analytics/tools", socket.assigns.filters, extra)
     )}
  end

  def handle_event("chart_select_tool", %{"datum" => %{"name" => tool}}, socket)
      when is_binary(tool) do
    {:noreply,
     push_patch(socket,
       to:
         Format.path_with_filters("/ext/analytics/tools", socket.assigns.filters, %{
           "focus_tool" => tool
         })
     )}
  end

  def handle_event("chart_select_tool", _params, socket), do: {:noreply, socket}

  @impl HWeb.Extension.Page
  def render(assigns) do
    ~H"""
    <HWeb.Extension.shell title="Analytics" section={@ext_section}>
      <:actions>
        <span id="analytics-index-badge" class="badge">
          Indexed {@indexed_count} sessions
        </span>
        <button
          id="analytics-refresh-btn"
          type="button"
          class="btn btn-sm"
          phx-click="refresh_index"
        >
          Refresh
        </button>
      </:actions>

      <div class="analytics-page">
        <nav class="analytics-tabs tabs tabs-border" aria-label="Analytics sections">
          <.link
            id="analytics-tab-overview"
            patch={Format.path_with_filters("/ext/analytics", @filters)}
            class={["analytics-tab tab", @tab == :overview && "is-active tab-active"]}
          >
            Overview
          </.link>
          <.link
            id="analytics-tab-models"
            patch={Format.path_with_filters("/ext/analytics/models", @filters)}
            class={["analytics-tab tab", @tab == :models && "is-active tab-active"]}
          >
            Models
          </.link>
          <.link
            id="analytics-tab-tools"
            patch={Format.path_with_filters("/ext/analytics/tools", @filters)}
            class={["analytics-tab tab", @tab == :tools && "is-active tab-active"]}
          >
            Tools
          </.link>
          <.link
            id="analytics-tab-workspaces"
            patch={Format.path_with_filters("/ext/analytics/workspaces", @filters)}
            class={["analytics-tab tab", @tab == :workspaces && "is-active tab-active"]}
          >
            Workspaces
          </.link>
          <.link
            :if={@tab == :session_detail and not is_nil(@session_detail)}
            id="analytics-tab-session"
            patch={
              Format.path_with_filters(
                "/ext/analytics/sessions/#{@session_detail.session.session_id}",
                @filters
              )
            }
            class="analytics-tab tab is-active tab-active"
          >
            Session #{Format.short_id(@session_detail.session.session_id)}
          </.link>
        </nav>

        <Components.filter_bar
          :if={@tab != :session_detail}
          filters={@filters}
          filter_options={@query_result.filter_options}
        />

        <%= case @tab do %>
          <% :overview -> %>
            <Components.overview_tab
              kpis={@query_result.kpis}
              sessions={@query_result.sessions}
              filters={@filters}
              charts={@charts}
            />
          <% :models -> %>
            <Components.models_tab
              model_breakdown={@query_result.model_breakdown}
              focused_model_breakdown={@query_result.focused_model_breakdown}
              focus_model={@focus_model}
              charts={@charts}
            />
          <% :tools -> %>
            <Components.tools_tab
              tool_breakdown={@query_result.tool_breakdown}
              focused_tool_row={@focused_tool_row}
              focus_tool={@focus_tool}
              filters={@filters}
              charts={@charts}
            />
          <% :workspaces -> %>
            <Components.workspaces_tab
              workspace_breakdown={@query_result.workspace_breakdown}
              sessions={@query_result.sessions}
              filters={@filters}
            />
          <% :session_detail -> %>
            <Components.session_detail_tab
              session_detail={@session_detail}
              session_error={@session_error}
              filters={@filters}
              charts={@charts}
            />
        <% end %>
      </div>
    </HWeb.Extension.shell>
    """
  end

  defp resolve_route([]), do: {:overview, nil}
  defp resolve_route(["models"]), do: {:models, nil}
  defp resolve_route(["tools"]), do: {:tools, nil}
  defp resolve_route(["workspaces"]), do: {:workspaces, nil}

  defp resolve_route(["sessions", session_id]) when is_binary(session_id) and session_id != "",
    do: {:session_detail, session_id}

  defp resolve_route(_), do: {:overview, nil}

  defp reload_analytics(socket) do
    %{
      daemon_opts: daemon_opts,
      tab: tab,
      session_id: session_id,
      filters: filters,
      focus_model: focus_model,
      focus_tool: focus_tool
    } = socket.assigns

    server = Keyword.get(daemon_opts, :analytics_store, Store)
    query_opts = query_opts_for(daemon_opts)

    effective_filters =
      if tab == :models and not is_nil(focus_model),
        do: Map.put(filters, :model, focus_model),
        else: filters

    query_result = Store.query(effective_filters, query_opts)
    index_stats = Store.stats(server)

    focused_tool_row =
      if is_binary(focus_tool) do
        Enum.find(query_result.tool_breakdown, &(&1.name == focus_tool))
      end

    {session_detail, session_error} =
      if tab == :session_detail and is_binary(session_id) do
        case Store.inspect_session(session_id, query_opts) do
          {:ok, detail} -> {detail, nil}
          {:error, reason} -> {nil, inspect(reason)}
        end
      else
        {nil, nil}
      end

    assign(socket,
      query_result: query_result,
      index_stats: index_stats,
      indexed_count: Format.indexed_session_count(index_stats, query_result),
      focused_tool_row: focused_tool_row,
      session_detail: session_detail,
      session_error: session_error,
      charts: build_charts(tab, query_result, session_detail)
    )
  end

  defp query_opts_for(daemon_opts) do
    base = [
      data_dir: Keyword.get(daemon_opts, :data_dir),
      catalog_table: Keyword.get(daemon_opts, :catalog_table, :h_catalog)
    ]

    case Keyword.get(daemon_opts, :analytics_store) do
      nil -> base
      server -> Keyword.put(base, :server, server)
    end
  end

  defp build_charts(:overview, res, _detail) do
    %{
      daily_spend: res.daily_series |> Charts.daily_spend_and_tokens() |> Jason.encode!(),
      model_speed: res.model_breakdown |> Charts.model_speed_and_latency() |> Jason.encode!(),
      context_band:
        res.context_band_breakdown |> Charts.context_band_latency() |> Jason.encode!(),
      tool_volume: res.tool_breakdown |> Charts.tool_volume_and_latency() |> Jason.encode!()
    }
  end

  defp build_charts(:models, res, _detail) do
    %{model_speed: res.model_breakdown |> Charts.model_speed_and_latency() |> Jason.encode!()}
  end

  defp build_charts(:tools, res, _detail) do
    %{tool_volume: res.tool_breakdown |> Charts.tool_volume_and_latency() |> Jason.encode!()}
  end

  defp build_charts(:session_detail, _res, %{events: events}) do
    %{session_waterfall: events |> Charts.session_turn_waterfall() |> Jason.encode!()}
  end

  defp build_charts(_, _res, _detail), do: %{}

  defp non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil
end
