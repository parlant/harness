defmodule Extensions.TurnMetrics.Sidebar do
  @moduledoc """
  Phoenix function component rendering the per-turn token and tok/s SVG chart
  inside the `hiweb` session sidebar.
  """

  use Phoenix.Component

  @default_max_turns 24
  @plot_left 32.0
  @plot_right 224.0
  @plot_top 8.0
  @plot_bottom 66.0
  @plot_width @plot_right - @plot_left
  @plot_height @plot_bottom - @plot_top

  @type metric_point :: %{
          required(:entry_id) => String.t(),
          required(:x) => float(),
          required(:cx) => float(),
          required(:bar_w) => float(),
          required(:in_y) => float(),
          required(:in_h) => float(),
          required(:out_y) => float(),
          required(:out_h) => float(),
          required(:tps) => number() | nil,
          required(:tps_y) => float() | nil,
          required(:input_tokens) => non_neg_integer(),
          required(:output_tokens) => non_neg_integer(),
          required(:total_tokens) => non_neg_integer(),
          required(:duration_ms) => non_neg_integer() | nil,
          required(:tooltip) => String.t()
        }

  @type chart :: %{
          points: [metric_point()],
          line_points: String.t(),
          has_tps?: boolean(),
          max_tps_label: String.t(),
          max_tokens_label: String.t(),
          latest_tps_label: String.t(),
          turns: pos_integer()
        }

  @doc """
  Computes scaled SVG bar and polyline geometry for the most recent `max_turns`
  turn metrics. Returns `nil` when `turn_metrics` is empty or invalid.
  """
  @spec build_chart([map()], pos_integer()) :: chart() | nil
  def build_chart(turn_metrics, max_turns \\ @default_max_turns)

  def build_chart(turn_metrics, max_turns)
      when is_list(turn_metrics) and is_integer(max_turns) and max_turns > 0 do
    case Enum.take(turn_metrics, -max_turns) do
      [] ->
        nil

      recent ->
        normalized = Enum.map(recent, &normalize_metric/1)
        tps_values = tps_series(normalized)
        max_tokens = max_token_scale(normalized)
        max_tps = max_tps_scale(tps_values)
        points = scale_points(normalized, max_tokens, max_tps)

        %{
          points: points,
          line_points: build_line_points(points),
          has_tps?: tps_values != [],
          max_tps_label: format_tps(max_tps),
          max_tokens_label: format_compact_tokens(max_tokens),
          latest_tps_label: format_latest_tps(tps_values),
          turns: length(normalized)
        }
    end
  end

  def build_chart(_turn_metrics, _max_turns), do: nil

  @doc """
  Renders the session sidebar turn metrics card from `assigns.sidebar[:turn_metrics]`.
  """
  attr(:id, :string, default: "turn-metrics")
  attr(:ext_id, :string, default: "turn_metrics")
  attr(:sidebar, :map, default: %{})
  attr(:max_turns, :integer, default: @default_max_turns)

  @spec render(map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    render_with_max_turns(assigns, assigns.max_turns)
  end

  for max_turns <- 4..40 do
    fun_name = :"render_#{max_turns}"

    @doc false
    @spec unquote(fun_name)(map()) :: Phoenix.LiveView.Rendered.t()
    def unquote(fun_name)(assigns) do
      render_with_max_turns(assigns, unquote(max_turns))
    end
  end

  defp render_with_max_turns(assigns, max_turns) do
    sidebar = Map.get(assigns, :sidebar) || %{}
    metrics = Map.get(sidebar, :turn_metrics) || []

    assigns =
      assigns
      |> Map.put_new(:__changed__, nil)
      |> assign(:chart, build_chart(metrics, max_turns))

    ~H"""
    <div :if={@chart} id="session-metrics-chart" class="session-metrics-chart sidebar-section">
      <div class="session-metrics-head mono muted">
        <span class="session-metrics-legend">
          <span class="session-metrics-swatch is-tps"></span>tok/s <span class="session-metrics-swatch is-in"></span>in <span class="session-metrics-swatch is-out"></span>out
        </span>
        <span>{@chart.latest_tps_label}</span>
      </div>
      <svg
        class="session-metrics-svg"
        viewBox="0 0 256 78"
        role="img"
        aria-label="Response speed in tokens per second and tokens in and out per turn"
      >
        <line x1="32" y1="8" x2="224" y2="8" class="metrics-grid" />
        <line x1="32" y1="37" x2="224" y2="37" class="metrics-grid" />
        <line x1="32" y1="66" x2="224" y2="66" class="metrics-axis" />
        <text x="29" y="11" text-anchor="end" class="metrics-label is-tps">
          {@chart.max_tps_label}
        </text>
        <text x="29" y="68" text-anchor="end" class="metrics-label is-tps">0</text>
        <text x="227" y="11" text-anchor="start" class="metrics-label">
          {@chart.max_tokens_label}
        </text>
        <text x="227" y="68" text-anchor="start" class="metrics-label">0</text>
        <g :for={p <- @chart.points}>
          <rect
            :if={p.in_h > 0}
            x={p.x}
            y={p.in_y}
            width={p.bar_w}
            height={p.in_h}
            rx="1"
            class="metrics-bar-in"
          >
            <title>{p.tooltip}</title>
          </rect>
          <rect
            :if={p.out_h > 0}
            x={p.x}
            y={p.out_y}
            width={p.bar_w}
            height={p.out_h}
            rx="1"
            class="metrics-bar-out"
          >
            <title>{p.tooltip}</title>
          </rect>
        </g>
        <polyline
          :if={@chart.has_tps? and @chart.line_points != ""}
          points={@chart.line_points}
          class="metrics-tps-line"
        />
        <circle
          :for={p <- @chart.points}
          :if={is_number(p.tps_y)}
          cx={p.cx}
          cy={p.tps_y}
          r="2"
          class="metrics-tps-dot"
        >
          <title>{p.tooltip}</title>
        </circle>
      </svg>
    </div>
    """
  end

  defp normalize_metric(metric) do
    input = non_neg_int(Map.get(metric, :input_tokens))
    output = non_neg_int(Map.get(metric, :output_tokens))
    total = max(non_neg_int(Map.get(metric, :total_tokens)), input + output)
    tps = Map.get(metric, :tps)
    duration_ms = Map.get(metric, :duration_ms)

    %{
      entry_id: to_string(Map.get(metric, :entry_id) || ""),
      input_tokens: input,
      output_tokens: output,
      total_tokens: total,
      duration_ms: if(is_integer(duration_ms) and duration_ms > 0, do: duration_ms),
      tps: if(is_number(tps), do: tps)
    }
  end

  defp tps_series(normalized) do
    for %{tps: tps} <- normalized, is_number(tps), do: tps
  end

  defp max_token_scale(normalized) do
    normalized
    |> Enum.map(& &1.total_tokens)
    |> Enum.max(fn -> 1 end)
    |> max(1)
  end

  defp max_tps_scale([]), do: 1.0
  defp max_tps_scale(tps_values), do: max(Enum.max(tps_values), 1.0)

  defp scale_points(normalized, max_tokens, max_tps) do
    count = length(normalized)
    slot_w = @plot_width / count
    bar_w = min(max(slot_w * 0.56, 3.0), 14.0)
    scale = %{slot_w: slot_w, bar_w: bar_w, max_tokens: max_tokens, max_tps: max_tps}

    normalized
    |> Enum.with_index()
    |> Enum.map(fn {metric, idx} -> scale_point(metric, idx, scale) end)
  end

  defp scale_point(metric, idx, scale) do
    cx = @plot_left + (idx + 0.5) * scale.slot_w
    in_h = metric.input_tokens / scale.max_tokens * @plot_height
    out_h = metric.output_tokens / scale.max_tokens * @plot_height
    tot_h = min(in_h + out_h, @plot_height)
    out_y = @plot_bottom - tot_h
    in_y = @plot_bottom - in_h
    tps_y = scale_tps_y(metric.tps, scale.max_tps)

    %{
      entry_id: metric.entry_id,
      x: Float.round(cx - scale.bar_w / 2, 2),
      cx: Float.round(cx, 2),
      bar_w: Float.round(scale.bar_w, 2),
      in_y: Float.round(in_y, 2),
      in_h: Float.round(in_h, 2),
      out_y: Float.round(out_y, 2),
      out_h: Float.round(max(tot_h - in_h, 0.0), 2),
      tps: metric.tps,
      tps_y: tps_y,
      input_tokens: metric.input_tokens,
      output_tokens: metric.output_tokens,
      total_tokens: metric.total_tokens,
      duration_ms: metric.duration_ms,
      tooltip: format_tooltip(metric)
    }
  end

  defp scale_tps_y(tps, max_tps) when is_number(tps) do
    Float.round(@plot_bottom - min(tps / max_tps, 1.0) * @plot_height, 2)
  end

  defp scale_tps_y(_tps, _max_tps), do: nil

  defp build_line_points(points) do
    points
    |> Enum.filter(&is_number(&1.tps_y))
    |> Enum.map_join(" ", fn p -> "#{p.cx},#{p.tps_y}" end)
  end

  defp format_latest_tps(tps_values) do
    case List.last(tps_values) do
      nil -> "—"
      val -> "#{format_tps(val)} tok/s"
    end
  end

  defp format_tooltip(m) do
    base = "Entry ##{m.entry_id}: #{m.input_tokens} in / #{m.output_tokens} out"

    base =
      if is_integer(m.duration_ms) and m.duration_ms > 0 do
        base <> " · #{format_duration(m.duration_ms)}"
      else
        base
      end

    if is_number(m.tps) do
      base <> " · #{format_tps(m.tps)} tok/s"
    else
      base
    end
  end

  defp format_duration(ms) when ms >= 1_000 do
    :erlang.float_to_binary(ms / 1_000, decimals: 1) <> "s"
  end

  defp format_duration(ms), do: "#{ms}ms"

  defp format_tps(val) when is_number(val) and val >= 100, do: "#{round(val)}"
  defp format_tps(val) when is_number(val), do: :erlang.float_to_binary(val * 1.0, decimals: 1)

  defp format_compact_tokens(n) when is_integer(n) and n >= 1_000_000 do
    "#{Float.round(n / 1_000_000, 1)}M"
  end

  defp format_compact_tokens(n) when is_integer(n) and n >= 1_000 do
    "#{Float.round(n / 1_000, 1)}k"
  end

  defp format_compact_tokens(n) when is_integer(n), do: Integer.to_string(n)

  defp non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp non_neg_int(_), do: 0
end
