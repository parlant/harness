defmodule H.Storage.File.Migration do
  @moduledoc """
  Idempotent on-disk cleanup migrating pre-workbench `H.Storage.File` session
  directories by stripping legacy `{:session, "workspace"}` document revisions
  and `"workspace"` submission receipts.

  Cold session directories that do not contain legacy workspace records are
  inspected read-only and never rewritten on disk.
  """

  alias H.Storage.File, as: FileStorage
  alias H.Storage.File.Snapshot
  alias H.WorkspaceLayout

  @magic 0x484C4F47
  @frame_version 1
  @legacy_ws_addr %{"scope" => "session", "kind" => "workspace"}

  @doc """
  Scans `<data_dir>/sessions/*` and atomically compacts only session stores that
  contain legacy `{:session, "workspace"}` documents or `"workspace"` submissions.

  Returns `{:ok, %{migrated_count: non_neg_integer(), extracted_layout: map() | nil}}`.
  """
  @spec purge_legacy_workspace_docs(Path.t() | nil) ::
          {:ok, %{migrated_count: non_neg_integer(), extracted_layout: WorkspaceLayout.t() | nil}}
  def purge_legacy_workspace_docs(nil),
    do: {:ok, %{migrated_count: 0, extracted_layout: nil}}

  def purge_legacy_workspace_docs(data_dir) when is_binary(data_dir) do
    sessions_root = Path.join(data_dir, "sessions")

    case File.ls(sessions_root) do
      {:ok, names} ->
        result =
          names
          |> Enum.sort()
          |> Enum.reduce(%{migrated_count: 0, extracted_layout: nil}, fn name, acc ->
            migrate_session_dir(Path.join(sessions_root, name), acc)
          end)

        {:ok, result}

      {:error, _} ->
        {:ok, %{migrated_count: 0, extracted_layout: nil}}
    end
  end

  @doc """
  Inspects and migrates a single session storage directory if it contains legacy
  `{:session, "workspace"}` records. Leaves clean or corrupt directories untouched.
  """
  @spec purge_session_dir(Path.t()) ::
          {:migrated, WorkspaceLayout.t() | nil} | :clean | :skipped
  def purge_session_dir(dir) when is_binary(dir) do
    if File.dir?(dir) do
      case inspect_legacy_workspace(dir) do
        :clean ->
          :clean

        {:dirty, legacy_layout} ->
          case compact_without_workspace(dir) do
            :ok -> {:migrated, legacy_layout}
            {:error, _} -> :skipped
          end
      end
    else
      :clean
    end
  end

  # Private helpers

  defp migrate_session_dir(dir, acc) do
    case purge_session_dir(dir) do
      {:migrated, layout} ->
        %{
          migrated_count: acc.migrated_count + 1,
          extracted_layout: pick_preferred_layout(acc.extracted_layout, layout)
        }

      _ ->
        acc
    end
  end

  defp pick_preferred_layout(current, nil), do: current
  defp pick_preferred_layout(nil, candidate), do: candidate

  defp pick_preferred_layout(current, candidate) do
    default = WorkspaceLayout.default()

    if current == default and candidate != default do
      candidate
    else
      current
    end
  end

  defp inspect_legacy_workspace(dir) do
    {snap_dirty?, snap_seq, snap_layout} = inspect_snapshots(dir)
    {wal_dirty?, wal_layout} = inspect_wal(Path.join(dir, "commit.log"), snap_seq)

    if snap_dirty? or wal_dirty? do
      {:dirty, wal_layout || snap_layout}
    else
      :clean
    end
  end

  defp inspect_snapshots(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.flat_map(fn name ->
          case Regex.run(~r/^snapshot\.(\d+)\.json$/, name) do
            [_, seq_str] -> [{String.to_integer(seq_str), Path.join(dir, name)}]
            _ -> []
          end
        end)
        |> Enum.sort_by(&elem(&1, 0), :desc)
        |> inspect_snapshot_candidates()

      {:error, _} ->
        {false, 0, nil}
    end
  end

  defp inspect_snapshot_candidates([]), do: {false, 0, nil}

  defp inspect_snapshot_candidates([{seq, path} | rest]) do
    with {:ok, bin} <- File.read(path),
         {:ok, %{"seq" => ^seq} = decoded} <- JSON.decode(bin) do
      docs = Map.get(decoded, "docs", [])
      subs = Map.get(decoded, "submissions", [])
      ws_doc_entry = find_legacy_snapshot_doc(docs)
      has_ws_sub? = is_list(subs) and Enum.any?(subs, &(&1["kind"] == "workspace"))
      dirty? = not is_nil(ws_doc_entry) or has_ws_sub?
      layout = extract_snapshot_layout(ws_doc_entry)
      {dirty?, seq, layout}
    else
      _ -> inspect_snapshot_candidates(rest)
    end
  end

  defp find_legacy_snapshot_doc(docs) when is_list(docs) do
    Enum.find(docs, fn
      %{"address" => @legacy_ws_addr} -> true
      _ -> false
    end)
  end

  defp find_legacy_snapshot_doc(_), do: nil

  defp extract_snapshot_layout(%{"revisions" => [%{"value" => doc} | _]}) when is_map(doc) do
    decode_legacy_layout(doc)
  end

  defp extract_snapshot_layout(_), do: nil

  defp inspect_wal(log_path, snap_seq) do
    case File.read(log_path) do
      {:ok, bin} when byte_size(bin) > 0 ->
        scan_wal_frames(bin, snap_seq, false, nil)

      _ ->
        {false, nil}
    end
  end

  defp scan_wal_frames(
         <<@magic::32, @frame_version::8, len::unsigned-big-32, crc32::unsigned-big-32,
           rest::binary>>,
         snap_seq,
         dirty?,
         latest_layout
       )
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), tail::binary>> = rest

    if :erlang.crc32(payload) == crc32 do
      case JSON.decode(payload) do
        {:ok, %{"v" => @frame_version, "batches" => batches}} when is_list(batches) ->
          {next_dirty?, next_layout} =
            inspect_wal_batches(batches, snap_seq, dirty?, latest_layout)

          scan_wal_frames(tail, snap_seq, next_dirty?, next_layout)

        _ ->
          {dirty?, latest_layout}
      end
    else
      {dirty?, latest_layout}
    end
  end

  defp scan_wal_frames(_rest, _snap_seq, dirty?, latest_layout), do: {dirty?, latest_layout}

  defp inspect_wal_batches(batches, snap_seq, dirty?, latest_layout) do
    Enum.reduce(batches, {dirty?, latest_layout}, fn
      %{"seq" => seq, "writes" => writes}, {acc_dirty?, acc_layout}
      when is_integer(seq) and is_list(writes) ->
        inspect_wal_writes(writes, seq > snap_seq, acc_dirty?, acc_layout)

      _other, acc ->
        acc
    end)
  end

  defp inspect_wal_writes(writes, after_snap?, dirty?, latest_layout) do
    Enum.reduce(writes, {dirty?, latest_layout}, fn
      %{"op" => "put_doc", "address" => @legacy_ws_addr, "doc" => doc}, {_d, acc_layout} ->
        next_layout =
          if after_snap?,
            do: decode_legacy_layout(doc) || acc_layout,
            else: acc_layout

        {true, next_layout}

      %{"op" => "retire_doc", "address" => @legacy_ws_addr}, {_d, acc_layout} ->
        {true, if(after_snap?, do: nil, else: acc_layout)}

      %{"op" => "put_submission", "submission" => %{"kind" => "workspace"}}, {_d, acc_layout} ->
        {true, acc_layout}

      _other, acc ->
        acc
    end)
  end

  defp decode_legacy_layout(doc) do
    raw =
      case doc do
        %{"value" => val} when is_map(val) -> val
        val when is_map(val) -> val
        _ -> nil
      end

    with %{} <- raw,
         {:ok, valid} <- WorkspaceLayout.validate(raw) do
      valid
    else
      _ -> nil
    end
  end

  defp compact_without_workspace(dir) do
    with {:ok, {FileStorage, clean_state}} <- FileStorage.open_read_only(dir: dir) do
      write_compacted_snapshot_and_truncate_wal(dir, clean_state)
    end
  end

  defp write_compacted_snapshot_and_truncate_wal(dir, state) do
    tmp_path = Path.join(dir, "snapshot.#{state.seq}.tmp")
    final_path = Path.join(dir, "snapshot.#{state.seq}.json")
    log_path = Path.join(dir, "commit.log")
    json_iodata = JSON.encode_to_iodata!(Snapshot.encode(state))

    with {:ok, snap_fd} <- :file.open(tmp_path, [:raw, :binary, :write]),
         write_res = write_and_sync(snap_fd, json_iodata),
         :ok <- :file.close(snap_fd),
         :ok <- write_res,
         :ok <- File.rename(tmp_path, final_path),
         :ok <- truncate_wal_if_present(log_path) do
      cleanup_old_snapshots(dir, state.seq)
      :ok
    else
      {:error, _} = err ->
        File.rm(tmp_path)
        err
    end
  end

  defp write_and_sync(fd, iodata) do
    with :ok <- :file.write(fd, iodata) do
      :file.sync(fd)
    end
  end

  defp truncate_wal_if_present(log_path) do
    if File.exists?(log_path) do
      with {:ok, fd} <- :file.open(log_path, [:raw, :binary, :read, :write]) do
        res =
          with {:ok, 0} <- :file.position(fd, 0),
               :ok <- :file.truncate(fd) do
            :file.sync(fd)
          end

        :file.close(fd)
        res
      end
    else
      :ok
    end
  end

  defp cleanup_old_snapshots(dir, keep_seq) do
    keep_name = "snapshot.#{keep_seq}.json"

    case File.ls(dir) do
      {:ok, entries} ->
        Enum.each(entries, fn name ->
          if (Regex.match?(~r/^snapshot\.\d+\.json$/, name) and name != keep_name) or
               Regex.match?(~r/^snapshot\.\d+\.tmp$/, name) do
            File.rm(Path.join(dir, name))
          end
        end)

      _ ->
        :ok
    end
  end
end
