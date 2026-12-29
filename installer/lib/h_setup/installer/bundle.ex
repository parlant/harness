defmodule HSetup.Installer.Bundle do
  @moduledoc false

  alias HSetup.Installer.Service

  @spec install_tarball(binary(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def install_tarball(tarball_bin, tarball, os, opts) do
    log = Map.get(opts, :log, fn _ -> :ok end)
    prefix = Path.expand(opts.prefix)
    bin_dir = Path.expand(opts.bin_dir)
    data_dir = Path.expand(opts.data_dir)
    releases_dir = Path.join(prefix, "releases")
    current_link = Path.join(prefix, "current")

    with :ok <- check_not_non_symlink(current_link),
         :ok <- check_not_non_symlink(Path.join(bin_dir, "hi")),
         :ok <- check_not_non_symlink(Path.join(bin_dir, "hi-import")),
         :ok <- check_not_non_symlink(Path.join(bin_dir, "hi-mcp")) do
      with_temp_dir(fn tmp_dir ->
        extract_dir = Path.join(tmp_dir, "extract")
        File.mkdir_p!(extract_dir)

        with :ok <- safe_extract_tar_gz(tarball_bin, extract_dir),
             {:ok, bundle_src} <- locate_bundle_root(extract_dir),
             :ok <- validate_bundle(bundle_src),
             :ok <- File.mkdir_p(releases_dir),
             :ok <- File.mkdir_p(bin_dir),
             _ <- File.chmod(prefix, 0o700) do
          previous_release = read_current_target(current_link, prefix)
          release_id = make_release_id(tarball)
          dest = Path.join(releases_dir, release_id)

          with :ok <- move_directory(bundle_src, dest),
               :ok <- atomic_switch_symlink(current_link, Path.join("releases", release_id)),
               :ok <-
                 atomic_switch_symlink(
                   Path.join(bin_dir, "hi"),
                   Path.join(current_link, "bin/hi")
                 ),
               :ok <- maybe_link_import(dest, current_link, bin_dir),
               :ok <- maybe_link_mcp(dest, current_link, bin_dir),
               :ok <-
                 Service.maybe_setup(
                   if(opts.service, do: :install_service, else: :skip_service),
                   os,
                   current_link,
                   data_dir,
                   log
                 ) do
            log.("Installed #{release_id} -> #{current_link}")

            if previous_release do
              log.("Previous release retained: #{previous_release}")
            end

            {:ok,
             %{
               release_id: release_id,
               release_dir: dest,
               current_link: current_link,
               previous_release: previous_release,
               bin_dir: bin_dir
             }}
          end
        end
      end)
    end
  end

  defp safe_extract_tar_gz(tarball_bin, extract_dir) do
    case :erl_tar.table({:binary, tarball_bin}, [:compressed, :verbose]) do
      {:ok, entries} ->
        with :ok <- validate_tar_entries(entries) do
          case :erl_tar.extract({:binary, tarball_bin}, [
                 :compressed,
                 {:cwd, String.to_charlist(extract_dir)}
               ]) do
            :ok -> validate_extracted_symlinks(extract_dir)
            {:error, reason} -> {:error, "failed to extract archive: #{inspect(reason)}"}
          end
        end

      {:error, reason} ->
        {:error, "failed to inspect archive: #{inspect(reason)}"}
    end
  end

  defp validate_tar_entries(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      {name_chars, type, _size, _mtime, _mode, _uid, _gid} = entry
      name = List.to_string(name_chars)

      cond do
        String.starts_with?(name, "/") ->
          {:halt, {:error, "archive contains absolute path: #{name}"}}

        ".." in Path.split(name) ->
          {:halt, {:error, "archive contains path traversal entry: #{name}"}}

        type not in [:regular, :directory, :symlink] ->
          {:halt, {:error, "archive contains unsupported entry type #{inspect(type)}: #{name}"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_extracted_symlinks(extract_dir) do
    canonical_root = Path.expand(extract_dir)
    root_prefix = canonical_root <> "/"

    extract_dir
    |> walk_paths()
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case File.read_link(path) do
        {:ok, target} ->
          cond do
            Path.type(target) == :absolute ->
              {:halt, {:error, "archive contains absolute symlink: #{path} -> #{target}"}}

            not symlink_within_root?(path, target, canonical_root, root_prefix) ->
              {:halt, {:error, "archive contains escaping symlink: #{path} -> #{target}"}}

            true ->
              {:cont, :ok}
          end

        {:error, _} ->
          {:cont, :ok}
      end
    end)
  end

  defp symlink_within_root?(link_path, target, canonical_root, root_prefix) do
    resolved = Path.expand(target, Path.dirname(link_path))
    resolved == canonical_root or String.starts_with?(resolved, root_prefix)
  end

  defp walk_paths(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          full = Path.join(dir, entry)

          case File.lstat(full) do
            {:ok, %File.Stat{type: :directory}} -> [full | walk_paths(full)]
            {:ok, _} -> [full]
            {:error, _} -> []
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp locate_bundle_root(extract_dir) do
    if File.regular?(Path.join(extract_dir, "bin/hi")) do
      {:ok, extract_dir}
    else
      case File.ls(extract_dir) do
        {:ok, entries} ->
          dirs = Enum.filter(entries, &File.dir?(Path.join(extract_dir, &1)))

          case dirs do
            [single] ->
              candidate = Path.join(extract_dir, single)

              if File.regular?(Path.join(candidate, "bin/hi")),
                do: {:ok, candidate},
                else: {:error, "downloaded archive does not contain bin/hi"}

            _ ->
              {:error, "downloaded archive does not contain a valid Harness bundle root"}
          end

        {:error, reason} ->
          {:error, "failed to inspect extracted archive: #{inspect(reason)}"}
      end
    end
  end

  defp validate_bundle(bundle_dir) do
    required_execs = ["bin/hi", "bin/h-daemon"]
    start_erl = Path.join(bundle_dir, "releases/start_erl.data")

    cond do
      not File.regular?(start_erl) ->
        {:error, "downloaded archive is missing releases/start_erl.data"}

      not Enum.all?(required_execs, &executable_file?(Path.join(bundle_dir, &1))) ->
        {:error, "downloaded archive is missing executable bin/hi or bin/h-daemon"}

      true ->
        validate_optional_manifest(bundle_dir)
    end
  end

  defp validate_optional_manifest(bundle_dir) do
    manifest = Path.join(bundle_dir, "BUILD_MANIFEST.json")

    if File.regular?(manifest) do
      case File.read(manifest) do
        {:ok, bin} ->
          case JSON.decode(bin) do
            {:ok, %{}} -> :ok
            {:ok, _} -> {:error, "BUILD_MANIFEST.json is not a JSON object"}
            {:error, _} -> {:error, "BUILD_MANIFEST.json is not valid JSON"}
          end

        {:error, reason} ->
          {:error, "failed to read BUILD_MANIFEST.json: #{inspect(reason)}"}
      end
    else
      :ok
    end
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp check_not_non_symlink(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} -> :ok
      {:ok, _} -> {:error, "refusing to replace existing non-symlink: #{path}"}
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, "cannot inspect #{path}: #{inspect(reason)}"}
    end
  end

  defp read_current_target(current_link, prefix) do
    case File.read_link(current_link) do
      {:ok, target} -> Path.expand(target, prefix)
      {:error, _} -> nil
    end
  end

  defp make_release_id(tarball) do
    stem = String.replace_suffix(tarball, ".tar.gz", "")
    {{y, mo, d}, {h, mi, s}} = :calendar.universal_time()

    ts =
      :io_lib.format("~4..0B~2..0B~2..0B~2..0B~2..0B~2..0B", [y, mo, d, h, mi, s])
      |> IO.iodata_to_binary()

    rand = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "#{stem}-#{ts}-#{rand}"
  end

  defp move_directory(src, dest) do
    case File.rename(src, dest) do
      :ok ->
        :ok

      {:error, :exdev} ->
        case File.cp_r(src, dest) do
          {:ok, _} -> :ok
          {:error, reason, file} -> {:error, "failed copying #{file}: #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, "failed moving bundle to #{dest}: #{inspect(reason)}"}
    end
  end

  defp atomic_switch_symlink(link_path, target) do
    parent = Path.dirname(link_path)
    rand = :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)
    stage = Path.join(parent, ".current-#{rand}")

    with :ok <- File.ln_s(target, stage) do
      case File.rename(stage, link_path) do
        :ok ->
          :ok

        {:error, reason} ->
          File.rm(stage)
          {:error, "failed to switch symlink #{link_path}: #{inspect(reason)}"}
      end
    else
      {:error, reason} -> {:error, "failed to stage symlink #{stage}: #{inspect(reason)}"}
    end
  end

  defp maybe_link_import(dest, current_link, bin_dir) do
    if executable_file?(Path.join(dest, "bin/hi-import")) do
      atomic_switch_symlink(
        Path.join(bin_dir, "hi-import"),
        Path.join(current_link, "bin/hi-import")
      )
    else
      :ok
    end
  end

  defp maybe_link_mcp(dest, current_link, bin_dir) do
    if executable_file?(Path.join(dest, "bin/hi-mcp")) do
      atomic_switch_symlink(Path.join(bin_dir, "hi-mcp"), Path.join(current_link, "bin/hi-mcp"))
    else
      :ok
    end
  end

  defp with_temp_dir(fun) do
    base = System.tmp_dir!()
    rand = :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)
    dir = Path.join(base, "h-setup-#{rand}")
    File.mkdir_p!(dir)

    try do
      fun.(dir)
    after
      File.rm_rf(dir)
    end
  end
end
