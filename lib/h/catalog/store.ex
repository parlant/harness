defmodule H.Catalog.Store do
  @moduledoc false

  alias H.Catalog.{Triage, Wire}
  alias H.Schema

  def load_sessions!(file_path) do
    case File.read(file_path) do
      {:ok, raw} ->
        decoded = JSON.decode!(raw)
        sessions = Map.get(decoded, "sessions", [])

        Map.new(sessions, fn raw_entry ->
          entry = decode_entry(raw_entry)
          {entry.session_id, entry}
        end)

      {:error, :enoent} ->
        %{}
    end
  end

  def persist_entries!(file_path, entries) do
    payload =
      %{
        "version" => 1,
        "sessions" => entries |> Map.values() |> Enum.sort_by(& &1.session_id)
      }
      |> JSON.encode_to_iodata!()
      |> IO.iodata_to_binary()

    tmp_path = "#{file_path}.tmp.#{System.unique_integer([:positive])}"
    {:ok, fd} = :file.open(tmp_path, [:write, :raw, :binary])

    try do
      :ok = :file.write(fd, payload)
      :ok = :file.sync(fd)
    after
      :ok = :file.close(fd)
    end

    File.chmod!(tmp_path, 0o600)
    File.rename!(tmp_path, file_path)
  end

  defp decode_entry(raw) when is_map(raw) do
    status = Map.get(raw, "status", "ok")
    attention = Wire.normalize_attention(Map.get(raw, "attention"), status)
    archived = status == "archived" or Map.get(raw, "archived", false) == true

    needs_attention =
      if archived do
        false
      else
        case Map.fetch(raw, "needs_attention") do
          {:ok, val} when is_boolean(val) -> val
          _ -> attention not in ["running", "sleeping", "retrying"]
        end
      end

    %{
      session_id: Map.fetch!(raw, "session_id"),
      title: Map.get(raw, "title"),
      tags: Map.get(raw, "tags", []),
      env_id: non_empty_or_default(Map.get(raw, "env_id"), "host"),
      cwd: Map.fetch!(raw, "cwd"),
      harness_id: non_empty_or_default(Map.get(raw, "harness_id"), "coding"),
      root_conversation_id: Map.get(raw, "root_conversation_id", 1),
      branches:
        case Triage.validate_branches(Map.get(raw, "branches")) do
          {:ok, branches} -> branches
          :ignore -> nil
        end,
      parent: decode_parent(Map.get(raw, "parent")),
      role: decode_role(Map.get(raw, "role")),
      created_at: Map.fetch!(raw, "created_at"),
      updated_at: Map.fetch!(raw, "updated_at"),
      active: Map.get(raw, "active", false),
      attention: attention,
      activity_kind: Wire.normalize_activity_kind(Map.get(raw, "activity_kind")),
      activity_label: Wire.sanitize_activity_label(Map.get(raw, "activity_label")),
      queued_count: Wire.normalize_queued_count(Map.get(raw, "queued_count")),
      needs_attention: needs_attention,
      archived: archived,
      next_wake_at: Map.get(raw, "next_wake_at"),
      status: status,
      archive: decode_archive(raw["archive"]),
      quarantine_reason: Map.get(raw, "quarantine_reason"),
      pending_edits: Map.get(raw, "pending_edits", []),
      applied_edit_rev: Map.get(raw, "applied_edit_rev", 0)
    }
  end

  defp decode_parent(nil), do: nil

  defp decode_parent(raw) when is_map(raw) do
    case Schema.validate_session_id(Map.get(raw, "session_id")) do
      {:ok, sid} ->
        %{
          session_id: sid,
          conversation_id: decode_pos_int(Map.get(raw, "conversation_id"), 1),
          at_entry_id: decode_optional_pos_int(Map.get(raw, "at_entry_id")),
          task_id: decode_optional_pos_int(Map.get(raw, "task_id")),
          depth: decode_pos_int(Map.get(raw, "depth"), 1)
        }
        |> Map.merge(decode_parent_workspace(raw))

      {:error, _} ->
        nil
    end
  end

  defp decode_parent(_), do: nil

  defp decode_pos_int(val, default) do
    case Schema.parse_pos_int(val) do
      {:ok, n} -> n
      {:error, _} -> default
    end
  end

  defp decode_optional_pos_int(nil), do: nil

  defp decode_optional_pos_int(val) do
    case Schema.parse_pos_int(val) do
      {:ok, n} -> n
      {:error, _} -> nil
    end
  end

  defp decode_role(val) do
    case Schema.normalize_role(val) do
      {:ok, role} -> role
      {:error, _} -> nil
    end
  end

  defp decode_parent_workspace(raw) do
    case Schema.validate_map(Map.reject(raw, fn {_key, value} -> is_nil(value) end), [
           {:env_id, :non_empty_string},
           {:cwd, :abs_path}
         ]) do
      {:ok, workspace} -> workspace
      {:error, _} -> %{}
    end
  end

  defp decode_archive(%{
         "source" => source,
         "source_id" => id,
         "revision" => revision,
         "size" => size,
         "generation" => gen
       }) do
    %{source: source, source_id: id, revision: revision, size: size, generation: gen}
  end

  defp decode_archive(nil), do: nil

  defp non_empty_or_default(val, _default) when is_binary(val) and val != "", do: val
  defp non_empty_or_default(_val, default), do: default
end
