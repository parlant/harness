defmodule Extensions.Analytics.Live do
  @moduledoc """
  Full Analytics LiveView page for `Extensions.Analytics`, supporting
  Overview, Models, Tools, Workspaces, and Session Waterfall drill-downs.
  """

  @behaviour HWeb.Extension.Page

  use Phoenix.Component

  import Phoenix.LiveView, only: [push_patch: 2]

  alias Extensions.Analytics.{Charts, Query, Store}

  alias Extensions.Analytics.Live.{
    Components,
    Format,
    ModelsTab,
    OverviewTab,
    SessionDetailTab,
    ToolsTab,
    WorkspacesTab
  }

  @impl HWeb.Extension.Page
  def mount(_params, _session, socket) do
    filters = Query.default_filters()

    {:ok,
     assign(socket,
       daemon_opts: HWeb.Backend.InVM.daemon_opts(),
       tab: :overview,
       session_id: nil,
       filters: filters,
       filter_form: to_form(stringify_filters(filters)),
       filters_active?: false,
       tab_paths: build_tab_paths(filters, nil),
       query_result: Query.run([], filters),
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

  @impl HWeb.Extension.Page
  def handle_event("filter_change", params, socket) do
    next_filters =
      socket.assigns.filters
      |> Format.merge_filter_params(params)
      |> Query.normalize_filters()

    {:noreply, patch_current_tab(socket, next_filters)}
  end

  @impl HWeb.Extension.Page
  def handle_event("set_window", %{"window" => window}, socket) do
    next_filters = Query.normalize_filters(Map.put(socket.assigns.filters, :window, window))
    {:noreply, patch_current_tab(socket, next_filters)}
  end

  @impl HWeb.Extension.Page
  def handle_event("reset_filters", _params, socket) do
    %{tab: tab, session_id: session_id, session_detail: session_detail} = socket.assigns
    sid = resolved_session_id(session_id, session_detail)
    {:noreply, push_patch(socket, to: Format.current_base_path(tab, sid))}
  end

  @impl HWeb.Extension.Page
  def handle_event("sort_sessions", %{"col" => col}, socket) do
    cur = socket.assigns.filters
    next_dir = next_sort_dir(cur.sort_by, col, cur.sort_dir)
    next_filters = Query.normalize_filters(%{cur | sort_by: col, sort_dir: next_dir})
    {:noreply, patch_current_tab(socket, next_filters)}
  end

  @impl HWeb.Extension.Page
  def handle_event("filter_cwd", %{"cwd" => cwd}, socket) do
    next_filters = Query.normalize_filters(Map.put(socket.assigns.filters, :cwd, cwd))
    {:noreply, push_patch(socket, to: Format.path_with_filters("/ext/analytics", next_filters))}
  end

  @impl HWeb.Extension.Page
  def handle_event("drill_workspace", %{"cwd" => cwd}, socket) do
    next_filters = Query.normalize_filters(Map.put(socket.assigns.filters, :cwd, cwd))

    {:noreply,
     push_patch(socket, to: Format.path_with_filters("/ext/analytics/workspaces", next_filters))}
  end

  @impl HWeb.Extension.Page
  def handle_event("focus_model", %{"model" => model}, socket) do
    next = if(socket.assigns.focus_model == model, do: nil, else: model)
    extra = Format.extra_params(:models, next, nil)

    {:noreply,
     push_patch(socket,
       to: Format.path_with_filters("/ext/analytics/models", socket.assigns.filters, extra)
     )}
  end

  @impl HWeb.Extension.Page
  def handle_event("chart_select_model", %{"datum" => %{"model" => model}}, socket)
      when is_binary(model) do
    extra = Format.extra_params(:models, model, nil)

    {:noreply,
     push_patch(socket,
       to: Format.path_with_filters("/ext/analytics/models", socket.assigns.filters, extra)
     )}
  end

  @impl HWeb.Extension.Page
  def handle_event("chart_select_model", _params, socket), do: {:noreply, socket}

  @impl HWeb.Extension.Page
  def handle_event("focus_tool", %{"tool" => tool}, socket) do
    next = if(socket.assigns.focus_tool == tool, do: nil, else: tool)
    extra = Format.extra_params(:tools, nil, next)

    {:noreply,
     push_patch(socket,
       to: Format.path_with_filters("/ext/analytics/tools", socket.assigns.filters, extra)
     )}
  end

  @impl HWeb.Extension.Page
  def handle_event("chart_select_tool", %{"datum" => %{"name" => tool}}, socket)
      when is_binary(tool) do
    extra = Format.extra_params(:tools, nil, tool)

    {:noreply,
     push_patch(socket,
       to: Format.path_with_filters("/ext/analytics/tools", socket.assigns.filters, extra)
     )}
  end

  @impl HWeb.Extension.Page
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
            patch={@tab_paths.overview}
            class={["analytics-tab tab", if(@tab == :overview, do: "is-active tab-active")]}
          >
            Overview
          </.link>
          <.link
            id="analytics-tab-models"
            patch={@tab_paths.models}
            class={["analytics-tab tab", if(@tab == :models, do: "is-active tab-active")]}
          >
            Models
          </.link>
          <.link
            id="analytics-tab-tools"
            patch={@tab_paths.tools}
            class={["analytics-tab tab", if(@tab == :tools, do: "is-active tab-active")]}
          >
            Tools
          </.link>
          <.link
            id="analytics-tab-workspaces"
            patch={@tab_paths.workspaces}
            class={["analytics-tab tab", if(@tab == :workspaces, do: "is-active tab-active")]}
          >
            Workspaces
          </.link>
          <.link
            :if={@tab == :session_detail and not is_nil(@session_detail)}
            id="analytics-tab-session"
            patch={@tab_paths.session_detail}
            class="analytics-tab tab is-active tab-active"
          >
            Session #{Format.short_id(@session_detail.session.session_id)}
          </.link>
        </nav>

        <Components.filter_bar
          :if={@tab != :session_detail}
          filters={@filters}
          filter_form={@filter_form}
          filter_options={@query_result.filter_options}
          filters_active?={@filters_active?}
        />

        <%= case @tab do %>
          <% :overview -> %>
            <OverviewTab.render
              kpis={@query_result.kpis}
              sessions={@query_result.sessions}
              filters={@filters}
              charts={@charts}
            />
          <% :models -> %>
            <ModelsTab.render
              model_breakdown={@query_result.model_breakdown}
              focused_model_breakdown={@query_result.focused_model_breakdown}
              focus_model={@focus_model}
              charts={@charts}
            />
          <% :tools -> %>
            <ToolsTab.render
              tool_breakdown={@query_result.tool_breakdown}
              focused_tool_row={@focused_tool_row}
              focus_tool={@focus_tool}
              filters={@filters}
              charts={@charts}
            />
          <% :workspaces -> %>
            <WorkspacesTab.render
              workspace_breakdown={@query_result.workspace_breakdown}
              sessions={@query_result.sessions}
              filters={@filters}
            />
          <% :session_detail -> %>
            <SessionDetailTab.render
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

  defp next_sort_dir(col, col, "desc"), do: "asc"
  defp next_sort_dir(_current_col, _next_col, _current_dir), do: "desc"

  defp patch_current_tab(socket, next_filters) do
    %{
      tab: tab,
      session_id: session_id,
      session_detail: session_detail,
      focus_model: focus_model,
      focus_tool: focus_tool
    } = socket.assigns

    base_path = Format.current_base_path(tab, resolved_session_id(session_id, session_detail))
    extra = Format.extra_params(tab, focus_model, focus_tool)
    push_patch(socket, to: Format.path_with_filters(base_path, next_filters, extra))
  end

  defp resolved_session_id(_session_id, %{session: %{session_id: sid}})
       when is_binary(sid) and sid != "",
       do: sid

  defp resolved_session_id(session_id, _session_detail)
       when is_binary(session_id) and session_id != "",
       do: session_id

  defp resolved_session_id(_session_id, _session_detail), do: nil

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
      filter_form: to_form(stringify_filters(filters)),
      filters_active?: filters != Query.default_filters(),
      tab_paths: build_tab_paths(filters, resolved_session_id(session_id, session_detail)),
      query_result: query_result,
      indexed_count: Format.indexed_session_count(index_stats, query_result),
      focused_tool_row: focused_tool_row,
      session_detail: session_detail,
      session_error: session_error,
      charts: build_charts(tab, query_result, session_detail)
    )
  end

  defp stringify_filters(filters) do
    %{
      "window" => filters.window,
      "source" => filters.source,
      "subsessions" => filters.subsessions,
      "provider" => filters.provider || "all",
      "model" => filters.model || "all",
      "cwd" => filters.cwd || "all",
      "cache" => filters.cache
    }
  end

  defp build_tab_paths(filters, session_id) do
    %{
      overview: Format.path_with_filters("/ext/analytics", filters),
      models: Format.path_with_filters("/ext/analytics/models", filters),
      tools: Format.path_with_filters("/ext/analytics/tools", filters),
      workspaces: Format.path_with_filters("/ext/analytics/workspaces", filters),
      session_detail:
        if(is_binary(session_id),
          do: Format.path_with_filters("/ext/analytics/sessions/#{session_id}", filters)
        )
    }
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

  defp build_charts(_tab, _res, _detail), do: %{}

  defp non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil
end
