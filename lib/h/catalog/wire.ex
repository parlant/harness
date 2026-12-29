defmodule H.Catalog.Wire do
  @moduledoc false

  @default_registry H.Registry
  @valid_attentions ["idle", "running", "sleeping", "retrying", "error", "quarantined"]
  @valid_activity_kinds ["generation", "tool", "user_shell", "compaction", "retry"]
  @max_activity_label_length 120

  @spec wire_session(map(), keyword()) :: map()
  def wire_session(entry, opts \\ []) when is_map(entry) and is_list(opts) do
    entry = H.Catalog.Triage.aggregate_branches(entry)
    status = Map.get(entry, :status) || "ok"
    env_id = Map.get(entry, :env_id) || "host"
    archived = status == "archived" or Map.get(entry, :archived) == true
    registry = Keyword.get(opts, :registry, @default_registry)

    attention =
      cond do
        status == "quarantined" -> "quarantined"
        archived -> "archived"
        true -> normalize_attention(Map.get(entry, :attention), status)
      end

    needs_attention =
      if archived do
        false
      else
        case Map.fetch(entry, :needs_attention) do
          {:ok, val} when is_boolean(val) -> val
          _ -> attention not in ["running", "sleeping", "retrying"]
        end
      end

    branches =
      for branch <- entry[:branches] || [], status != "quarantined" do
        %{
          id: to_string(branch.id),
          attention: if(archived or branch.archived, do: "archived", else: branch.attention),
          activity_label: if(archived or branch.archived, do: nil, else: branch.activity_label),
          needs_attention: not archived and not branch.archived and branch.needs_attention,
          title: branch.title,
          archived: archived or branch.archived
        }
      end

    %{
      session_id: entry.session_id,
      title: Map.get(entry, :title),
      tags: Map.get(entry, :tags, []),
      env_id: env_id,
      harness_id: Map.get(entry, :harness_id) || "coding",
      cwd: entry.cwd,
      root_conversation_id: to_string(Map.get(entry, :root_conversation_id) || 1),
      resume_conversation_id:
        (Enum.find(branches, &(not &1.archived)) || List.first(branches) || %{})[:id],
      branches: branches,
      parent: wire_parent(Map.get(entry, :parent)),
      role: Map.get(entry, :role),
      created_at: entry.created_at,
      updated_at: entry.updated_at,
      active: Map.get(entry, :active) == true,
      attention: attention,
      activity_kind: normalize_activity_kind(Map.get(entry, :activity_kind)),
      activity_label: sanitize_activity_label(Map.get(entry, :activity_label)),
      queued_count: normalize_queued_count(Map.get(entry, :queued_count)),
      needs_attention: needs_attention,
      archived: archived,
      loaded:
        case Keyword.fetch(opts, :loaded_ids) do
          {:ok, loaded_ids} -> MapSet.member?(loaded_ids, entry.session_id)
          :error -> session_loaded?(registry, entry.session_id)
        end,
      cwd_exists:
        case Keyword.fetch(opts, :cwd_cache) do
          {:ok, cwd_cache} -> Map.get(cwd_cache, {env_id, entry.cwd}, true)
          :error -> cwd_exists?(env_id, entry.cwd)
        end,
      next_wake_at: Map.get(entry, :next_wake_at),
      status: status
    }
  end

  @spec wire_sessions([map()], keyword()) :: [map()]
  def wire_sessions(entries, opts \\ [])

  def wire_sessions([], _opts), do: []

  def wire_sessions(entries, opts) when is_list(entries) and is_list(opts) do
    registry = Keyword.get(opts, :registry, @default_registry)
    loaded_ids = loaded_session_ids(registry)

    cwd_cache =
      Enum.reduce(entries, %{}, fn entry, acc ->
        key = {Map.get(entry, :env_id) || "host", entry.cwd}

        if Map.has_key?(acc, key) do
          acc
        else
          {env_id, cwd} = key
          Map.put(acc, key, cwd_exists?(env_id, cwd))
        end
      end)

    wire_opts =
      opts
      |> Keyword.put(:loaded_ids, loaded_ids)
      |> Keyword.put(:cwd_cache, cwd_cache)

    Enum.map(entries, &wire_session(&1, wire_opts))
  end

  @spec sanitize_activity_label(term()) :: nil | String.t()
  def sanitize_activity_label(nil), do: nil

  def sanitize_activity_label(val) when is_binary(val) do
    val
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      str -> String.slice(str, 0, @max_activity_label_length)
    end
  end

  def sanitize_activity_label(_), do: nil

  def wire_parent(nil), do: nil

  def wire_parent(p) when is_map(p) do
    %{
      session_id: p.session_id,
      conversation_id: to_string(p.conversation_id || 1),
      at_entry_id: if(p.at_entry_id, do: to_string(p.at_entry_id), else: nil),
      task_id: if(p.task_id, do: to_string(p.task_id), else: nil),
      depth: p.depth || 1
    }
    |> Map.merge(Map.take(p, [:env_id, :cwd]))
  end

  def wire_parent_string_keys(nil), do: nil

  def wire_parent_string_keys(p) when is_map(p) do
    Map.new(wire_parent(p), fn {key, value} -> {Atom.to_string(key), value} end)
  end

  def normalize_attention(_val, "quarantined"), do: "quarantined"
  def normalize_attention(_val, "archived"), do: "archived"
  def normalize_attention(val, _status) when val in @valid_attentions, do: val
  def normalize_attention(_val, _status), do: "idle"

  def normalize_activity_kind(val) when val in @valid_activity_kinds, do: val
  def normalize_activity_kind(_), do: nil

  def normalize_queued_count(val) when is_integer(val) and val >= 0, do: val
  def normalize_queued_count(_), do: 0

  def broadcast_upsert(pubsub, registry, seq, entry) do
    if has_catalog_subscribers?(pubsub) do
      payload =
        %{
          "version" => 1,
          "seq" => seq,
          "type" => "upsert",
          "session" => wire_session(entry, registry: registry)
        }
        |> JSON.encode_to_iodata!()
        |> IO.iodata_to_binary()

      Registry.dispatch(pubsub, :catalog, fn entries ->
        for {pid, _} <- entries do
          send(pid, {:catalog_frame, seq, payload})
        end
      end)
    end
  end

  def broadcast_removed(pubsub, seq, session_id) do
    if has_catalog_subscribers?(pubsub) do
      payload =
        %{
          "version" => 1,
          "seq" => seq,
          "type" => "removed",
          "session_id" => session_id
        }
        |> JSON.encode_to_iodata!()
        |> IO.iodata_to_binary()

      Registry.dispatch(pubsub, :catalog, fn entries ->
        for {pid, _} <- entries do
          send(pid, {:catalog_frame, seq, payload})
        end
      end)
    end
  end

  defp loaded_session_ids(registry) when is_atom(registry) and not is_nil(registry) do
    if Process.whereis(registry) != nil do
      try do
        registry
        |> Registry.select([{{{:session, :"$1"}, :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
        |> Enum.reduce(MapSet.new(), fn
          {sid, pid}, acc when is_binary(sid) and is_pid(pid) ->
            if Process.alive?(pid), do: MapSet.put(acc, sid), else: acc

          _, acc ->
            acc
        end)
      rescue
        ArgumentError -> MapSet.new()
      catch
        :exit, _ -> MapSet.new()
      end
    else
      MapSet.new()
    end
  end

  defp loaded_session_ids(_registry), do: MapSet.new()

  defp session_loaded?(registry, session_id)
       when is_atom(registry) and not is_nil(registry) and is_binary(session_id) do
    if Process.whereis(registry) != nil do
      try do
        case Registry.lookup(registry, {:session, session_id}) do
          [{pid, _}] -> is_pid(pid) and Process.alive?(pid)
          _ -> false
        end
      rescue
        ArgumentError -> false
      catch
        :exit, _ -> false
      end
    else
      false
    end
  end

  defp session_loaded?(_registry, _session_id), do: false

  defp cwd_exists?("host", cwd) when is_binary(cwd),
    do: H.ExecutionEnv.Host.FileSystem.dir?(cwd)

  defp cwd_exists?(_env_id, _cwd), do: true

  defp has_catalog_subscribers?(pubsub) when is_atom(pubsub) and not is_nil(pubsub) do
    Process.whereis(pubsub) != nil and Registry.lookup(pubsub, :catalog) != []
  rescue
    ArgumentError -> false
  end

  defp has_catalog_subscribers?(_pubsub), do: false
end
