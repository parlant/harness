defmodule H.Catalog.DirectoryIndex do
  @moduledoc false

  alias H.Catalog.Wire

  @default_table :h_catalog
  @default_registry H.Registry

  @spec root_session?(map()) :: boolean()
  def root_session?(entry) when is_map(entry), do: is_nil(Map.get(entry, :parent))

  @spec list_sessions(atom()) :: [map()]
  def list_sessions(table \\ @default_table) do
    :ets.foldl(fn {_id, entry}, acc -> [entry | acc] end, [], table)
    |> Enum.sort_by(&{&1.updated_at || 0, &1.session_id}, :desc)
  end

  @spec list_sessions_for_cwd(String.t() | nil, String.t(), keyword()) :: [map()]
  def list_sessions_for_cwd(env_id, cwd, opts \\ [])
      when (is_binary(env_id) or is_nil(env_id)) and is_binary(cwd) and is_list(opts) do
    table = Keyword.get(opts, :table, @default_table)
    subtree? = Keyword.get(opts, :subtree, false)
    include_subsessions? = Keyword.get(opts, :include_subsessions, true)
    target_env = normalize_env_id(env_id)
    target_cwd = normalize_query_cwd(target_env, cwd)

    :ets.foldl(
      fn {_id, entry}, acc ->
        entry_env = normalize_env_id(Map.get(entry, :env_id))
        entry_cwd = normalize_query_cwd(target_env, entry.cwd)

        if entry_env == target_env and cwd_matches?(entry_cwd, target_cwd, subtree?) and
             (include_subsessions? or root_session?(entry)) do
          [entry | acc]
        else
          acc
        end
      end,
      [],
      table
    )
    |> Enum.sort_by(&{&1.updated_at || 0, &1.session_id}, :desc)
  end

  def workspace_child_counts(env_id, parent, table) do
    prefix = if parent == "/", do: "/", else: parent <> "/"
    prefix_size = byte_size(prefix)

    :ets.foldl(
      fn {_id, entry}, acc ->
        cwd = entry.cwd

        if normalize_env_id(Map.get(entry, :env_id)) == env_id and root_session?(entry) and
             byte_size(cwd) > prefix_size and String.starts_with?(cwd, prefix) do
          relative = binary_part(cwd, prefix_size, byte_size(cwd) - prefix_size)
          [child | tail] = :binary.split(relative, "/")
          direct = if tail == [], do: 1, else: 0
          active = if entry.active, do: 1, else: 0

          Map.update(acc, prefix <> child, {direct, 1, active}, fn {d, t, a} ->
            {d + direct, t + 1, a + active}
          end)
        else
          acc
        end
      end,
      %{},
      table
    )
  end

  @spec annotate_directories(String.t() | nil, [map()], keyword()) :: [map()]
  def annotate_directories(env_id, dir_entries, opts \\ [])
      when (is_binary(env_id) or is_nil(env_id)) and is_list(dir_entries) and is_list(opts) do
    if dir_entries == [] do
      []
    else
      table = Keyword.get(opts, :table, @default_table)
      parent_path = Keyword.get(opts, :parent_path)
      include_subsessions? = Keyword.get(opts, :include_subsessions, false)
      registry = Keyword.get(opts, :registry, @default_registry)
      target_env = normalize_env_id(env_id)

      resolved_dirs = Enum.map(dir_entries, &resolve_dir_path(&1, target_env, parent_path))

      wanted_paths =
        resolved_dirs
        |> Enum.reject(&is_nil/1)
        |> MapSet.new()

      stats_by_path = build_dir_stats(table, target_env, wanted_paths, include_subsessions?)

      Enum.zip_with(dir_entries, resolved_dirs, fn dir, dir_path ->
        stats = Map.get(stats_by_path, dir_path, empty_dir_stats())
        merge_dir_annotations(dir, stats, registry)
      end)
    end
  end

  @spec get_session(String.t(), atom()) :: {:ok, map()} | {:error, :not_found}
  def get_session(session_id, table \\ @default_table) when is_binary(session_id) do
    case :ets.lookup(table, session_id) do
      [{^session_id, entry}] -> {:ok, entry}
      [] -> {:error, :not_found}
    end
  end

  def normalize_env_id(val) when is_binary(val) and val != "", do: val
  def normalize_env_id(_), do: "host"

  def validate_and_normalize_cwd("host", cwd) do
    cond do
      not String.starts_with?(cwd, "/") ->
        {:error, "cwd: must be an absolute path"}

      String.contains?(cwd, <<0>>) ->
        {:error, "cwd: must not contain NUL bytes"}

      true ->
        {:ok, Path.expand(cwd)}
    end
  end

  def validate_and_normalize_cwd(_env_id, cwd) do
    cond do
      not String.starts_with?(cwd, "/") ->
        {:error, "cwd: must be an absolute path"}

      String.contains?(cwd, <<0>>) ->
        {:error, "cwd: must not contain NUL bytes"}

      true ->
        {:ok, trim_trailing_slash(cwd)}
    end
  end

  defp normalize_query_cwd("host", cwd), do: Path.expand(cwd)
  defp normalize_query_cwd(_env_id, cwd), do: trim_trailing_slash(cwd)

  defp trim_trailing_slash("/"), do: "/"

  defp trim_trailing_slash(cwd) do
    case String.trim_trailing(cwd, "/") do
      "" -> if String.starts_with?(cwd, "/"), do: "/", else: ""
      trimmed -> trimmed
    end
  end

  defp cwd_matches?(entry_cwd, target_cwd, false), do: entry_cwd == target_cwd

  defp cwd_matches?(entry_cwd, "/", true),
    do: entry_cwd == "/" or String.starts_with?(entry_cwd, "/")

  defp cwd_matches?(entry_cwd, target_cwd, true),
    do: entry_cwd == target_cwd or String.starts_with?(entry_cwd, target_cwd <> "/")

  defp resolve_dir_path(dir, target_env, parent_path) when is_map(dir) do
    cond do
      is_binary(path = Map.get(dir, :path) || Map.get(dir, "path")) ->
        normalize_query_cwd(target_env, path)

      is_binary(name = Map.get(dir, :name) || Map.get(dir, "name")) and is_binary(parent_path) ->
        join_and_normalize_cwd(target_env, parent_path, name)

      true ->
        nil
    end
  end

  defp join_and_normalize_cwd("host", parent_path, name) do
    parent_path |> Path.join(name) |> Path.expand()
  end

  defp join_and_normalize_cwd(env_id, parent_path, name) do
    base = normalize_query_cwd(env_id, parent_path)
    trimmed_name = String.trim_leading(name, "/")

    joined =
      case base do
        "/" -> "/" <> trimmed_name
        _ -> base <> "/" <> trimmed_name
      end

    normalize_query_cwd(env_id, joined)
  end

  defp build_dir_stats(table, target_env, wanted_paths, include_subsessions?) do
    :ets.foldl(
      fn {_id, entry}, acc ->
        if normalize_env_id(Map.get(entry, :env_id)) == target_env and
             (include_subsessions? or root_session?(entry)) do
          accumulate_session_stats(acc, entry, target_env, wanted_paths)
        else
          acc
        end
      end,
      %{},
      table
    )
  end

  defp accumulate_session_stats(acc, entry, target_env, wanted_paths) do
    entry_cwd = normalize_query_cwd(target_env, entry.cwd)

    acc =
      if MapSet.member?(wanted_paths, entry_cwd) do
        update_dir_stat(acc, entry_cwd, entry, :direct)
      else
        acc
      end

    entry_cwd
    |> ancestor_paths()
    |> Enum.reduce(acc, fn anc_path, inner_acc ->
      if MapSet.member?(wanted_paths, anc_path) do
        update_dir_stat(inner_acc, anc_path, entry, :ancestor)
      else
        inner_acc
      end
    end)
  end

  defp ancestor_paths("/"), do: []

  defp ancestor_paths(path) do
    case Path.dirname(path) do
      ^path -> []
      parent -> [parent | ancestor_paths(parent)]
    end
  end

  defp update_dir_stat(acc, path, entry, scope) when scope in [:direct, :ancestor] do
    active_inc = if entry.active == true, do: 1, else: 0
    direct_inc = if scope == :direct, do: 1, else: 0

    Map.update(
      acc,
      path,
      %{
        direct_session_count: direct_inc,
        subtree_session_count: 1,
        active_session_count: active_inc,
        latest_session: entry
      },
      fn stat ->
        %{
          direct_session_count: stat.direct_session_count + direct_inc,
          subtree_session_count: stat.subtree_session_count + 1,
          active_session_count: stat.active_session_count + active_inc,
          latest_session: newer_session(stat.latest_session, entry)
        }
      end
    )
  end

  defp newer_session(current, candidate) do
    if {candidate.updated_at || 0, candidate.session_id} >
         {current.updated_at || 0, current.session_id} do
      candidate
    else
      current
    end
  end

  defp empty_dir_stats do
    %{
      direct_session_count: 0,
      subtree_session_count: 0,
      active_session_count: 0,
      latest_session: nil
    }
  end

  defp merge_dir_annotations(dir, stats, registry) do
    if string_keyed_map?(dir) do
      latest =
        case stats.latest_session do
          nil ->
            nil

          s ->
            wired = Wire.wire_session(s, registry: registry)

            %{
              "session_id" => wired.session_id,
              "title" => wired.title,
              "tags" => wired.tags,
              "cwd" => wired.cwd,
              "parent" => Wire.wire_parent_string_keys(Map.get(s, :parent)),
              "role" => wired.role,
              "updated_at" => wired.updated_at,
              "active" => wired.active,
              "attention" => wired.attention,
              "activity_kind" => wired.activity_kind,
              "activity_label" => wired.activity_label,
              "queued_count" => wired.queued_count,
              "needs_attention" => wired.needs_attention,
              "archived" => wired.archived,
              "loaded" => wired.loaded,
              "cwd_exists" => wired.cwd_exists,
              "status" => wired.status
            }
        end

      Map.merge(dir, %{
        "direct_session_count" => stats.direct_session_count,
        "subtree_session_count" => stats.subtree_session_count,
        "active_session_count" => stats.active_session_count,
        "latest_session" => latest
      })
    else
      latest =
        case stats.latest_session do
          nil ->
            nil

          s ->
            wired = Wire.wire_session(s, registry: registry)

            %{
              session_id: wired.session_id,
              title: wired.title,
              tags: wired.tags,
              cwd: wired.cwd,
              parent: wired.parent,
              role: wired.role,
              updated_at: wired.updated_at,
              active: wired.active,
              attention: wired.attention,
              activity_kind: wired.activity_kind,
              activity_label: wired.activity_label,
              queued_count: wired.queued_count,
              needs_attention: wired.needs_attention,
              archived: wired.archived,
              loaded: wired.loaded,
              cwd_exists: wired.cwd_exists,
              status: wired.status
            }
        end

      Map.merge(dir, %{
        direct_session_count: stats.direct_session_count,
        subtree_session_count: stats.subtree_session_count,
        active_session_count: stats.active_session_count,
        latest_session: latest
      })
    end
  end

  defp string_keyed_map?(map) do
    keys = Map.keys(map)
    Enum.any?(keys, &is_binary/1) and not Enum.any?(keys, &is_atom/1)
  end
end
