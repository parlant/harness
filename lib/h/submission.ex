defmodule H.Submission do
  @moduledoc """
  Idempotent command receipt keyed by `request_id` with deterministic payload
  fingerprinting and status transitions (`queued`, `placed`, `done`, `unanswered`, `withdrawn`).
  """

  @storage_specs [
    {:id, default: nil},
    {:request_id, default: nil},
    {:fingerprint, default: nil},
    {:kind, default: nil},
    {:status, default: nil},
    {:conversation_id, default: nil},
    {:entry_id, default: nil},
    {:answer_entry_id, default: nil},
    {:reason, default: nil},
    {:notify, default: nil},
    {:when_busy, default: nil},
    {:when_idle, default: nil},
    {:title, default: nil},
    {:withdrawn, default: nil},
    {:seq, default: nil},
    {:created_at, default: nil},
    {:updated_at, default: nil}
  ]

  @type status :: String.t()

  @doc """
  Computes a deterministic SHA-256 fingerprint over a command payload
  (excluding `request_id`).
  """
  @spec fingerprint(String.t(), pos_integer(), map()) :: String.t()
  def fingerprint(command, conversation_id, args)
      when is_binary(command) and is_integer(conversation_id) and is_map(args) do
    canonical =
      canonicalize(%{"command" => command, "conversation_id" => conversation_id, "args" => args})

    encoded = IO.iodata_to_binary(JSON.encode_to_iodata!(canonical))

    :crypto.hash(:sha256, encoded)
    |> Base.encode16(case: :lower)
  end

  @doc "Constructs a new submission map for durable storage."
  @spec new(map()) :: map()
  def new(attrs) when is_map(attrs) do
    now = Map.get(attrs, :created_at) || System.system_time(:millisecond)

    %{
      id: Map.fetch!(attrs, :id),
      request_id: Map.fetch!(attrs, :request_id),
      fingerprint: Map.fetch!(attrs, :fingerprint),
      kind: Map.fetch!(attrs, :kind),
      status: Map.get(attrs, :status, "queued"),
      conversation_id: Map.fetch!(attrs, :conversation_id),
      entry_id: Map.get(attrs, :entry_id),
      answer_entry_id: Map.get(attrs, :answer_entry_id),
      reason: Map.get(attrs, :reason),
      notify: Map.get(attrs, :notify),
      when_busy: Map.get(attrs, :when_busy),
      when_idle: Map.get(attrs, :when_idle),
      title: Map.get(attrs, :title),
      withdrawn: Map.get(attrs, :withdrawn),
      seq: Map.get(attrs, :seq),
      created_at: now,
      updated_at: Map.get(attrs, :updated_at, now)
    }
  end

  @doc "Normalizes a stored submission map (atom or string keys after file reload)."
  @spec from_storage(map()) :: map()
  def from_storage(raw) when is_map(raw) do
    extracted = H.Schema.extract_fields(raw, @storage_specs, prefer: :atom)
    %{extracted | id: extracted.id || extracted.entry_id}
  end

  @doc "Transitions a submission to `placed` with its concrete entry ID."
  @spec mark_placed(map(), pos_integer(), integer()) :: map()
  def mark_placed(sub, entry_id, now \\ System.system_time(:millisecond)) do
    sub
    |> from_storage()
    |> Map.merge(%{status: "placed", entry_id: entry_id, updated_at: now})
  end

  @doc "Transitions a submission to `done` with its answer entry ID."
  @spec mark_done(map(), pos_integer(), integer()) :: map()
  def mark_done(sub, answer_entry_id, now \\ System.system_time(:millisecond)) do
    sub
    |> from_storage()
    |> Map.merge(%{status: "done", answer_entry_id: answer_entry_id, updated_at: now})
  end

  @doc "Transitions a submission to `unanswered` with a failure reason."
  @spec mark_unanswered(map(), String.t(), integer()) :: map()
  def mark_unanswered(sub, reason, now \\ System.system_time(:millisecond)) do
    sub
    |> from_storage()
    |> Map.merge(%{status: "unanswered", reason: reason, updated_at: now})
  end

  @doc "Transitions a queued submission to `withdrawn`."
  @spec mark_withdrawn(map(), integer()) :: map()
  def mark_withdrawn(sub, now \\ System.system_time(:millisecond)) do
    sub
    |> from_storage()
    |> Map.merge(%{status: "withdrawn", updated_at: now})
  end

  @doc "Formats a submission into a wire command receipt."
  @spec to_receipt(map(), non_neg_integer()) :: map()
  def to_receipt(sub, current_seq) when is_map(sub) do
    s = from_storage(sub)
    seq = s.seq || current_seq

    base = %{
      version: 1,
      request_id: s.request_id,
      seq: seq
    }

    case s.kind do
      "fork" ->
        Map.put(base, :conversation_id, to_string(s.conversation_id))

      "fork_and_submit" ->
        base
        |> Map.put(:conversation_id, to_string(s.conversation_id))
        |> Map.put(:submission_id, to_string(s.id))
        |> Map.put(:status, s.status)

      "configure" ->
        Map.put(base, :status, s.status)

      "abort" ->
        Map.put(base, :status, s.status)

      "approve_tool" ->
        Map.put(base, :status, s.status)

      "workspace" ->
        Map.put(base, :status, s.status)

      "withdraw" ->
        base
        |> Map.put(:status, s.status)
        |> Map.put(:withdrawn, s.withdrawn || [])

      "rename" ->
        base
        |> Map.put(:status, s.status)
        |> Map.put(:title, s.title)

      "compact" ->
        base
        |> Map.put(:submission_id, to_string(s.id))
        |> Map.put(:status, s.status)
        |> maybe_put(:reason, s.reason)

      _submit_kind ->
        base
        |> Map.put(:submission_id, to_string(s.id))
        |> Map.put(:status, s.status)
        |> maybe_put(:reason, s.reason)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp canonicalize(val) when is_struct(val), do: val |> Map.from_struct() |> canonicalize()

  defp canonicalize(val) when is_map(val) do
    val
    |> Enum.map(fn {k, v} -> [to_string(k), canonicalize(v)] end)
    |> Enum.sort_by(&hd/1)
  end

  defp canonicalize(val) when is_list(val), do: Enum.map(val, &canonicalize/1)

  defp canonicalize(val) when is_atom(val) and val not in [nil, true, false],
    do: Atom.to_string(val)

  defp canonicalize(val), do: val
end
