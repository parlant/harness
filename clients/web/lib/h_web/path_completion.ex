defmodule HWeb.PathCompletion do
  @moduledoc """
  POSIX and tilde path resolution plus backend-backed directory, path, and
  workspace `@file` completions for `HWeb`.
  """

  alias HWeb.Backend

  @doc """
  Resolves a user-entered directory path for `/cwd <dir>` against `env_id` and
  `base_cwd`, supporting absolute `/...`, `~` / `~/...` on `"host"`, and
  relative paths.
  """
  @spec resolve_cwd_input(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def resolve_cwd_input(raw, env_id, base_cwd, opts \\ [])
      when is_binary(raw) and is_binary(env_id) and is_binary(base_cwd) do
    input = String.trim(raw)
    home = Keyword.get_lazy(opts, :home, &System.user_home/0)

    cond do
      input == "" ->
        {:error, "Enter a directory path."}

      input == "~" or String.starts_with?(input, "~/") ->
        cond do
          env_id != "host" ->
            {:error, "Use an absolute path for non-host environment #{env_id}."}

          not is_binary(home) or home == "" ->
            {:error, "Unable to expand ~: home directory is unavailable."}

          input == "~" ->
            {:ok, normalize_posix_path(home)}

          true ->
            rest = String.trim_leading(input, "~/")
            {:ok, normalize_posix_path(Path.join(home, rest))}
        end

      String.starts_with?(input, "/") ->
        {:ok, normalize_posix_path(input)}

      String.starts_with?(base_cwd, "/") ->
        {:ok, normalize_posix_path(Path.join(base_cwd, input))}

      true ->
        {:error, "Enter an absolute directory path (session has no absolute working directory)."}
    end
  end

  @doc """
  Lists matching directories for `/cwd <prefix>` and directory path inputs,
  matching `hi`'s `completion::directories` semantics.

  Options:
  - `:backend` — module implementing `list_files/1` (default `HWeb.Backend`)
  - `:home` — override home directory for `~` expansion in tests
  - `:limit` — max returned items (default `50`)
  """
  @spec complete_directories(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def complete_directories(env_id, fallback_cwd, prefix, opts \\ [])
      when is_binary(env_id) and is_binary(fallback_cwd) and is_binary(prefix) do
    backend = Keyword.get(opts, :backend, Backend)
    limit = Keyword.get(opts, :limit, 50)

    with {:ok, parent, display_dir, basename} <-
           resolve_lookup_target(env_id, fallback_cwd, prefix, opts) do
      include_hidden? = String.starts_with?(basename, ".")

      params = %{
        "env_id" => env_id,
        "cwd" => parent,
        "max_depth" => 1,
        "limit" => 200,
        "include_dirs" => true,
        "include_hidden" => include_hidden?
      }

      params = if basename == "", do: params, else: Map.put(params, "query", basename)

      case backend.list_files(params) do
        {:ok, %{entries: entries}} ->
          base_down = String.downcase(basename)

          items =
            entries
            |> Enum.filter(fn entry ->
              entry_type(entry) == "dir" and valid_child_name?(entry_path(entry), base_down)
            end)
            |> Enum.map(fn entry ->
              name = entry_path(entry)

              %{
                value: display_dir <> name <> "/",
                label: name <> "/",
                kind: "dir"
              }
            end)
            |> Enum.sort_by(& &1.value)
            |> Enum.uniq_by(& &1.value)
            |> Enum.take(limit)

          {:ok, items}

        {:error, :not_found} ->
          {:ok, []}

        {:error, {:bad_request, _}} ->
          {:ok, []}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Lists matching directories and files for inline composer path completion
  (e.g. `./foo`, `../bar`, `lib/h`, `/etc/`), matching `hi`'s `completion::paths`.
  Directories sort first (with trailing `/`), followed by files.
  """
  @spec complete_paths(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def complete_paths(env_id, cwd, prefix, opts \\ [])
      when is_binary(env_id) and is_binary(cwd) and is_binary(prefix) do
    backend = Keyword.get(opts, :backend, Backend)
    shell? = Keyword.get(opts, :shell?, false)
    limit = Keyword.get(opts, :limit, 50)

    with {:ok, parent, display_dir, basename} <-
           resolve_lookup_target(env_id, cwd, prefix, opts) do
      include_hidden? = String.starts_with?(basename, ".")

      params = %{
        "env_id" => env_id,
        "cwd" => parent,
        "max_depth" => 1,
        "limit" => 200,
        "include_dirs" => true,
        "include_hidden" => include_hidden?
      }

      params = if basename == "", do: params, else: Map.put(params, "query", basename)

      case backend.list_files(params) do
        {:ok, %{entries: entries}} ->
          base_down = String.downcase(basename)

          items =
            entries
            |> Enum.reduce([], fn entry, acc ->
              name = entry_path(entry)
              kind = entry_type(entry)

              cond do
                not valid_child_name?(name, base_down) ->
                  acc

                shell? and not shell_safe_name?(name) ->
                  acc

                kind == "dir" ->
                  [%{value: display_dir <> name <> "/", label: name <> "/", kind: "dir"} | acc]

                kind == "file" ->
                  [%{value: display_dir <> name, label: name, kind: "file"} | acc]

                true ->
                  acc
              end
            end)
            |> Enum.sort_by(fn item -> {if(item.kind == "dir", do: 0, else: 1), item.value} end)
            |> Enum.uniq_by(& &1.value)
            |> Enum.take(limit)

          {:ok, items}

        {:error, :not_found} ->
          {:ok, []}

        {:error, {:bad_request, _}} ->
          {:ok, []}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Lists matching workspace files and directories for `@<query>` completion in a
  session via `Backend.list_session_files/2`.
  """
  @spec complete_session_files(String.t(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def complete_session_files(session_id, query, opts \\ [])
      when is_binary(session_id) and is_binary(query) do
    backend = Keyword.get(opts, :backend, Backend)
    limit = Keyword.get(opts, :limit, 50)
    clean_query = String.trim(query)

    # A bare @ browses the root. With a directory prefix, browse just its
    # children instead of filling the menu with every descendant of that path.
    segments = String.split(clean_query, "/")
    parent = segments |> Enum.drop(-1) |> Enum.join("/")
    parent_prefix = if parent == "", do: "", else: String.downcase(parent) <> "/"

    params = %{
      "limit" => limit,
      "include_dirs" => true,
      "include_hidden" => Enum.any?(segments, &String.starts_with?(&1, "."))
    }

    params =
      cond do
        clean_query == "" ->
          Map.put(params, "max_depth", 1)

        parent_prefix != "" ->
          Map.merge(params, %{"query" => clean_query, "max_depth" => min(length(segments), 32)})

        true ->
          Map.put(params, "query", clean_query)
      end

    case backend.list_session_files(session_id, params) do
      {:ok, %{entries: entries}} ->
        q_down = String.downcase(clean_query)

        candidates =
          entries
          |> Enum.reduce([], fn entry, acc ->
            rel = entry_path(entry)
            kind = entry_type(entry)

            cond do
              not is_binary(rel) or rel == "" or has_control_chars?(rel) ->
                acc

              parent_prefix != "" and not String.starts_with?(String.downcase(rel), q_down) ->
                acc

              parent_prefix != "" and
                  String.contains?(
                    String.replace_prefix(String.downcase(rel), parent_prefix, ""),
                    "/"
                  ) ->
                acc

              kind == "dir" ->
                [%{value: rel <> "/", label: rel <> "/", kind: "dir"} | acc]

              kind == "file" ->
                [%{value: rel, label: rel, kind: "file"} | acc]

              true ->
                acc
            end
          end)
          |> Enum.sort_by(fn item ->
            val_down = String.downcase(item.value)

            prefix_rank =
              if(q_down != "" and String.starts_with?(val_down, q_down), do: 0, else: 1)

            {prefix_rank, if(item.kind == "dir", do: 0, else: 1), item.value}
          end)
          |> Enum.uniq_by(& &1.value)
          |> Enum.take(limit)

        # A matching folder already offers a way to reach its descendants.
        # Keep recursive search hits from elsewhere, but don't repeat that subtree.
        matching_dirs =
          for %{kind: "dir", value: path} <- candidates,
              String.starts_with?(String.downcase(path), q_down),
              do: path

        items =
          Enum.reject(candidates, fn %{value: path} ->
            Enum.any?(matching_dirs, &(&1 != path and String.starts_with?(path, &1)))
          end)

        {:ok, items}

      {:error, :not_found} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_lookup_target(env_id, fallback_cwd, prefix, opts) do
    expand_tilde? = Keyword.get(opts, :expand_tilde?, true)
    home = Keyword.get_lazy(opts, :home, &System.user_home/0)

    {display_prefix, lookup_prefix} =
      if expand_tilde? and env_id == "host" and
           (prefix == "~" or String.starts_with?(prefix, "~/")) and
           is_binary(home) and home != "" do
        trimmed_home = String.trim_trailing(home, "/")
        rest = String.replace_prefix(prefix, "~", "")

        if rest == "" do
          {"~/", trimmed_home <> "/"}
        else
          {prefix, trimmed_home <> rest}
        end
      else
        {prefix, prefix}
      end

    {dir, basename} = split_dir_and_basename(lookup_prefix)
    {display_dir, _} = split_dir_and_basename(display_prefix)

    parent =
      cond do
        String.starts_with?(dir, "/") ->
          normalize_posix_path(dir)

        not String.starts_with?(fallback_cwd, "/") ->
          nil

        dir == "" ->
          normalize_posix_path(fallback_cwd)

        true ->
          normalize_posix_path(Path.join(fallback_cwd, dir))
      end

    if is_binary(parent) and parent != "" do
      {:ok, parent, display_dir, basename}
    else
      {:error, {:bad_request, "no absolute base directory for path completion"}}
    end
  end

  defp split_dir_and_basename(str) do
    case :binary.matches(str, "/") do
      [] ->
        {"", str}

      matches ->
        {last_pos, 1} = List.last(matches)
        dir_len = last_pos + 1
        <<dir::binary-size(^dir_len), base::binary>> = str
        {dir, base}
    end
  end

  defp normalize_posix_path(path) do
    expanded = Path.expand(path, "/")
    if expanded == "", do: "/", else: expanded
  end

  defp entry_type(entry) when is_map(entry) do
    Map.get(entry, :type) || Map.get(entry, :kind)
  end

  defp entry_path(entry) when is_map(entry) do
    Map.get(entry, :path) || ""
  end

  defp valid_child_name?(name, base_down) when is_binary(name) do
    name not in ["", ".", ".."] and
      not String.contains?(name, "/") and
      not has_control_chars?(name) and
      String.starts_with?(String.downcase(name), base_down)
  end

  defp valid_child_name?(_, _), do: false

  defp has_control_chars?(str) do
    Regex.match?(~r/[\x00-\x1F\x7F]/u, str)
  end

  defp shell_safe_name?(name) do
    Regex.match?(~r/\A[A-Za-z0-9_\-.+]+\z/, name)
  end
end
