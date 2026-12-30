defmodule Extensions.Analytics.Live.Format do
  @moduledoc """
  Pure URL, filter-parameter, and display formatting helpers for
  `Extensions.Analytics.Live` and its tab components.
  """

  alias Extensions.Analytics.Query
  alias H.Schema

  @filter_extract_specs [
    {:window, from: "window"},
    {:source, from: "source"},
    {:subsessions, from: "subsessions"},
    {:provider, from: "provider"},
    {:model, from: "model"},
    {:cwd, from: "cwd"},
    {:cache, from: "cache"},
    {:sort_by, from: "sort_by"},
    {:sort_dir, from: "sort_dir"}
  ]

  @doc """
  Merges any known string-keyed filter query parameters from `params` onto `current`.
  """
  @spec merge_filter_params(map(), map()) :: map()
  def merge_filter_params(current, params) when is_map(current) and is_map(params) do
    Map.merge(current, Schema.extract_fields(params, @filter_extract_specs))
  end

  @doc """
  Returns the canonical base route path for `tab` and optional `session_id`.
  """
  @spec current_base_path(atom(), String.t() | nil) :: String.t()
  def current_base_path(:models, _session_id), do: "/ext/analytics/models"
  def current_base_path(:tools, _session_id), do: "/ext/analytics/tools"
  def current_base_path(:workspaces, _session_id), do: "/ext/analytics/workspaces"

  def current_base_path(:session_detail, session_id)
      when is_binary(session_id) and session_id != "",
      do: "/ext/analytics/sessions/#{session_id}"

  def current_base_path(_tab, _session_id), do: "/ext/analytics"

  @doc """
  Returns tab-specific drill-down query parameters for `tab`.
  """
  @spec extra_params(atom(), String.t() | nil, String.t() | nil) :: map()
  def extra_params(:models, focus_model, _focus_tool)
      when is_binary(focus_model) and focus_model != "",
      do: %{"focus_model" => focus_model}

  def extra_params(:tools, _focus_model, focus_tool)
      when is_binary(focus_tool) and focus_tool != "",
      do: %{"focus_tool" => focus_tool}

  def extra_params(_tab, _focus_model, _focus_tool), do: %{}

  @doc """
  Appends non-default analytics filter parameters and `extra` query parameters to `base_path`.
  """
  @spec path_with_filters(String.t(), map(), map()) :: String.t()
  def path_with_filters(base_path, filters, extra \\ %{})

  def path_with_filters(base_path, filters, extra)
      when is_binary(base_path) and is_map(filters) and is_map(extra) do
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

    case params ++ extra_pairs do
      [] -> base_path
      pairs -> base_path <> "?" <> URI.encode_query(pairs)
    end
  end

  @doc """
  Resolves the total indexed session count from store `stats` or fallback query `res`.
  """
  @spec indexed_session_count(map(), map() | nil) :: non_neg_integer()
  def indexed_session_count(%{status: :ready, total: total}, _res) when is_integer(total),
    do: total

  def indexed_session_count(_stats, %{kpis: %{session_count: count}}), do: count
  def indexed_session_count(_stats, _res), do: 0

  @doc """
  Formats a time-window identifier for filter pill labels.
  """
  @spec window_label(String.t()) :: String.t()
  def window_label("all"), do: "All"
  def window_label(window), do: window

  @doc """
  Truncates a session ID to at most 12 characters for compact display.
  """
  @spec short_id(term()) :: String.t()
  def short_id(sid) when is_binary(sid), do: String.slice(sid, 0, 12)
  def short_id(_), do: ""

  @doc """
  Maps an internal session `source_kind` string to its human-readable badge label.
  """
  @spec source_label(term()) :: String.t()
  def source_label("native_active"), do: "active"
  def source_label("native_archived"), do: "archived"
  def source_label("imported_archive"), do: "imported"
  def source_label(other) when is_binary(other) and other != "", do: other
  def source_label(_other), do: "unknown"

  @doc """
  Returns the badge CSS modifier class for a session `source_kind`.
  """
  @spec source_badge_class(term()) :: String.t()
  def source_badge_class("native_active"), do: "badge-active"
  def source_badge_class("native_archived"), do: "badge-warn"
  def source_badge_class("imported_archive"), do: "badge-attention"
  def source_badge_class(_), do: ""

  @doc """
  Returns the badge CSS modifier class for a waterfall event row.
  """
  @spec event_badge_class(term(), map()) :: String.t()
  def event_badge_class("assistant", %{outcome: outcome}), do: outcome_badge_class(outcome)
  def event_badge_class("tool_result", %{is_error: true}), do: "badge-danger"
  def event_badge_class("tool_result", _event), do: "badge-active"
  def event_badge_class(_kind, _event), do: ""

  @doc """
  Returns the badge CSS modifier class for an assistant turn outcome.
  """
  @spec outcome_badge_class(term()) :: String.t()
  def outcome_badge_class("completed"), do: "badge-active"
  def outcome_badge_class("aborted"), do: "badge-warn"
  def outcome_badge_class("error"), do: "badge-danger"
  def outcome_badge_class(_), do: ""

  @doc """
  Returns the directional arrow suffix for an active sort column.
  """
  @spec sort_arrow(term()) :: String.t()
  def sort_arrow("asc"), do: " ↑"
  def sort_arrow(_), do: " ↓"

  @doc """
  Computes the prompt cache hit percentage for a session row.
  """
  @spec session_cache_pct(map()) :: float()
  def session_cache_pct(%{prompt_tokens: pt, cache_read_tokens: cr}) when pt > 0,
    do: Float.round(cr * 100.0 / pt, 1)

  def session_cache_pct(_), do: 0.0

  @doc """
  Computes the prompt cache hit percentage for a workspace summary row.
  """
  @spec workspace_cache_pct(map()) :: float()
  def workspace_cache_pct(%{prompt_tokens: pt, cached_tokens: cr}) when pt > 0,
    do: Float.round(cr * 100.0 / pt, 1)

  def workspace_cache_pct(_), do: 0.0

  @doc """
  Formats a numeric USD cost amount with two decimal places.
  """
  @spec format_cost(term()) :: String.t()
  def format_cost(val) when is_number(val) do
    "$" <> :erlang.float_to_binary(val * 1.0, decimals: 2)
  end

  def format_cost(_), do: "$0.00"

  @doc """
  Formats a percentage value with one decimal place.
  """
  @spec format_pct(term()) :: String.t()
  def format_pct(val) when is_number(val), do: "#{Float.round(val * 1.0, 1)}%"
  def format_pct(_), do: "0.0%"

  @doc """
  Formats a token count using compact `k` / `M` suffixes.
  """
  @spec format_tokens(term()) :: String.t()
  def format_tokens(n) when is_integer(n) and n >= 1_000_000,
    do: "#{Float.round(n / 1_000_000.0, 2)}M"

  def format_tokens(n) when is_integer(n) and n >= 1_000,
    do: "#{Float.round(n / 1_000.0, 1)}k"

  def format_tokens(n) when is_integer(n), do: Integer.to_string(n)
  def format_tokens(_), do: "0"

  @doc """
  Formats positive milliseconds as seconds (`"1.25s"`) or `"—"` when absent.
  """
  @spec format_seconds(term()) :: String.t()
  def format_seconds(ms) when is_number(ms) and ms > 0,
    do: "#{Float.round(ms / 1000.0, 2)}s"

  def format_seconds(_), do: "—"

  @doc """
  Formats milliseconds as `"1.25s"` (`>= 1000ms`), `"90ms"`, or `"0ms"`.
  """
  @spec format_ms(term()) :: String.t()
  def format_ms(ms) when is_number(ms) and ms >= 1000,
    do: "#{Float.round(ms / 1000.0, 2)}s"

  def format_ms(ms) when is_number(ms) and ms > 0, do: "#{round(ms)}ms"
  def format_ms(_), do: "0ms"

  @doc """
  Formats tokens-per-second throughput or `"—"` when unavailable.
  """
  @spec format_tps(term()) :: String.t()
  def format_tps(tps) when is_number(tps) and tps > 0, do: "#{Float.round(tps * 1.0, 1)} tok/s"
  def format_tps(_), do: "—"

  @doc """
  Formats a Unix millisecond timestamp as `"YYYY-MM-DD HH:MM"` UTC or `"—"`.
  """
  @spec format_day(term()) :: String.t()
  def format_day(ts) when is_integer(ts) and ts > 0 do
    case DateTime.from_unix(ts, :millisecond) do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
      _ -> "—"
    end
  end

  def format_day(_), do: "—"

  defp maybe_param(acc, _key, val, default) when val == default or is_nil(val), do: acc
  defp maybe_param(acc, key, val, _default), do: [{key, val} | acc]
end
