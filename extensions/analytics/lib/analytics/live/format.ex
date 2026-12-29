defmodule Extensions.Analytics.Live.Format do
  @moduledoc false

  alias Extensions.Analytics.Query

  @filter_query_keys [
    {:window, "window"},
    {:source, "source"},
    {:subsessions, "subsessions"},
    {:provider, "provider"},
    {:model, "model"},
    {:cwd, "cwd"},
    {:cache, "cache"},
    {:sort_by, "sort_by"},
    {:sort_dir, "sort_dir"}
  ]

  @spec merge_filter_params(map(), map()) :: map()
  def merge_filter_params(current, params) do
    Enum.reduce(@filter_query_keys, current, fn {atom_key, str_key}, acc ->
      if Map.has_key?(params, str_key) do
        Map.put(acc, atom_key, params[str_key])
      else
        acc
      end
    end)
  end

  @spec current_base_path(map()) :: String.t()
  def current_base_path(%{tab: :models}), do: "/ext/analytics/models"
  def current_base_path(%{tab: :tools}), do: "/ext/analytics/tools"
  def current_base_path(%{tab: :workspaces}), do: "/ext/analytics/workspaces"

  def current_base_path(%{tab: :session_detail, session_detail: %{session: %{session_id: sid}}}),
    do: "/ext/analytics/sessions/#{sid}"

  def current_base_path(%{tab: :session_detail, session_id: sid})
      when is_binary(sid) and sid != "",
      do: "/ext/analytics/sessions/#{sid}"

  def current_base_path(_), do: "/ext/analytics"

  @spec extra_params(map()) :: map()
  def extra_params(%{tab: :models, focus_model: m}) when is_binary(m), do: %{"focus_model" => m}
  def extra_params(%{tab: :tools, focus_tool: t}) when is_binary(t), do: %{"focus_tool" => t}
  def extra_params(_), do: %{}

  @spec path_with_filters(String.t(), map(), map()) :: String.t()
  def path_with_filters(base_path, filters, extra \\ %{}) do
    defaults = Query.default_filters()

    params =
      []
      |> maybe_param("window", filters.window, defaults.window)
      |> maybe_param("source", filters.source, defaults.source)
      |> maybe_param("subsessions", filters.subsessions, defaults.subsessions)
      |> maybe_param("provider", filters.provider, nil)
      |> maybe_param("model", filters.model, nil)
      |> maybe_param("cwd", filters.cwd, nil)
      |> maybe_param("cache", filters.cache, defaults.cache)
      |> maybe_param("sort_by", filters.sort_by, defaults.sort_by)
      |> maybe_param("sort_dir", filters.sort_dir, defaults.sort_dir)

    extra_pairs = Enum.reject(extra, fn {_k, v} -> is_nil(v) or v == "" end)
    all_pairs = params ++ extra_pairs

    case all_pairs do
      [] -> base_path
      pairs -> base_path <> "?" <> URI.encode_query(pairs)
    end
  end

  defp maybe_param(acc, _key, val, default) when val == default or is_nil(val), do: acc
  defp maybe_param(acc, key, val, _default), do: [{key, val} | acc]

  @spec indexed_session_count(map(), map() | nil) :: non_neg_integer()
  def indexed_session_count(%{status: :ready, total: total}, _res) when is_integer(total),
    do: total

  def indexed_session_count(_, %{kpis: %{session_count: count}}), do: count
  def indexed_session_count(_, _), do: 0

  @spec window_label(String.t()) :: String.t()
  def window_label("all"), do: "All"
  def window_label(w), do: w

  @spec short_id(term()) :: String.t()
  def short_id(sid) when is_binary(sid), do: String.slice(sid, 0, 12)
  def short_id(_), do: ""

  @spec source_label(term()) :: String.t()
  def source_label("native_active"), do: "active"
  def source_label("native_archived"), do: "archived"
  def source_label("imported_archive"), do: "imported"
  def source_label(other), do: other || "unknown"

  @spec source_badge_class(term()) :: String.t()
  def source_badge_class("native_active"), do: "badge-active"
  def source_badge_class("native_archived"), do: "badge-warn"
  def source_badge_class("imported_archive"), do: "badge-attention"
  def source_badge_class(_), do: ""

  @spec event_badge_class(term(), map()) :: String.t()
  def event_badge_class("assistant", %{outcome: outcome}), do: outcome_badge_class(outcome)
  def event_badge_class("tool_result", %{is_error: true}), do: "badge-danger"
  def event_badge_class("tool_result", _), do: "badge-active"
  def event_badge_class(_, _), do: ""

  @spec outcome_badge_class(term()) :: String.t()
  def outcome_badge_class("completed"), do: "badge-active"
  def outcome_badge_class("aborted"), do: "badge-warn"
  def outcome_badge_class("error"), do: "badge-danger"
  def outcome_badge_class(_), do: ""

  @spec sort_arrow(term()) :: String.t()
  def sort_arrow("asc"), do: " ↑"
  def sort_arrow(_), do: " ↓"

  @spec session_cache_pct(map()) :: float()
  def session_cache_pct(%{prompt_tokens: pt, cache_read_tokens: cr}) when pt > 0,
    do: Float.round(cr * 100.0 / pt, 1)

  def session_cache_pct(_), do: 0.0

  @spec workspace_cache_pct(map()) :: float()
  def workspace_cache_pct(%{prompt_tokens: pt, cached_tokens: cr}) when pt > 0,
    do: Float.round(cr * 100.0 / pt, 1)

  def workspace_cache_pct(_), do: 0.0

  @spec format_cost(term()) :: String.t()
  def format_cost(val) when is_number(val) do
    :io_lib.format("$~.2f", [val * 1.0]) |> IO.iodata_to_binary()
  end

  def format_cost(_), do: "$0.00"

  @spec format_pct(term()) :: String.t()
  def format_pct(val) when is_number(val), do: "#{Float.round(val * 1.0, 1)}%"
  def format_pct(_), do: "0.0%"

  @spec format_tokens(term()) :: String.t()
  def format_tokens(n) when is_integer(n) and n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000.0, 2)}M"

  def format_tokens(n) when is_integer(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000.0, 1)}k"

  def format_tokens(n) when is_integer(n), do: Integer.to_string(n)
  def format_tokens(_), do: "0"

  @spec format_seconds(term()) :: String.t()
  def format_seconds(ms) when is_number(ms) and ms > 0,
    do: "#{Float.round(ms / 1000.0, 2)}s"

  def format_seconds(_), do: "—"

  @spec format_ms(term()) :: String.t()
  def format_ms(ms) when is_number(ms) and ms >= 1000,
    do: "#{Float.round(ms / 1000.0, 2)}s"

  def format_ms(ms) when is_number(ms) and ms > 0, do: "#{round(ms)}ms"
  def format_ms(_), do: "0ms"

  @spec format_tps(term()) :: String.t()
  def format_tps(tps) when is_number(tps) and tps > 0, do: "#{Float.round(tps * 1.0, 1)} tok/s"
  def format_tps(_), do: "—"

  @spec format_day(term()) :: String.t()
  def format_day(ts) when is_integer(ts) and ts > 0 do
    case DateTime.from_unix(ts, :millisecond) do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
      _ -> "—"
    end
  end

  def format_day(_), do: "—"
end
