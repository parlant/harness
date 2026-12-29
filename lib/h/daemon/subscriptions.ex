defmodule H.Daemon.Subscriptions do
  @moduledoc false

  alias H.{
    Catalog,
    Daemon.ColdSession,
    Daemon.Coordinator,
    Daemon.Validation,
    Session.Server
  }

  @default_registry H.Registry
  @default_pubsub H.PubSub
  @default_catalog H.Catalog
  @default_catalog_table :h_catalog
  @terminal_submission_statuses ["done", "unanswered", "withdrawn"]

  def subscribe_sessions(subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    catalog = Keyword.get(opts, :catalog, @default_catalog)
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    newly_registered? = maybe_register_pubsub(pubsub, subscriber_pid, :catalog)

    try do
      %{seq: seq, sessions: entries} = Catalog.snapshot(catalog)

      snapshot_json =
        %{
          "version" => 1,
          "seq" => seq,
          "sessions" => Catalog.wire_sessions(entries, opts)
        }
        |> JSON.encode_to_iodata!()
        |> IO.iodata_to_binary()

      {:ok, {:snapshot, seq, snapshot_json}}
    catch
      :exit, _ ->
        if newly_registered?, do: maybe_unregister_pubsub(pubsub, :catalog)
        {:error, :catalog_unavailable}
    end
  end

  def unsubscribe_sessions(opts \\ []) when is_list(opts) do
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      Registry.unregister(pubsub, :catalog)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def unsubscribe_conversation(session_id, conversation_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    with {:ok, cid} <- Validation.parse_cid(conversation_id) do
      if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
        Registry.unregister(pubsub, {:conversation, session_id, cid})
      end
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def broadcast_wait_signal(topic, pubsub \\ @default_pubsub) when is_binary(topic) do
    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      Registry.dispatch(pubsub, {:wait_signal, topic}, fn entries ->
        for {pid, _} <- entries, do: send(pid, {:wait_signal, topic})
      end)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def subscribe_conversation(
        session_id,
        conversation_id,
        subscriber_pid,
        last_event_id_or_nil,
        opts \\ []
      )
      when is_binary(session_id) and is_pid(subscriber_pid) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry),
         {:ok, cid} <- Validation.parse_cid(conversation_id),
         {:ok, last_event_id} <- Validation.parse_last_event_id(last_event_id_or_nil) do
      registry = Keyword.get(opts, :registry, @default_registry)

      sub = %{
        entry: entry,
        cid: cid,
        subscriber_pid: subscriber_pid,
        last_event_id: last_event_id,
        pubsub: pubsub,
        opts: opts
      }

      cond do
        entry.status == "archived" ->
          H.Archive.snapshot(entry, cid, opts)

        Map.get(entry, :archived) == true and
            Coordinator.lookup_live_server(registry, session_id) == :not_running ->
          subscribe_cold_archived(sub)

        true ->
          subscribe_live(sub)
      end
    end
  end

  def get_submission(session_id, request_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         :ok <- validate_request_id(request_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry) do
      Coordinator.call_session(entry, opts, &Server.get_submission_outcome(&1, request_id))
    end
  end

  def watch_submission(session_id, request_id, subscriber_pid \\ self(), opts \\ [])
      when is_binary(session_id) and is_pid(subscriber_pid) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         :ok <- validate_request_id(request_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry) do
      topic = {:submission, session_id, request_id}
      newly_registered? = maybe_register_pubsub(pubsub, subscriber_pid, topic)
      watcher = Keyword.get(opts, :submission_runtime_watcher)

      case Coordinator.call_session(
             entry,
             opts,
             &Server.get_submission_outcome(&1, request_id, watcher)
           ) do
        {:ok, %{status: status} = outcome} when status in @terminal_submission_statuses ->
          if newly_registered?, do: maybe_unregister_pubsub(pubsub, topic)
          {:ok, {:settled, outcome}}

        {:ok, pending_outcome} ->
          {:ok, {:pending, pending_outcome}}

        {:error, reason} ->
          if newly_registered?, do: maybe_unregister_pubsub(pubsub, topic)
          {:error, reason}
      end
    end
  end

  def unwatch_submission(session_id, request_id, opts \\ [])
      when is_binary(session_id) and is_binary(request_id) and is_list(opts) do
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)
    maybe_unregister_pubsub(pubsub, {:submission, session_id, request_id})
  end

  defp subscribe_cold_archived(%{
         entry: entry,
         cid: cid,
         subscriber_pid: subscriber_pid,
         pubsub: pubsub,
         opts: opts
       }) do
    topic = {:conversation, entry.session_id, cid}
    newly_registered? = maybe_register_pubsub(pubsub, subscriber_pid, topic)

    case ColdSession.snapshot(entry, cid, opts, Coordinator.cold_default_model(opts)) do
      {:ok, result} ->
        {:ok, result}

      {:error, reason} ->
        if newly_registered?, do: maybe_unregister_pubsub(pubsub, topic)
        {:error, reason}
    end
  end

  defp subscribe_live(%{
         entry: entry,
         cid: cid,
         subscriber_pid: subscriber_pid,
         last_event_id: last_event_id,
         pubsub: pubsub,
         opts: opts
       }) do
    topic = {:conversation, entry.session_id, cid}
    newly_registered? = maybe_register_pubsub(pubsub, subscriber_pid, topic)
    subscriber = if subscriber_pid == self(), do: subscriber_pid

    case Coordinator.call_session(
           entry,
           opts,
           &Server.snapshot_or_replay(&1, cid, last_event_id, subscriber),
           preserve_archive: true
         ) do
      {:ok, result} ->
        {:ok, result}

      {:error, reason} ->
        if newly_registered?, do: maybe_unregister_pubsub(pubsub, topic)
        {:error, reason}
    end
  end

  defp maybe_register_pubsub(pubsub, subscriber_pid, topic) do
    if subscriber_pid == self() and not is_nil(pubsub) and Process.whereis(pubsub) != nil and
         topic not in Registry.keys(pubsub, self()) do
      {:ok, _} = Registry.register(pubsub, topic, nil)
      true
    else
      false
    end
  rescue
    ArgumentError -> false
  end

  defp maybe_unregister_pubsub(pubsub, topic) do
    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      Registry.unregister(pubsub, topic)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp validate_request_id(req_id) when is_binary(req_id) do
    if byte_size(String.trim(req_id)) > 0 do
      :ok
    else
      {:error, {:bad_request, "request_id must be a non-empty string"}}
    end
  end

  defp validate_request_id(_),
    do: {:error, {:bad_request, "request_id must be a non-empty string"}}
end
