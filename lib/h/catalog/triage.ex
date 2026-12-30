defmodule H.Catalog.Triage do
  @moduledoc false

  alias H.Catalog.{DirectoryIndex, Wire}
  alias H.Schema

  @worker_fields [
    :title,
    :active,
    :attention,
    :activity_kind,
    :activity_label,
    :queued_count,
    :needs_attention,
    :next_wake_at,
    :branches,
    :updated_at,
    :applied_edit_rev
  ]

  @runtime_change_fields [
    :title,
    :active,
    :attention,
    :activity_kind,
    :activity_label,
    :queued_count,
    :needs_attention,
    :archived,
    :next_wake_at,
    :branches,
    :applied_edit_rev
  ]

  @valid_attentions ["idle", "running", "sleeping", "retrying", "error", "quarantined"]
  @valid_activity_kinds ["generation", "tool", "user_shell", "compaction", "retry"]
  @processing_attentions ~w(running sleeping retrying)
  @branch_schema {:list,
                  {:map,
                   [
                     {:id, :pos_int, required: true},
                     {:attention, {:enum, ~w(idle running sleeping retrying error)},
                      required: true},
                     {:activity_label, :string, nullable: true, default: nil},
                     {:needs_attention, :boolean, default: false},
                     {:title, :title, nullable: true, default: nil},
                     {:archived, :boolean, default: false}
                   ]}}

  def validate_put_attrs(attrs) do
    with {:ok, base} <-
           Schema.validate_map(attrs, [
             {:session_id, :session_id, required: true},
             {:env_id, :non_empty_string, default: "host"},
             {:harness_id, :non_empty_string, default: "coding"},
             {:cwd, :string, required: true},
             {:title, :title, nullable: true},
             {:parent,
              {:map,
               [
                 {:session_id, :session_id, required: true},
                 {:conversation_id, :pos_int, default: 1},
                 {:at_entry_id, :pos_int, nullable: true, default: nil},
                 {:task_id, :pos_int, nullable: true, default: nil},
                 {:depth, :pos_int, default: 1},
                 {:env_id, :non_empty_string},
                 {:cwd, :abs_path}
               ]}, nullable: true},
             {:role, :role, nullable: true},
             {:tags, :session_tags},
             {:root_conversation_id, :pos_int},
             {:created_at, :int},
             {:updated_at, :int},
             {:active, :boolean},
             {:attention, {:enum, @valid_attentions}},
             {:activity_kind, {:enum, @valid_activity_kinds}, nullable: true},
             {:activity_label, :string, nullable: true, cast: &Wire.sanitize_activity_label/1},
             {:queued_count, {:int, min: 0}},
             {:needs_attention, :boolean},
             {:archived, :boolean},
             {:next_wake_at, :int, nullable: true},
             {:status, {:enum, ["ok", "quarantined", "archived"]}},
             {:quarantine_reason, :string, nullable: true},
             {:pending_edits, {:list, :any}},
             {:applied_edit_rev, :int}
           ]),
         :ok <- validate_parent_not_self(base),
         {:ok, normalized_cwd} <-
           DirectoryIndex.validate_and_normalize_cwd(base.env_id, base.cwd) do
      {:ok, %{base | cwd: normalized_cwd}}
    end
  end

  def build_entry(nil, validated, now) do
    status = Map.get(validated, :status, "ok")
    archived = status == "archived" or Map.get(validated, :archived, false) == true

    needs_attention =
      if archived do
        false
      else
        Map.get(validated, :needs_attention, true) == true
      end

    %{
      session_id: validated.session_id,
      title: Map.get(validated, :title, nil),
      tags: Map.get(validated, :tags, []),
      env_id: Map.get(validated, :env_id, "host"),
      cwd: validated.cwd,
      harness_id: Map.get(validated, :harness_id, "coding"),
      root_conversation_id: Map.get(validated, :root_conversation_id, 1),
      branches: [],
      parent: Map.get(validated, :parent, nil),
      role: Map.get(validated, :role, nil),
      created_at: Map.get(validated, :created_at, now),
      updated_at: Map.get(validated, :updated_at, now),
      active: Map.get(validated, :active, false),
      attention: Map.get(validated, :attention, "idle"),
      activity_kind: Map.get(validated, :activity_kind, nil),
      activity_label: Map.get(validated, :activity_label, nil),
      queued_count: Map.get(validated, :queued_count, 0),
      needs_attention: needs_attention,
      archived: archived,
      next_wake_at: Map.get(validated, :next_wake_at, nil),
      status: status,
      archive: nil,
      quarantine_reason: Map.get(validated, :quarantine_reason, nil),
      pending_edits: Map.get(validated, :pending_edits, []),
      applied_edit_rev: Map.get(validated, :applied_edit_rev, 0)
    }
    |> enforce_status_attention()
    |> enforce_archived_triage()
  end

  def build_entry(existing, validated, now) do
    # `parent` and `role` are immutable once written on an existing entry.
    mutable_updates = Map.drop(validated, [:parent, :role])

    existing
    |> Map.put_new(:parent, nil)
    |> Map.put_new(:role, nil)
    |> Map.merge(mutable_updates)
    |> enforce_status_attention()
    |> enforce_archived_triage()
    |> maybe_stamp_updated_at(validated, now)
  end

  def prepare_publish_archive(entries, attrs) do
    existing = entries[attrs.session_id]
    old = existing && existing.archive
    source = attrs.archive

    cond do
      existing && is_nil(old) ->
        {:error, {:conflict, "session ID is already in use"}}

      old && {old.source, old.source_id} != {source.source, source.source_id} ->
        {:error, {:conflict, "archive source does not match"}}

      old && {source.revision, source.size} == {old.revision, old.size} ->
        {:unchanged, "unchanged"}

      old && {source.revision, source.size} < {old.revision, old.size} ->
        {:unchanged, "stale"}

      true ->
        gen = if old, do: old.generation + 1, else: 1

        merged_attrs =
          Map.merge(attrs, %{
            status: "archived",
            archived: true,
            needs_attention: false,
            harness_id: source.source
          })

        case validate_put_attrs(merged_attrs) do
          {:ok, validated} ->
            entry = build_entry(nil, validated, attrs.updated_at)
            tags = if existing, do: existing.tags, else: entry.tags
            entry = %{entry | archive: Map.put(source, :generation, gen), tags: tags}
            {:stage, entry, gen, old}

          {:error, reason} when is_binary(reason) ->
            {:error, {:bad_request, reason}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def validate_branches([]), do: {:ok, []}

  def validate_branches(branches) do
    with {:ok, %{branches: branches}} <-
           Schema.validate_map(%{branches: branches}, branches: @branch_schema),
         [_ | _] <- branches,
         true <- Enum.uniq_by(branches, & &1.id) == branches do
      {:ok,
       for(branch <- branches, do: Map.update!(branch, :activity_label, &sanitize_branch_label/1))}
    else
      _ -> :ignore
    end
  end

  def apply_runtime(existing, runtime_fields, now) do
    updates = extract_runtime_fields(runtime_fields, existing.status)
    explicit_needs_attention? = Map.has_key?(updates, :needs_attention)

    candidate =
      existing
      |> Map.merge(updates)
      |> enforce_status_attention()
      |> apply_runtime_triage_transitions(existing, explicit_needs_attention?)
      |> merge_branch_triage(existing, updates)
      |> preserve_legacy_branch_dismissal(existing)
      |> aggregate_branches()

    if runtime_changed?(existing, candidate) do
      updated =
        if Map.has_key?(updates, :updated_at),
          do: candidate,
          else: %{candidate | updated_at: now}

      {:changed, updated}
    else
      :unchanged
    end
  end

  def backfill_entries(entries, summaries) do
    for {sid, reported} <- summaries,
        %{status: "ok", active: false, branches: nil} = entry <- [entries[sid]],
        {:ok, branches} <- [validate_branches(reported)] do
      # A concurrent coordinator report replaces the nil marker, so its live
      # projection wins over this read-only bootstrap snapshot.
      entry
      |> merge_branch_triage(entry, %{branches: branches})
      |> preserve_legacy_branch_dismissal(entry)
      |> aggregate_branches()
    end
  end

  def quarantine_entry(existing, reason, now) do
    normalized_reason = normalize_reason(reason)

    candidate = %{
      existing
      | status: "quarantined",
        active: false,
        attention: "quarantined",
        activity_kind: nil,
        activity_label: Wire.sanitize_activity_label(normalized_reason),
        needs_attention: true,
        archived: false,
        quarantine_reason: normalized_reason
    }

    if entry_changed?(existing, candidate) do
      {:changed, %{candidate | updated_at: now}}
    else
      :unchanged
    end
  end

  def set_triage(entries, session_id, attrs, now) do
    with {:ok, updates} <-
           Schema.validate_map(attrs, [{:needs_attention, :boolean}, {:tags, :session_tags}]),
         :ok <- ensure_non_empty_triage(updates),
         {:ok, existing} <- fetch_entry(entries, session_id),
         :ok <- ensure_triage_allowed(existing, updates) do
      candidate =
        existing
        |> Map.merge(updates)
        |> propagate_branch_triage(updates[:needs_attention])
        |> mark_visible_branches_for_attention(updates[:needs_attention])
        |> maybe_unarchive_for_attention(updates[:needs_attention])
        |> aggregate_branches()

      if entry_changed?(existing, candidate) do
        {:ok, {:changed, Map.put(candidate, :updated_at, now)}}
      else
        {:ok, {:unchanged, existing}}
      end
    end
  end

  def set_branch_triage(entries, session_id, cid, attrs, now) do
    with {:ok, changes} <-
           Schema.validate_map(attrs, [
             {:title, :title, nullable: true},
             {:archived, :boolean},
             {:needs_attention, :boolean}
           ]),
         :ok <- ensure_branch_changes(changes),
         {:ok, existing} <- fetch_entry(entries, session_id),
         :ok <- branch_edit_allowed(existing, changes),
         {:ok, branch} <- find_branch(existing, cid),
         :ok <- branch_archive_allowed(branch, changes) do
      source_branches = if existing.branches == [], do: [branch], else: existing.branches

      branches =
        Enum.map(source_branches, fn row ->
          if row.id == cid do
            row
            |> Map.merge(changes)
            |> reconcile_branch_triage(changes)
          else
            row
          end
        end)

      candidate =
        %{
          existing
          | branches: branches,
            archived: existing.archived and changes[:archived] != false
        }
        |> aggregate_branches()

      if entry_changed?(existing, candidate) do
        {:ok, {:changed, %{candidate | updated_at: now}}}
      else
        {:ok, {:unchanged, existing}}
      end
    end
  end

  def set_archived(entries, session_id, archived?, opts, now) do
    case Map.fetch(entries, session_id) do
      :error ->
        {:error, :not_found}

      {:ok, %{status: "archived"} = existing} ->
        if archived? do
          {:ok, {:unchanged, existing}}
        else
          {:error, {:conflict, "session is archived"}}
        end

      {:ok, existing} ->
        candidate = build_archived_candidate(existing, archived?, opts) |> aggregate_branches()

        if entry_changed?(existing, candidate) do
          {:ok, {:changed, %{candidate | updated_at: now}}}
        else
          {:ok, {:unchanged, existing}}
        end
    end
  end

  # Branch tips rank the displayed attention, not session work ownership.
  # Runtime active/next_wake_at include work that may not belong to a visible
  # tip; dropping either would skip recovery or hide a scheduled wake. An
  # archived tip contributes neither displayed activity nor attention.
  def aggregate_branches(%{status: "quarantined"} = entry), do: entry
  def aggregate_branches(%{status: "archived"} = entry), do: entry

  def aggregate_branches(%{branches: branches} = entry)
      when is_list(branches) and branches != [] do
    if entry.archived do
      %{
        entry
        | active: false,
          attention: "idle",
          activity_kind: nil,
          activity_label: nil,
          needs_attention: false,
          next_wake_at: nil
      }
    else
      visible = Enum.reject(branches, & &1.archived)
      tip = Enum.min_by(visible, &branch_priority/1, fn -> nil end)
      attention = if tip, do: tip.attention, else: "idle"
      label = if tip, do: tip.activity_label, else: nil

      active = entry.active or Enum.any?(visible, &(&1.attention in @processing_attentions))

      %{
        entry
        | active: active,
          attention: attention,
          activity_label: label,
          activity_kind:
            if(entry.attention == attention and entry.activity_label == label,
              do: entry.activity_kind,
              else: nil
            ),
          next_wake_at: entry.next_wake_at,
          needs_attention: Enum.any?(visible, & &1.needs_attention)
      }
    end
  end

  def aggregate_branches(entry), do: entry

  defp branch_priority(%{attention: attention, id: id}) do
    rank =
      case attention do
        "running" -> 0
        "retrying" -> 1
        "sleeping" -> 2
        "error" -> 3
        _ -> 4
      end

    {rank, id}
  end

  defp build_archived_candidate(existing, true, _opts) do
    existing = propagate_branch_triage(existing, false)

    {next_attention, next_kind, next_label} =
      if existing.attention in @processing_attentions do
        {"idle", nil, nil}
      else
        {existing.attention, existing.activity_kind, existing.activity_label}
      end

    %{
      existing
      | archived: true,
        needs_attention: false,
        active: false,
        attention: next_attention,
        activity_kind: next_kind,
        activity_label: next_label
    }
    |> enforce_status_attention()
  end

  defp build_archived_candidate(existing, false, opts) do
    next_needs_attention =
      case Keyword.fetch(opts, :needs_attention) do
        {:ok, val} when is_boolean(val) -> val
        _ -> existing.needs_attention
      end

    %{
      existing
      | archived: false,
        needs_attention: next_needs_attention
    }
    |> mark_visible_branches_for_attention(Keyword.get(opts, :needs_attention))
  end

  defp reconcile_branch_triage(updated, changes) do
    cond do
      changes[:needs_attention] == true -> %{updated | archived: false}
      updated.archived -> %{updated | needs_attention: false}
      true -> updated
    end
  end

  defp ensure_branch_changes(changes) when map_size(changes) > 0, do: :ok
  defp ensure_branch_changes(_), do: {:error, "expected title, archived or needs_attention"}

  defp branch_edit_allowed(%{status: "archived"}, _changes),
    do: {:error, {:conflict, "session is archived"}}

  defp branch_edit_allowed(%{status: "quarantined"}, _changes),
    do: {:error, {:conflict, "session is quarantined"}}

  defp branch_edit_allowed(%{archived: true}, %{archived: false}), do: :ok

  defp branch_edit_allowed(%{archived: true}, _changes),
    do: {:error, {:conflict, "session is archived"}}

  defp branch_edit_allowed(_, _changes), do: :ok

  defp find_branch(%{branches: []} = entry, cid), do: find_root_branch(entry, cid)

  defp find_branch(%{branches: branches}, cid) when is_list(branches) do
    case Enum.find(branches, &(&1.id == cid)) do
      nil -> {:error, :not_found}
      branch -> {:ok, branch}
    end
  end

  defp find_branch(entry, cid), do: find_root_branch(entry, cid)

  defp find_root_branch(%{root_conversation_id: cid} = entry, cid) do
    {:ok,
     %{
       id: cid,
       title: nil,
       archived: false,
       attention: entry.attention,
       activity_label: entry.activity_label,
       needs_attention: entry.needs_attention
     }}
  end

  defp find_root_branch(_, _), do: {:error, :not_found}

  defp branch_archive_allowed(%{attention: attention}, %{archived: true})
       when attention in @processing_attentions,
       do: {:error, {:conflict, "branch is busy"}}

  defp branch_archive_allowed(_, _), do: :ok

  defp ensure_non_empty_triage(updates) when map_size(updates) > 0, do: :ok
  defp ensure_non_empty_triage(_), do: {:error, "expected needs_attention or tags"}

  defp fetch_entry(entries, session_id) do
    case Map.fetch(entries, session_id) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :not_found}
    end
  end

  defp ensure_triage_allowed(%{status: "archived"}, updates)
       when is_map_key(updates, :needs_attention),
       do: {:error, {:conflict, "session is archived"}}

  defp ensure_triage_allowed(_existing, _updates), do: :ok

  defp maybe_unarchive_for_attention(entry, true), do: %{entry | archived: false}
  defp maybe_unarchive_for_attention(entry, _), do: entry

  defp validate_parent_not_self(%{session_id: sid, parent: %{session_id: sid}}),
    do: {:error, "parent: cannot reference self"}

  defp validate_parent_not_self(_), do: :ok

  defp maybe_stamp_updated_at(entry, validated, _now) when is_map_key(validated, :updated_at),
    do: entry

  defp maybe_stamp_updated_at(entry, _validated, now), do: %{entry | updated_at: now}

  defp extract_runtime_fields(input, existing_status) do
    input
    |> Schema.extract_fields(@worker_fields)
    |> Enum.reduce(%{}, fn {key, val}, acc ->
      case validate_runtime_field(key, val, existing_status) do
        {:ok, normalized} -> Map.put(acc, key, normalized)
        :ignore -> acc
      end
    end)
  end

  defp validate_runtime_field(:title, nil, _status), do: {:ok, nil}

  defp validate_runtime_field(:title, val, _status) when is_binary(val) do
    case Schema.normalize_title(val) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _} -> :ignore
    end
  end

  defp validate_runtime_field(:active, val, _status) when is_boolean(val), do: {:ok, val}

  defp validate_runtime_field(:attention, _val, "quarantined"), do: {:ok, "quarantined"}

  defp validate_runtime_field(:attention, val, _status)
       when val in ["idle", "running", "sleeping", "retrying", "error"],
       do: {:ok, val}

  defp validate_runtime_field(:activity_kind, nil, _status), do: {:ok, nil}

  defp validate_runtime_field(:activity_kind, val, _status)
       when val in @valid_activity_kinds,
       do: {:ok, val}

  defp validate_runtime_field(:activity_label, nil, _status), do: {:ok, nil}

  defp validate_runtime_field(:activity_label, val, _status) when is_binary(val),
    do: {:ok, Wire.sanitize_activity_label(val)}

  defp validate_runtime_field(:queued_count, val, _status)
       when is_integer(val) and val >= 0,
       do: {:ok, val}

  defp validate_runtime_field(:needs_attention, val, _status) when is_boolean(val),
    do: {:ok, val}

  defp validate_runtime_field(:next_wake_at, nil, _status), do: {:ok, nil}

  defp validate_runtime_field(:next_wake_at, val, _status) when is_integer(val),
    do: {:ok, val}

  defp validate_runtime_field(:updated_at, val, _status) when is_integer(val),
    do: {:ok, val}

  defp validate_runtime_field(:applied_edit_rev, val, _status) when is_integer(val),
    do: {:ok, val}

  defp validate_runtime_field(:branches, branches, "ok"), do: validate_branches(branches)
  defp validate_runtime_field(_key, _val, _status), do: :ignore

  defp sanitize_branch_label(nil), do: nil

  defp sanitize_branch_label(label) do
    if String.valid?(label),
      do: label |> H.Credentials.sanitize() |> Wire.sanitize_activity_label()
  end

  defp merge_branch_triage(candidate, existing, %{branches: []})
       when existing.branches != nil and existing.branches != [] do
    # A single-branch coordinator reports no branch rows; retain catalog-only labels.
    if Enum.all?(existing.branches, &(&1.id == existing.root_conversation_id)) do
      root = hd(existing.branches)

      updated = %{
        root
        | attention: candidate.attention,
          activity_label: candidate.activity_label,
          archived: root.archived and candidate.attention not in @processing_attentions,
          needs_attention:
            not root.archived and
              (candidate.needs_attention or root.needs_attention)
      }

      %{candidate | branches: [updated]}
    else
      %{candidate | branches: []}
    end
  end

  defp merge_branch_triage(candidate, existing, %{branches: reported}) do
    previous = Map.new(existing[:branches] || [], &{&1.id, &1})

    branches =
      Enum.map(reported, fn branch ->
        # Root inherits the pre-fork triage state. Existing branch flags take precedence.
        before =
          Map.get(previous, branch.id) ||
            if(branch.id == existing.root_conversation_id, do: existing)

        archived =
          if before && Map.has_key?(before, :id),
            do: before.archived and branch.attention not in @processing_attentions,
            else: branch.archived and branch.attention not in @processing_attentions

        needs_attention =
          cond do
            candidate.archived or archived -> false
            branch.needs_attention -> true
            branch.attention in @processing_attentions -> false
            before == nil -> branch.attention == "error"
            before.attention in @processing_attentions -> true
            branch.attention == "error" and before.attention != "error" -> true
            true -> before.needs_attention
          end

        %{
          branch
          | needs_attention: needs_attention,
            title: if(before && Map.has_key?(before, :id), do: before.title, else: branch.title),
            archived: archived
        }
      end)

    %{candidate | branches: branches}
  end

  defp merge_branch_triage(candidate, _existing, _updates), do: candidate

  # The old catalog only recorded session-wide dismissal. Honor it on first
  # indexing if the session is still settled, regardless of which branch failed.
  defp preserve_legacy_branch_dismissal(
         %{active: false, needs_attention: false} = candidate,
         %{branches: nil, active: false, needs_attention: false}
       ),
       do: propagate_branch_triage(candidate, false)

  defp preserve_legacy_branch_dismissal(candidate, _existing), do: candidate

  defp propagate_branch_triage(entry, false) do
    Map.update!(entry, :branches, fn branches ->
      if branches, do: Enum.map(branches, &%{&1 | needs_attention: false})
    end)
  end

  defp propagate_branch_triage(entry, _), do: entry

  defp mark_visible_branches_for_attention(entry, true) do
    Map.update!(entry, :branches, fn branches ->
      if branches,
        do: Enum.map(branches, &if(&1.archived, do: &1, else: %{&1 | needs_attention: true}))
    end)
  end

  defp mark_visible_branches_for_attention(entry, _), do: entry

  defp runtime_changed?(existing, candidate) do
    Enum.any?(@runtime_change_fields, fn key ->
      Map.get(existing, key) != Map.get(candidate, key)
    end)
  end

  defp enforce_archived_triage(%{archived: true} = entry), do: %{entry | needs_attention: false}
  defp enforce_archived_triage(entry), do: entry

  defp apply_runtime_triage_transitions(candidate, existing, explicitly_set_needs_attention?) do
    cond do
      explicitly_set_needs_attention? ->
        %{candidate | archived: false}

      candidate.attention in @processing_attentions ->
        %{candidate | needs_attention: false, archived: false}

      existing.attention in @processing_attentions and
          candidate.attention in ["idle", "error", "quarantined"] ->
        %{candidate | needs_attention: true, archived: false}

      existing.attention != "error" and candidate.attention == "error" ->
        %{candidate | needs_attention: true, archived: false}

      true ->
        enforce_archived_triage(candidate)
    end
  end

  defp entry_changed?(existing, candidate) do
    Map.delete(existing, :updated_at) != Map.delete(candidate, :updated_at)
  end

  defp enforce_status_attention(%{status: "quarantined"} = entry),
    do: %{entry | attention: "quarantined"}

  defp enforce_status_attention(%{status: "archived"} = entry),
    do: %{entry | attention: "archived", active: false, archived: true, needs_attention: false}

  defp enforce_status_attention(entry) do
    %{entry | attention: Wire.normalize_attention(Map.get(entry, :attention), entry.status)}
  end

  defp normalize_reason(reason) when is_binary(reason), do: H.Credentials.sanitize(reason)
  defp normalize_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_reason(reason), do: reason |> H.Credentials.sanitize() |> inspect()
end
