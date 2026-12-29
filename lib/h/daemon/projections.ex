defmodule H.Daemon.Projections do
  @moduledoc false

  alias H.{
    Catalog,
    Conversation,
    Daemon.ColdSession,
    Daemon.Coordinator,
    Daemon.Validation,
    Session.Server
  }

  @default_registry H.Registry
  @default_catalog_table :h_catalog

  def get_session_detail(session_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry) do
      registry = Keyword.get(opts, :registry, @default_registry)

      cond do
        entry.status == "archived" ->
          H.Archive.detail(entry, opts)

        Map.get(entry, :archived) == true and
            Coordinator.lookup_live_server(registry, session_id) == :not_running ->
          ColdSession.detail(entry, opts, &Catalog.wire_session(&1, opts), &wire_conversation/1)

        true ->
          live_session_detail(entry, opts, table)
      end
    end
  end

  def get_session_tree(session_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry) do
      registry = Keyword.get(opts, :registry, @default_registry)

      cond do
        entry.status == "archived" ->
          H.Archive.tree(entry, opts)

        Map.get(entry, :archived) == true and
            Coordinator.lookup_live_server(registry, session_id) == :not_running ->
          ColdSession.tree(entry, opts, &Catalog.wire_session(&1, opts))

        true ->
          live_session_tree(entry, opts, table)
      end
    end
  end

  def extension_status(session_id, conversation_id, opts \\ [])
      when is_binary(session_id) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry),
         {:ok, cid} <- Validation.parse_cid(conversation_id),
         {:ok, model} <- resolve_conversation_model(entry, cid, opts) do
      scope = %{
        session_id: entry.session_id,
        conversation_id: to_string(cid),
        model: model
      }

      projections = Keyword.get(opts, :status_projections, [])
      {:ok, H.Extensions.Status.project(scope, projections)}
    end
  end

  def scan_entries(session_id, conversation_id, query_params \\ %{}, opts \\ [])
      when is_binary(session_id) and is_map(query_params) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry),
         {:ok, cid} <- Validation.parse_cid(conversation_id),
         {:ok, query} <- Validation.parse_scan_query(query_params) do
      registry = Keyword.get(opts, :registry, @default_registry)

      cond do
        entry.status == "archived" ->
          H.Archive.scan(entry, cid, query, opts)

        Map.get(entry, :archived) == true and
            Coordinator.lookup_live_server(registry, session_id) == :not_running ->
          ColdSession.scan(entry, cid, query, opts, &wire_entry/1)

        true ->
          scan_live_entries(entry, cid, query, opts)
      end
    end
  end

  def wire_conversation(conv) do
    parent =
      case conv.parent do
        nil ->
          nil

        %{conversation_id: pid, at: at} ->
          %{conversation_id: to_string(pid), at: to_string(at)}
      end

    owner =
      case Map.get(conv, :owner, :ownerless) do
        :ownerless -> "ownerless"
        {:conversation, cid} -> "conversation:#{cid}"
        {:task, tid} -> "task:#{tid}"
        other when is_binary(other) -> other
      end

    %{
      id: to_string(conv.id),
      parent: parent,
      owner: owner
    }
  end

  def wire_entry(entry) do
    %{
      id: to_string(entry.id),
      conversation_id: to_string(entry.conversation_id),
      seq: entry.seq,
      kind: entry.kind,
      data: entry.data,
      created_at: Map.get(entry, :created_at)
    }
  end

  def wire_submission_outcome(outcome) when is_map(outcome) do
    %{
      session_id: outcome.session_id,
      conversation_id: to_string(outcome.conversation_id),
      submission_id: to_string(outcome.submission_id),
      request_id: outcome.request_id,
      kind: outcome.kind,
      status: outcome.status,
      entry_id: if(outcome.entry_id, do: to_string(outcome.entry_id), else: nil),
      answer_entry_id:
        if(outcome.answer_entry_id, do: to_string(outcome.answer_entry_id), else: nil),
      answer_text: outcome.answer_text,
      reason: outcome.reason,
      seq: outcome.seq
    }
  end

  defp live_session_detail(entry, opts, table) do
    with {:ok, detail} <-
           Coordinator.call_session(entry, opts, &Server.get_detail/1, preserve_archive: true) do
      session_id = entry.session_id

      session_entry =
        session_id
        |> latest_catalog_entry(table, entry)
        |> maybe_override_meta_title(detail.session_meta)

      resume_id = Conversation.resume_id(detail.conversations)
      wired_session = Catalog.wire_session(session_entry, opts)

      wired_session =
        wired_session
        |> Map.put(
          :resume_conversation_id,
          wired_session.resume_conversation_id || if(resume_id, do: to_string(resume_id))
        )
        |> Map.put(:cwd_exists, Map.get(detail, :cwd_exists, true))

      {:ok,
       %{
         session: wired_session,
         conversations: Enum.map(detail.conversations, &wire_conversation/1),
         tasks: Enum.map(detail.tasks, &H.Task.to_wire/1)
       }}
    end
  end

  defp live_session_tree(entry, opts, table) do
    with {:ok, tree} <-
           Coordinator.call_session(entry, opts, &Server.get_tree/1, preserve_archive: true) do
      session_id = entry.session_id

      session_entry =
        session_id
        |> latest_catalog_entry(table, entry)
        |> maybe_override_meta_title(tree.session_meta)

      wired_session =
        session_entry
        |> Catalog.wire_session(opts)
        |> Map.put(:cwd_exists, Map.get(tree, :cwd_exists, true))

      {:ok,
       %{
         session: wired_session,
         conversations: tree.conversations,
         nodes: tree.nodes,
         truncated: tree.truncated
       }}
    end
  end

  defp resolve_conversation_model(entry, cid, opts) do
    registry = Keyword.get(opts, :registry, @default_registry)

    cond do
      entry.status == "archived" ->
        {:ok, nil}

      Map.get(entry, :archived) == true and
          Coordinator.lookup_live_server(registry, entry.session_id) == :not_running ->
        case ColdSession.snapshot(entry, cid, opts, Coordinator.cold_default_model(opts)) do
          {:ok, {:snapshot, _seq, json_bin}} ->
            model =
              case JSON.decode(json_bin) do
                {:ok, %{"docs" => %{"agent" => %{"model" => m}}}} -> m
                _ -> nil
              end

            {:ok, model}

          {:error, _} = err ->
            err
        end

      true ->
        Coordinator.call_session(entry, opts, &Server.get_conversation_model(&1, cid),
          preserve_archive: true
        )
    end
  end

  defp scan_live_entries(entry, cid, query, opts) do
    with {:ok, %{items: items, next_cursor: next_cursor}} <-
           Coordinator.call_session(entry, opts, &Server.scan_entries(&1, cid, query),
             preserve_archive: true
           ) do
      {:ok,
       %{
         items: Enum.map(items, &wire_entry/1),
         next_cursor: if(next_cursor, do: to_string(next_cursor), else: nil)
       }}
    end
  end

  defp latest_catalog_entry(session_id, table, fallback) do
    case Catalog.get_session(session_id, table) do
      {:ok, latest} -> latest
      _ -> fallback
    end
  end

  defp maybe_override_meta_title(entry, %{title: title}), do: %{entry | title: title}
  defp maybe_override_meta_title(entry, _meta), do: entry
end
