defmodule Extensions.Analytics do
  @moduledoc """
  Read-only usage, spend, latency, cache, and tool reliability analytics
  extension (`"analytics"`, API 1).
  """

  @behaviour H.Extension

  alias Extensions.Analytics.{Live, Observer, Store}
  alias H.Schema

  @allowed_setting_keys ["sync_interval_ms", "batch_size"]
  @default_sync_interval_ms 5_000
  @default_batch_size 25

  @settings_specs [
    {:sync_interval_ms, {:int, min: 1_000, max: 300_000}, default: @default_sync_interval_ms},
    {:batch_size, {:int, min: 1, max: 500}, default: @default_batch_size}
  ]

  @impl H.Extension
  def configure(settings, context) when is_map(settings) and is_map(context) do
    with :ok <- ensure_allowed_keys(settings, @allowed_setting_keys),
         {:ok, validated} <- validate_settings(settings),
         {:ok, data_dir} <- fetch_data_dir(context) do
      {:ok,
       %{
         observers: [Observer],
         children: [
           {Store,
            data_dir: data_dir,
            sync_interval_ms: validated.sync_interval_ms,
            batch_size: validated.batch_size}
         ],
         web: %{
           pages: [
             %{slug: "analytics", module: Live, title: "Analytics"}
           ],
           nav_items: [
             %{id: "analytics", label: "Analytics", slug: "analytics", order: 30}
           ],
           stylesheets: ["analytics.css"],
           scripts: ["analytics.js"]
         }
       }}
    end
  end

  @impl H.Extension
  def configure(_settings, _context), do: {:error, :invalid_analytics_settings}

  defp ensure_allowed_keys(settings, allowed_keys) do
    case Map.keys(settings) -- allowed_keys do
      [] -> :ok
      _unknown -> {:error, :invalid_analytics_settings}
    end
  end

  defp validate_settings(settings) do
    case Schema.validate_map(settings, @settings_specs) do
      {:ok, validated} -> {:ok, validated}
      {:error, _reason} -> {:error, :invalid_analytics_settings}
    end
  end

  defp fetch_data_dir(%{data_dir: data_dir}) when is_binary(data_dir) and data_dir != "",
    do: {:ok, data_dir}

  defp fetch_data_dir(_context), do: {:error, :invalid_analytics_settings}
end
