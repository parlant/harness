defmodule HWeb.CatalogState do
  @moduledoc """
  Normalized session catalog state and grouping/filtering helpers shared across
  `InboxLive`, `WorkspaceLive`, and `SessionLive`.

  Accepts both atom-keyed maps returned by `HWeb.Backend.list_sessions/1` and
  string-keyed JSON maps decoded from catalog snapshot/upsert frames without
  creating atoms from external input.
  """

  @type parent_ref :: %{
          session_id: String.t(),
          conversation_id: String.t(),
          at_entry_id: String.t() | nil,
          task_id: String.t() | nil,
          depth: pos_integer()
        }

  @type branch :: %{
          id: String.t(),
          attention: String.t(),
          activity_label: String.t() | nil,
          needs_attention: boolean(),
          title: String.t() | nil,
          archived: boolean()
        }

  @type session :: %{
          session_id: String.t(),
          title: String.t() | nil,
          tags: [String.t()],
          env_id: String.t(),
          harness_id: String.t(),
          cwd: String.t(),
          root_conversation_id: String.t(),
          resume_conversation_id: String.t() | nil,
          branches: [branch()],
          parent: parent_ref() | nil,
          role: String.t() | nil,
          created_at: integer() | nil,
          updated_at: integer() | nil,
          active: boolean(),
          attention: String.t(),
          activity_kind: String.t() | nil,
          activity_label: String.t() | nil,
          queued_count: non_neg_integer(),
          needs_attention: boolean(),
          archived: boolean(),
          loaded: boolean(),
          cwd_exists: boolean(),
          next_wake_at: integer() | nil,
          status: String.t()
        }

  @type t :: %{
          seq: non_neg_integer(),
          by_id: %{optional(String.t()) => session()},
          sessions: [session()]
        }

  @branch_attentions ~w(idle running sleeping retrying error archived)
  @valid_attentions ["quarantined" | @branch_attentions]
  @processing_attentions ~w(running sleeping retrying)
  @valid_activity_kinds ~w(generation tool user_shell compaction retry)

  @doc "Creates an empty catalog state."
  @spec new() :: t()
  def new, do: %{seq: 0, by_id: %{}, sessions: []}

  @doc "Builds catalog state from a list of `SessionSummary` maps."
  @spec from_list([map()], non_neg_integer()) :: t()
  def from_list(raw_sessions, seq \\ 0) when is_list(raw_sessions) do
    by_id =
      raw_sessions
      |> Enum.map(&normalize_session/1)
      |> Map.new(&{&1.session_id, &1})

    %{seq: seq, by_id: by_id, sessions: sort_sessions(Map.values(by_id))}
  end

  @doc "Decodes and applies a catalog snapshot JSON frame."
  @spec apply_snapshot(t(), non_neg_integer(), binary()) :: {:ok, t()} | {:error, term()}
  def apply_snapshot(_state, seq, json_bin) when is_integer(seq) and is_binary(json_bin) do
    case JSON.decode(json_bin) do
      {:ok, %{"sessions" => raw_sessions} = decoded} when is_list(raw_sessions) ->
        frame_seq = if is_integer(decoded["seq"]), do: decoded["seq"], else: seq
        {:ok, from_list(raw_sessions, frame_seq)}

      {:ok, _} ->
        {:error, :invalid_snapshot}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Decodes and applies a live `{:catalog_frame, seq, json_bin}` frame."
  @spec apply_frame(t(), non_neg_integer(), binary()) :: {:ok, t()} | :stale | {:error, term()}
  def apply_frame(state, seq, json_bin) when is_integer(seq) and is_binary(json_bin) do
    if seq <= state.seq do
      :stale
    else
      case JSON.decode(json_bin) do
        {:ok, %{"type" => "upsert", "session" => raw}} when is_map(raw) ->
          session = normalize_session(raw)
          by_id = Map.put(state.by_id, session.session_id, session)
          {:ok, %{state | seq: seq, by_id: by_id, sessions: sort_sessions(Map.values(by_id))}}

        {:ok, %{"type" => "removed", "session_id" => sid}} when is_binary(sid) ->
          by_id = Map.delete(state.by_id, sid)
          {:ok, %{state | seq: seq, by_id: by_id, sessions: sort_sessions(Map.values(by_id))}}

        {:ok, _} ->
          {:error, :invalid_frame}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Normalizes `raw_session` and upserts it into `state` while keeping `sessions` sorted."
  @spec upsert_session(t(), map()) :: t()
  def upsert_session(state, raw_session) when is_map(state) and is_map(raw_session) do
    session = normalize_session(raw_session)
    by_id = Map.put(state.by_id, session.session_id, session)
    %{state | by_id: by_id, sessions: sort_sessions(Map.values(by_id))}
  end

  @doc "Normalizes an atom-keyed or string-keyed `SessionSummary` map."
  @spec normalize_session(map()) :: session()
  def normalize_session(raw) when is_map(raw) do
    status = get_atom_or_str(raw, :status) || "ok"
    raw_attention = get_atom_or_str(raw, :attention)

    raw_archived = get_atom_or_str(raw, :archived)
    archived = status == "archived" or raw_archived == true

    attention =
      cond do
        status == "quarantined" -> "quarantined"
        archived -> "archived"
        raw_attention in @valid_attentions -> raw_attention
        true -> "idle"
      end

    raw_kind = get_atom_or_str(raw, :activity_kind)
    activity_kind = if raw_kind in @valid_activity_kinds, do: raw_kind, else: nil

    raw_queued = get_atom_or_str(raw, :queued_count)
    queued_count = if is_integer(raw_queued) and raw_queued >= 0, do: raw_queued, else: 0

    raw_na = get_atom_or_str(raw, :needs_attention)

    needs_attention =
      if archived do
        false
      else
        if is_boolean(raw_na) do
          raw_na
        else
          attention not in ["running", "sleeping", "retrying", "archived"]
        end
      end

    raw_loaded = get_atom_or_str(raw, :loaded)
    loaded = if is_boolean(raw_loaded), do: raw_loaded, else: not archived

    raw_cwd_exists = get_atom_or_str(raw, :cwd_exists)
    cwd_exists = if is_boolean(raw_cwd_exists), do: raw_cwd_exists, else: true

    %{
      session_id: to_string(get_atom_or_str(raw, :session_id) || ""),
      title: get_atom_or_str(raw, :title),
      tags: normalize_tags(get_atom_or_str(raw, :tags)),
      env_id: get_atom_or_str(raw, :env_id) || "host",
      harness_id: get_atom_or_str(raw, :harness_id) || "coding",
      cwd: get_atom_or_str(raw, :cwd) || "/",
      root_conversation_id:
        normalize_id_string(get_atom_or_str(raw, :root_conversation_id)) || "1",
      resume_conversation_id: normalize_id_string(get_atom_or_str(raw, :resume_conversation_id)),
      branches: normalize_branches(get_atom_or_str(raw, :branches), archived),
      parent: normalize_parent(get_atom_or_str(raw, :parent)),
      role: normalize_non_empty_string(get_atom_or_str(raw, :role)),
      created_at: get_atom_or_str(raw, :created_at),
      updated_at: get_atom_or_str(raw, :updated_at),
      active: get_atom_or_str(raw, :active) == true,
      attention: attention,
      activity_kind: activity_kind,
      activity_label: get_atom_or_str(raw, :activity_label),
      queued_count: queued_count,
      needs_attention: needs_attention,
      archived: archived,
      loaded: loaded,
      cwd_exists: cwd_exists,
      next_wake_at: get_atom_or_str(raw, :next_wake_at),
      status: status
    }
  end

  @doc "Resolves the branch to open for a session-only URL from its normalized session detail."
  @spec resume_conversation_id(map()) :: String.t()
  def resume_conversation_id(session) when is_map(session) do
    normalize_id_string(Map.get(session, :resume_conversation_id)) ||
      normalize_id_string(Map.get(session, :root_conversation_id)) || "1"
  end

  def resume_conversation_id(_), do: "1"

  @doc "Normalizes an optional `parent` lineage map (atom or string keys)."
  @spec normalize_parent(term()) :: parent_ref() | nil
  def normalize_parent(raw) when is_map(raw) do
    case normalize_non_empty_string(get_atom_or_str(raw, :session_id)) do
      nil ->
        nil

      parent_sid ->
        %{
          session_id: parent_sid,
          conversation_id: normalize_id_string(get_atom_or_str(raw, :conversation_id)) || "1",
          at_entry_id: normalize_id_string(get_atom_or_str(raw, :at_entry_id)),
          task_id: normalize_id_string(get_atom_or_str(raw, :task_id)),
          depth: normalize_depth(get_atom_or_str(raw, :depth))
        }
    end
  end

  def normalize_parent(_), do: nil

  @doc "Returns `true` when the session is a root session (`parent == nil`)."
  @spec root_session?(map()) :: boolean()
  def root_session?(%{parent: nil}), do: true
  def root_session?(%{parent: _}), do: false
  def root_session?(session) when is_map(session), do: true
  def root_session?(_), do: false

  @doc "Returns `true` when the session is a spawned subsession (`parent != nil`)."
  @spec subsession?(map()) :: boolean()
  def subsession?(session) when is_map(session), do: not root_session?(session)
  def subsession?(_), do: false

  @doc "Returns the number of subsessions in `sessions`."
  @spec subsession_count([session()]) :: non_neg_integer()
  def subsession_count(sessions) when is_list(sessions) do
    Enum.count(sessions, &subsession?/1)
  end

  @doc "Returns a branch row, including a root-only fallback before its first edit."
  @spec branch(map(), String.t() | integer()) :: map() | nil
  def branch(session, cid) when is_map(session) do
    id = to_string(cid)

    Enum.find(Map.get(session, :branches, []), &(&1.id == id)) ||
      if id == Map.get(session, :root_conversation_id) do
        %{
          id: id,
          title: nil,
          archived: Map.get(session, :archived, false),
          needs_attention: Map.get(session, :needs_attention, false),
          attention: Map.get(session, :attention, "idle")
        }
      end
  end

  @doc "Returns true if an unarchived root has an unread conversation tip."
  @spec needs_attention?(session()) :: boolean()
  def needs_attention?(%{parent: nil, archived: false, branches: [_ | _]} = session),
    do: not is_nil(attention_branch(session))

  def needs_attention?(%{parent: nil, archived: false} = session),
    do: session.needs_attention and session.attention not in @processing_attentions

  def needs_attention?(_), do: false

  @doc "Returns whether any conversation tip has an unread flag (or the legacy root flag)."
  @spec marked_for_attention?(map()) :: boolean()
  def marked_for_attention?(%{branches: [_ | _]} = session),
    do: not is_nil(attention_branch(session))

  def marked_for_attention?(session), do: Map.get(session, :needs_attention, true) == true

  @doc "Returns the newest actionable error branch, or the newest actionable branch otherwise."
  @spec attention_branch(map()) :: branch() | nil
  def attention_branch(%{archived: true}), do: nil

  def attention_branch(session) do
    branches = Map.get(session, :branches, [])

    Enum.find(branches, &(&1.needs_attention and not &1.archived and &1.attention == "error")) ||
      Enum.find(branches, &(&1.needs_attention and not &1.archived))
  end

  @doc "Returns true when the session or one of its branches has an actionable error."
  @spec attention_error?(session()) :: boolean()
  def attention_error?(%{archived: true}), do: false

  def attention_error?(%{branches: [_ | _]} = session),
    do: match?(%{attention: "error"}, attention_branch(session))

  def attention_error?(session),
    do: session.needs_attention and session.attention in ["error", "quarantined"]

  @doc "Returns true if a session or branch is running, sleeping, or retrying."
  @spec processing?(session() | branch()) :: boolean()
  def processing?(row), do: not is_nil(processing_status(row))

  @doc "Returns true if the session is unarchived, whether loaded or not."
  @spec active_inbox?(session()) :: boolean()
  def active_inbox?(%{archived: archived}), do: not archived

  @doc "Returns true when `session` is archived (either `archived: true` or `status: \"archived\"`)."
  @spec archived?(map() | nil) :: boolean()
  def archived?(%{archived: true}), do: true
  def archived?(%{status: "archived"}), do: true
  def archived?(_), do: false

  @doc """
  Computes live inbox / attention / processing / archived / total counts over root
  sessions, plus `subsessions` and `subsessions_running` totals. The archived count
  includes roots with archived branches (once per root). A session can
  count once in each of attention and processing when branches differ.
  """
  @spec counts([session()]) :: %{
          inbox: non_neg_integer(),
          attention: non_neg_integer(),
          error: non_neg_integer(),
          idle: non_neg_integer(),
          processing: non_neg_integer(),
          running: non_neg_integer(),
          sleeping: non_neg_integer(),
          archived: non_neg_integer(),
          all: non_neg_integer(),
          retrying: non_neg_integer(),
          subsessions: non_neg_integer(),
          subsessions_running: non_neg_integer()
        }
  def counts(sessions) when is_list(sessions) do
    initial = %{
      inbox: 0,
      attention: 0,
      error: 0,
      idle: 0,
      processing: 0,
      running: 0,
      sleeping: 0,
      archived: 0,
      all: 0,
      retrying: 0,
      subsessions: 0,
      subsessions_running: 0
    }

    Enum.reduce(sessions, initial, fn s, acc ->
      if subsession?(s) do
        running_inc = if not s.archived and processing?(s), do: 1, else: 0

        %{
          acc
          | subsessions: acc.subsessions + 1,
            subsessions_running: acc.subsessions_running + running_inc
        }
      else
        acc = %{acc | all: acc.all + 1}
        acc = if active_inbox?(s), do: %{acc | inbox: acc.inbox + 1}, else: acc
        acc = if archived_items?(s), do: %{acc | archived: acc.archived + 1}, else: acc

        acc =
          cond do
            not needs_attention?(s) -> acc
            attention_error?(s) -> %{acc | attention: acc.attention + 1, error: acc.error + 1}
            true -> %{acc | attention: acc.attention + 1, idle: acc.idle + 1}
          end

        case if(not s.archived, do: processing_status(s)) do
          "running" ->
            %{acc | processing: acc.processing + 1, running: acc.running + 1}

          "sleeping" ->
            %{acc | processing: acc.processing + 1, sleeping: acc.sleeping + 1}

          "retrying" ->
            %{acc | processing: acc.processing + 1, retrying: acc.retrying + 1}

          nil ->
            acc
        end
      end
    end)
  end

  @doc """
  Filters sessions by mode (`\"inbox\"` | `\"attention\"` | `\"running\"` | `\"archived\"` | `\"all\"`),
  optional search query, and `:include_subsessions` (default `false`). Archived
  mode includes roots containing archived branches.
  """
  @spec filter_sessions([session()], String.t(), String.t(), keyword()) :: [session()]
  def filter_sessions(sessions, filter_mode \\ "inbox", query \\ "", opts \\ [])
      when is_list(sessions) and is_list(opts) do
    q = query |> to_string() |> String.trim() |> String.downcase()
    include_subsessions = Keyword.get(opts, :include_subsessions, false)

    if include_subsessions do
      filter_with_subsessions(sessions, filter_mode, q)
    else
      sessions
      |> Enum.filter(&root_session?/1)
      |> Enum.filter(fn s ->
        mode_matches?(s, filter_mode) and query_matches?(s, q)
      end)
    end
  end

  @doc """
  Groups sessions by `{env_id, cwd}` working directory root.

  By default (`include_subsessions: false`), subsessions are excluded and each
  session carries `children: []`.

  When `include_subsessions: true`, subsessions are attached hierarchically under
  their ancestor root session (even when a child runs in a different worktree
  `cwd`). Orphan subsessions whose parent is not present in `sessions` fall back
  to their own `{env_id, cwd}` workspace group.

  Groups are ordered by urgency tier (error/quarantined needing attention, then
  other needs-attention, then processing, then cleared/dismissed, then archived)
  and recency (`updated_at` descending).
  """
  @spec group_by_workspace([session()], keyword()) :: [map()]
  def group_by_workspace(sessions, opts \\ []) when is_list(sessions) and is_list(opts) do
    home = Keyword.get(opts, :home, System.user_home())
    include_subsessions = Keyword.get(opts, :include_subsessions, false)

    top_level_nodes =
      if include_subsessions do
        build_hierarchy_roots(sessions)
      else
        sessions
        |> Enum.filter(&root_session?/1)
        |> Enum.map(&Map.put(&1, :children, []))
      end

    top_level_nodes
    |> Enum.group_by(&{&1.env_id, &1.cwd})
    |> Enum.map(fn {{env_id, cwd}, group_sessions} ->
      ordered = Enum.sort_by(group_sessions, &session_sort_key/1)
      flat_group_sessions = flatten_hierarchy(ordered)
      group_counts = counts(flat_group_sessions)
      top_rank = ordered |> Enum.map(&top_level_tier/1) |> Enum.min(fn -> 99 end)

      latest_updated =
        flat_group_sessions |> Enum.map(&(&1.updated_at || 0)) |> Enum.max(fn -> 0 end)

      %{
        key: "#{env_id}:#{cwd}",
        env_id: env_id,
        cwd: cwd,
        label: format_workspace_label(env_id, cwd, home),
        sessions: ordered,
        counts: group_counts,
        top_rank: top_rank,
        latest_updated: latest_updated
      }
    end)
    |> Enum.sort_by(fn g -> {g.top_rank, -g.latest_updated, g.label} end)
  end

  @doc """
  Returns the next attention-needing session (excluding `current_session_id` if
  another exists), prioritizing `error`/`quarantined` before `idle` and then
  recency. Returns `nil` when no other session needs attention.
  """
  @spec next_attention_session([session()], String.t() | nil) :: session() | nil
  def next_attention_session(sessions, current_session_id \\ nil) when is_list(sessions) do
    candidates =
      sessions
      |> Enum.filter(&needs_attention?/1)
      |> Enum.reject(&(&1.session_id == current_session_id))
      |> Enum.sort_by(&session_sort_key/1)

    List.first(candidates)
  end

  @doc "Formats `{env_id, cwd}` with `~/` shortening for `host` paths."
  @spec format_workspace_label(String.t(), String.t(), String.t() | nil) :: String.t()
  def format_workspace_label("host", cwd, home) when is_binary(cwd) do
    shorten_home(cwd, home)
  end

  def format_workspace_label(env_id, cwd, _home) when is_binary(cwd) do
    "#{env_id}: #{cwd}"
  end

  @doc "Returns a concise secondary label for the row's current activity or failure."
  @spec status_detail(session() | branch()) :: String.t() | nil
  def status_detail(%{archived: true}), do: nil
  def status_detail(%{attention: "archived"}), do: nil

  def status_detail(%{attention: "quarantined", activity_label: label}),
    do: label || "quarantined"

  def status_detail(%{attention: "error", activity_label: label}),
    do: label || "error"

  def status_detail(%{attention: "running", activity_label: label})
      when is_binary(label) and label != "",
      do: label

  def status_detail(%{attention: "running", activity_kind: "user_shell"}), do: "shell"
  def status_detail(%{attention: "running", activity_kind: "compaction"}), do: "compact"
  def status_detail(%{attention: "running", activity_kind: kind}) when is_binary(kind), do: kind
  def status_detail(%{attention: "running"}), do: "generation"

  def status_detail(%{attention: attention, activity_label: label})
      when attention in ["sleeping", "retrying"] and is_binary(label) and label != "",
      do: label

  def status_detail(%{attention: attention}) when attention in ["sleeping", "retrying"],
    do: "retrying"

  def status_detail(_), do: nil

  @doc "Resolves the root ancestor session ID for `session` within `by_id` (nil on cycle or missing ancestor)."
  @spec ancestor_root_id(session(), %{optional(String.t()) => session()}) :: String.t() | nil
  def ancestor_root_id(session, by_id), do: ancestor_root_id(session, by_id, MapSet.new())

  defp processing_status(%{archived: true}), do: nil

  defp processing_status(%{branches: [_ | _] = branches}) do
    Enum.find_value(@processing_attentions, fn attention ->
      if Enum.any?(branches, &(&1.attention == attention and not &1.archived)), do: attention
    end)
  end

  defp processing_status(%{attention: att}) when att in @processing_attentions, do: att
  defp processing_status(_), do: nil

  defp filter_with_subsessions(sessions, "attention", q) do
    by_id = Map.new(sessions, &{&1.session_id, &1})

    matching_root_ids =
      sessions
      |> Enum.filter(fn s ->
        root_session?(s) and needs_attention?(s) and query_matches?(s, q)
      end)
      |> MapSet.new(& &1.session_id)

    Enum.filter(sessions, fn s ->
      if root_session?(s) do
        MapSet.member?(matching_root_ids, s.session_id)
      else
        not s.archived and
          case ancestor_root_id(s, by_id) do
            nil -> false
            root_id -> MapSet.member?(matching_root_ids, root_id)
          end
      end
    end)
  end

  defp filter_with_subsessions(sessions, filter_mode, q) do
    by_id = Map.new(sessions, &{&1.session_id, &1})

    eligible =
      Enum.filter(sessions, fn s ->
        if root_session?(s) do
          mode_matches?(s, filter_mode)
        else
          case filter_mode do
            "inbox" -> not s.archived
            "running" -> not s.archived and processing?(s)
            "archived" -> archived_items?(s)
            _ -> true
          end
        end
      end)

    if q == "" do
      eligible
    else
      eligible_by_id = Map.new(eligible, &{&1.session_id, &1})

      direct_ids =
        eligible
        |> Enum.filter(&query_matches?(&1, q))
        |> MapSet.new(& &1.session_id)

      kept_ids =
        Enum.reduce(direct_ids, direct_ids, fn sid, acc ->
          add_ancestor_ids(sid, by_id, acc)
        end)

      Enum.filter(sessions, fn s ->
        MapSet.member?(kept_ids, s.session_id) and
          (Map.has_key?(eligible_by_id, s.session_id) or root_session?(s))
      end)
    end
  end

  defp mode_matches?(s, "inbox"), do: active_inbox?(s)
  defp mode_matches?(s, "attention"), do: needs_attention?(s)
  defp mode_matches?(s, "running"), do: not s.archived and processing?(s)
  defp mode_matches?(s, "archived"), do: archived_items?(s)

  defp mode_matches?(_s, _), do: true

  defp archived_items?(s),
    do: s.archived or Enum.any?(s.branches, & &1.archived)

  defp query_matches?(_s, ""), do: true

  defp query_matches?(s, q) do
    String.contains?(String.downcase(s.session_id), q) or
      String.contains?(String.downcase(s.title || ""), q) or
      String.contains?(String.downcase(s.cwd), q) or
      String.contains?(String.downcase(s.env_id), q) or
      String.contains?(String.downcase(s.activity_label || ""), q) or
      String.contains?(String.downcase(s.role || ""), q)
  end

  defp ancestor_root_id(%{parent: nil, session_id: sid}, _by_id, _seen), do: sid

  defp ancestor_root_id(%{session_id: sid, parent: %{session_id: parent_sid}}, by_id, seen) do
    if MapSet.member?(seen, sid) do
      nil
    else
      case Map.get(by_id, parent_sid) do
        nil -> nil
        parent -> ancestor_root_id(parent, by_id, MapSet.put(seen, sid))
      end
    end
  end

  defp ancestor_root_id(_, _by_id, _seen), do: nil

  defp add_ancestor_ids(sid, by_id, acc) do
    case Map.get(by_id, sid) do
      %{parent: %{session_id: parent_sid}} ->
        if Map.has_key?(by_id, parent_sid) and not MapSet.member?(acc, parent_sid) do
          add_ancestor_ids(parent_sid, by_id, MapSet.put(acc, parent_sid))
        else
          acc
        end

      _ ->
        acc
    end
  end

  defp build_hierarchy_roots(sessions) do
    by_id = Map.new(sessions, &{&1.session_id, &1})

    children_by_parent =
      sessions
      |> Enum.filter(fn s ->
        case s.parent do
          %{session_id: parent_sid} ->
            parent_sid != s.session_id and Map.has_key?(by_id, parent_sid)

          _ ->
            false
        end
      end)
      |> Enum.group_by(& &1.parent.session_id)

    top_level =
      Enum.filter(sessions, fn s ->
        case s.parent do
          nil ->
            true

          %{session_id: parent_sid} ->
            not Map.has_key?(by_id, parent_sid) or parent_sid == s.session_id
        end
      end)

    Enum.map(top_level, &attach_children(&1, children_by_parent, MapSet.new([&1.session_id])))
  end

  defp attach_children(session, children_by_parent, seen) do
    children =
      children_by_parent
      |> Map.get(session.session_id, [])
      |> Enum.reject(&MapSet.member?(seen, &1.session_id))
      |> Enum.sort_by(&child_sort_key/1)
      |> Enum.map(&attach_children(&1, children_by_parent, MapSet.put(seen, &1.session_id)))

    Map.put(session, :children, children)
  end

  defp flatten_hierarchy(nodes) do
    Enum.flat_map(nodes, fn node ->
      [node | flatten_hierarchy(Map.get(node, :children, []))]
    end)
  end

  defp child_sort_key(s) do
    {s.created_at || 0, s.session_id}
  end

  defp top_level_tier(%{parent: parent, archived: archived}) when not is_nil(parent),
    do: if(archived, do: 4, else: 3)

  defp top_level_tier(s), do: session_tier(s)

  defp normalize_branches(raw, archived) when is_list(raw) do
    branches =
      for row <- raw,
          is_map(row),
          id = normalize_id_string(get_atom_or_str(row, :id)),
          attention = get_atom_or_str(row, :attention),
          attention in @branch_attentions do
        archived? = archived or get_atom_or_str(row, :archived) == true or attention == "archived"

        %{
          id: id,
          attention: if(archived?, do: "archived", else: attention),
          activity_label:
            if(not archived?,
              do: normalize_non_empty_string(get_atom_or_str(row, :activity_label))
            ),
          needs_attention: not archived? and get_atom_or_str(row, :needs_attention) == true,
          title: normalize_non_empty_string(get_atom_or_str(row, :title)),
          archived: archived?
        }
      end
      |> Enum.uniq_by(& &1.id)

    case branches do
      [_ | _] -> branches
      _ -> []
    end
  end

  defp normalize_branches(_, _), do: []

  defp normalize_non_empty_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_non_empty_string(_), do: nil

  defp normalize_id_string(nil), do: nil
  defp normalize_id_string(val) when is_integer(val) and val > 0, do: Integer.to_string(val)

  defp normalize_id_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_id_string(_), do: nil

  defp normalize_depth(val) when is_integer(val) and val > 0, do: val

  defp normalize_depth(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp normalize_depth(_), do: 1

  defp shorten_home(cwd, home) when is_binary(home) and home != "" do
    clean_home = String.trim_trailing(home, "/")

    cond do
      cwd == clean_home ->
        "~"

      String.starts_with?(cwd, clean_home <> "/") ->
        "~" <> String.replace_prefix(cwd, clean_home, "")

      true ->
        cwd
    end
  end

  defp shorten_home(cwd, _home), do: cwd

  defp sort_sessions(sessions) do
    Enum.sort_by(sessions, &{&1.updated_at || 0, &1.session_id}, :desc)
  end

  defp session_sort_key(s) do
    {session_tier(s), -(s.updated_at || 0), s.session_id}
  end

  defp session_tier(s) do
    cond do
      s.archived -> 4
      needs_attention?(s) and attention_error?(s) -> 0
      needs_attention?(s) -> 1
      processing?(s) -> 2
      true -> 3
    end
  end

  defp normalize_tags(tags) when is_list(tags) do
    tags |> Enum.filter(&(is_binary(&1) and &1 != "" and String.valid?(&1))) |> Enum.uniq()
  end

  defp normalize_tags(_), do: []

  defp get_atom_or_str(map, key), do: H.Schema.get_field(map, key, nil, prefer: :atom)
end
