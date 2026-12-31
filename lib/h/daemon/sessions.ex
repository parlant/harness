defmodule H.Daemon.Sessions do
  @moduledoc false

  alias H.{
    Catalog,
    Daemon.ColdSession,
    Daemon.Coordinator,
    Daemon.Maintenance,
    Daemon.Validation,
    EnvRegistry,
    ExecutionEnv,
    Harness,
    Schema,
    Session.Server,
    Session.Supervisor,
    WorkspacePresets
  }

  @default_registry H.Registry
  @default_runtime_sup H.Session.RuntimeSupervisor
  @default_catalog H.Catalog
  @default_catalog_table :h_catalog
  @default_max_subagent_depth 1
  @default_max_subagent_depth_hard 8

  def list_sessions(opts \\ [])

  def list_sessions(opts) when is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    table
    |> Catalog.list_sessions()
    |> Catalog.wire_sessions(opts)
  end

  def list_sessions(query_params, opts) when is_map(query_params) and is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    raw_env_id = Schema.get_field(query_params, :env_id)
    raw_cwd = Schema.get_field(query_params, :cwd)
    raw_archived = Schema.get_field(query_params, :archived)

    subtree? =
      Validation.parse_bool_param(Schema.get_field(query_params, :subtree), false)

    include_subsessions? =
      Validation.parse_bool_param(Schema.get_field(query_params, :include_subsessions), true)

    with {:ok, archived_filter} <- parse_archived_filter(raw_archived) do
      cond do
        not (is_nil(raw_env_id) or is_binary(raw_env_id)) ->
          {:error, {:bad_request, "env_id must be a string"}}

        not (is_nil(raw_cwd) or is_binary(raw_cwd)) ->
          {:error, {:bad_request, "cwd must be a string"}}

        is_binary(raw_cwd) and raw_cwd != "" ->
          env_id = if raw_env_id in [nil, ""], do: "host", else: raw_env_id

          canonical_cwd =
            case EnvRegistry.fetch_env(env_id, opts) do
              {:ok, base_env, _desc} ->
                case ExecutionEnv.resolve_path(base_env, raw_cwd) do
                  {:ok, resolved} -> resolved
                  _ -> raw_cwd
                end

              _ ->
                raw_cwd
            end

          sessions =
            env_id
            |> Catalog.list_sessions_for_cwd(canonical_cwd,
              table: table,
              subtree: subtree?,
              include_subsessions: include_subsessions?
            )
            |> filter_archived(archived_filter)
            |> Catalog.wire_sessions(opts)

          {:ok, sessions}

        is_binary(raw_env_id) and raw_env_id != "" ->
          sessions =
            table
            |> Catalog.list_sessions()
            |> Enum.filter(fn entry ->
              (entry.env_id || "host") == raw_env_id and
                (include_subsessions? or Catalog.root_session?(entry))
            end)
            |> filter_archived(archived_filter)
            |> Catalog.wire_sessions(opts)

          {:ok, sessions}

        true ->
          sessions =
            table
            |> Catalog.list_sessions()
            |> Enum.filter(&(include_subsessions? or Catalog.root_session?(&1)))
            |> filter_archived(archived_filter)
            |> Catalog.wire_sessions(opts)

          {:ok, sessions}
      end
    end
  end

  def create_session(params, opts \\ [])

  def create_session(params, opts) when is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> create_session_admitted(params, opts) end)
  end

  def create_session(_params, _opts), do: {:error, {:bad_request, "expected a map"}}

  def create_session_admitted(params, opts) do
    with {:ok, validated, agent_opts} <- Validation.validate_create_session_params(params) do
      table = Keyword.get(opts, :catalog_table, @default_catalog_table)

      case lookup_existing_session(validated, table) do
        {:ok, existing} -> attach_session(existing, validated, opts)
        :none -> create_new_session(validated, agent_opts || %{}, opts)
      end
    end
  end

  def session_result(entry, opts, initial_agent, initial_workspace \\ nil) do
    call_opts =
      [initial_agent: initial_agent, initial_workspace: initial_workspace]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    with {:ok, seq} <-
           Coordinator.call_session(entry, opts, &Server.get_seq/1, call_opts) do
      table = Keyword.get(opts, :catalog_table, @default_catalog_table)

      latest_entry =
        case Catalog.get_session(entry.session_id, table) do
          {:ok, latest} -> latest
          _ -> entry
        end

      {:ok, %{session: Catalog.wire_session(latest_entry, opts), seq: seq}}
    end
  end

  def resolve_session_workspace(env_id, raw_cwd, opts) do
    case EnvRegistry.resolve_workspace(env_id, raw_cwd, opts) do
      {:ok, ws} ->
        {:ok, ws}

      {:error, :unknown_environment} ->
        {:error, {:bad_request, "unknown environment: #{env_id}"}}

      {:error, :enoent} ->
        {:error, {:bad_request, "working directory does not exist: #{raw_cwd}"}}

      {:error, :enotdir} ->
        {:error, {:bad_request, "working directory is not a directory: #{raw_cwd}"}}

      {:error, reason} ->
        {:error, {:bad_request, "invalid workspace: #{inspect(reason)}"}}
    end
  end

  def change_session_harness(session_id, harness_id, opts \\ [])

  def change_session_harness(session_id, harness_id, opts)
      when is_binary(session_id) and is_binary(harness_id) and is_list(opts) do
    Maintenance.admit(opts, fn ->
      table = Keyword.get(opts, :catalog_table, @default_catalog_table)

      with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
           {:ok, entry} <- Catalog.get_session(session_id, table),
           :ok <- Validation.ensure_not_quarantined(entry),
           :ok <- ensure_unarchived(entry),
           {:ok, harness} <- resolve_harness(harness_id, opts),
           {:ok, updated} <-
             Coordinator.call_session(entry, opts, &Server.change_harness(&1, harness.id())) do
        {:ok, %{session: Catalog.wire_session(updated, opts)}}
      end
    end)
  end

  def change_session_harness(_session_id, _harness_id, _opts),
    do: {:error, {:bad_request, "expected a session ID and harness ID"}}

  defp ensure_unarchived(%{archived: true}), do: {:error, {:conflict, "session is archived"}}
  defp ensure_unarchived(_), do: :ok

  def triage_session(session_id, params, opts \\ [])

  def triage_session(session_id, params, opts)
      when is_binary(session_id) and is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> do_triage_session(session_id, params, opts) end)
  end

  def triage_session(_session_id, _params, _opts),
    do: {:error, {:bad_request, "expected a map"}}

  def triage_branch(session_id, conversation_id, params, opts \\ [])

  def triage_branch(session_id, conversation_id, params, opts)
      when is_binary(session_id) and is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn ->
      with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
           {:ok, cid} <- Validation.parse_cid(conversation_id),
           {:ok, updated} <-
             Catalog.set_branch_triage(
               Keyword.get(opts, :catalog, @default_catalog),
               session_id,
               cid,
               params
             ) do
        {:ok, %{session: Catalog.wire_session(updated, opts)}}
      else
        {:error, msg} when is_binary(msg) -> {:error, {:bad_request, msg}}
        {:error, _} = error -> error
      end
    end)
  end

  def triage_branch(_session_id, _conversation_id, _params, _opts),
    do: {:error, {:bad_request, "expected a map"}}

  def stop_session(session_id, params \\ %{}, opts \\ [])

  def stop_session(session_id, params, opts)
      when is_binary(session_id) and is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> do_stop_session(session_id, params, opts) end)
  end

  def stop_session(_session_id, _params, _opts),
    do: {:error, {:bad_request, "expected a map"}}

  def archive_session(session_id, params \\ %{}, opts \\ [])

  def archive_session(session_id, params, opts)
      when is_binary(session_id) and is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> do_archive_session(session_id, params, opts) end)
  end

  def archive_session(_session_id, _params, _opts),
    do: {:error, {:bad_request, "expected a map"}}

  def fork_session(source_session_id, params, opts \\ [])

  def fork_session(source_session_id, params, opts)
      when is_binary(source_session_id) and is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> do_fork_session(source_session_id, params, opts) end)
  end

  def fork_session(_source_session_id, _params, _opts),
    do: {:error, {:bad_request, "expected a map"}}

  def execute_command(session_id, raw_envelope, opts \\ [])

  def execute_command(session_id, raw_envelope, opts)
      when is_binary(session_id) and is_map(raw_envelope) and is_list(opts) do
    Maintenance.admit(opts, fn -> dispatch_command(session_id, raw_envelope, opts) end)
  end

  def execute_command(_session_id, _raw_envelope, _opts) do
    {:error, {:bad_request, "command envelope must be a map"}}
  end

  def deliver_signal(session_id, params, opts \\ [])

  def deliver_signal(session_id, params, opts)
      when is_binary(session_id) and is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> do_deliver_signal(session_id, params, opts) end)
  end

  def deliver_signal(_session_id, _params, _opts) do
    {:error, {:bad_request, "expected a map"}}
  end

  defp lookup_existing_session(%{session_id: sid}, table) when is_binary(sid) do
    case Catalog.get_session(sid, table) do
      {:ok, existing} -> {:ok, existing}
      {:error, :not_found} -> :none
    end
  end

  defp lookup_existing_session(_validated, _table), do: :none

  defp attach_session(%{status: "archived"}, _params, _opts),
    do: {:error, {:conflict, "session is archived"}}

  defp attach_session(entry, params, opts) do
    harness_id = Map.get(entry, :harness_id) || "coding"
    env_id = Map.get(entry, :env_id) || "host"

    with :ok <- Validation.ensure_not_quarantined(entry),
         {:ok, harness} <- Harness.resolve(harness_id, opts),
         :ok <- match_harness(Map.get(params, :harness_id), harness_id, harness, opts),
         :ok <- match_workspace(env_id, entry.cwd, params, opts),
         :ok <- match_parent(params, Map.get(entry, :parent)) do
      session_result(entry, opts, nil)
    else
      {:error, :unknown_harness} -> {:error, :harness_unavailable}
      {:error, _} = error -> error
    end
  end

  defp match_parent(params, recorded_parent) do
    if not Map.has_key?(params, :parent) do
      :ok
    else
      case {Map.get(params, :parent), recorded_parent} do
        {nil, nil} ->
          :ok

        {nil, _non_nil} ->
          {:error, {:conflict, "session already exists with different parent"}}

        {_req_parent, nil} ->
          {:error, {:conflict, "session already exists with different parent"}}

        {req_parent, rec_parent} ->
          same_sid? = req_parent.session_id == rec_parent.session_id

          same_cid? =
            is_nil(Map.get(req_parent, :conversation_id)) or
              req_parent.conversation_id == rec_parent.conversation_id

          same_entry? =
            not Map.has_key?(req_parent, :at_entry_id) or
              is_nil(Map.get(req_parent, :at_entry_id)) or
              req_parent.at_entry_id == rec_parent.at_entry_id

          if same_sid? and same_cid? and same_entry? do
            :ok
          else
            {:error, {:conflict, "session already exists with different parent"}}
          end
      end
    end
  end

  defp match_harness(id, recorded, _harness, _opts) when id in [nil, recorded], do: :ok

  defp match_harness(requested, recorded, harness, opts) do
    case Harness.resolve(requested, opts) do
      {:ok, ^harness} ->
        if harness.id() == recorded,
          do: :ok,
          else: {:error, {:conflict, "session already exists with different harness"}}

      _ ->
        {:error, {:conflict, "session already exists with different harness"}}
    end
  end

  defp match_workspace(env_id, cwd, params, opts) do
    if Map.get(params, :env_id, env_id) == env_id do
      case EnvRegistry.resolve_workspace(env_id, params.cwd, opts) do
        {:ok, %{cwd: ^cwd}} ->
          :ok

        {:error, :unknown_environment} ->
          {:error, :workspace_unavailable}

        {:error, :workspace_unavailable} ->
          {:error, :workspace_unavailable}

        {:error, reason} when reason in [:enoent, :enotdir] ->
          with {:ok, base_env, _desc} <- EnvRegistry.fetch_env(env_id, opts),
               {:ok, ^cwd} <- ExecutionEnv.resolve_path(base_env, params.cwd) do
            :ok
          else
            {:error, :unknown_environment} -> {:error, :workspace_unavailable}
            {:error, :workspace_unavailable} -> {:error, :workspace_unavailable}
            _ -> {:error, {:conflict, "session already exists with different workspace"}}
          end

        _ ->
          {:error, {:conflict, "session already exists with different workspace"}}
      end
    else
      {:error, {:conflict, "session already exists with different workspace"}}
    end
  end

  defp create_new_session(params, agent_opts, opts) do
    catalog = Keyword.get(opts, :catalog, @default_catalog)
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, harness} <- resolve_harness(Map.get(params, :harness_id, "coding"), opts),
         {:ok, ws} <-
           resolve_session_workspace(Map.get(params, :env_id, "host"), params.cwd, opts),
         candidate_sid = Map.get(params, :session_id) || mint_session_id(ws.cwd, table),
         {:ok, resolved_parent, resolved_role} <-
           resolve_parent_lineage(candidate_sid, params, table, opts),
         session_depth = get_in(resolved_parent, [:depth]) || 0,
         bootstrap_opts =
           opts
           |> Keyword.put(:session_depth, session_depth)
           |> Keyword.put_new(:max_subagent_depth, @default_max_subagent_depth),
         {:ok, bootstrapped} <- bootstrap_agent(harness, ws.env, agent_opts, bootstrap_opts) do
      attrs =
        %{
          session_id: candidate_sid,
          env_id: ws.env_id,
          harness_id: harness.id(),
          cwd: ws.cwd
        }
        |> maybe_put(:title, Map.get(params, :title))
        |> maybe_put(:parent, resolved_parent)
        |> maybe_put(:role, resolved_role)
        |> maybe_put(:tags, Map.get(params, :tags))

      initial_workspace =
        if is_nil(resolved_parent), do: WorkspacePresets.initial_layout(opts), else: nil

      case Catalog.insert_session(catalog, attrs) do
        {:ok, entry} -> session_result(entry, opts, bootstrapped, initial_workspace)
        {:existing, entry} -> attach_session(entry, params, opts)
        {:error, _} = error -> error
      end
    end
  end

  defp resolve_parent_lineage(candidate_sid, params, table, opts) do
    case Map.get(params, :parent) do
      nil ->
        {:ok, nil, Map.get(params, :role)}

      %{session_id: ^candidate_sid} ->
        {:error, {:bad_request, "session cannot be its own parent"}}

      parent_req ->
        max_depth = Keyword.get(opts, :max_subagent_depth_hard, @default_max_subagent_depth_hard)

        case Catalog.get_session(parent_req.session_id, table) do
          {:error, :not_found} ->
            {:error, {:bad_request, "parent session not found: #{parent_req.session_id}"}}

          {:ok, parent_entry} ->
            depth = (get_in(parent_entry, [:parent, :depth]) || 0) + 1

            if depth > max_depth do
              {:error, {:bad_request, "subsession depth limit exceeded"}}
            else
              parent_cid =
                Map.get(parent_req, :conversation_id) ||
                  Map.get(parent_entry, :root_conversation_id) || 1

              with {:ok, at_entry_id} <-
                     resolve_parent_step(
                       parent_entry,
                       parent_cid,
                       Map.get(parent_req, :at_entry_id),
                       opts
                     ) do
                resolved_parent = %{
                  session_id: parent_entry.session_id,
                  conversation_id: parent_cid,
                  at_entry_id: at_entry_id,
                  task_id: Map.get(parent_req, :task_id),
                  depth: depth,
                  env_id: parent_entry.env_id,
                  cwd: parent_entry.cwd
                }

                resolved_role = Map.get(params, :role, "subagent")

                {:ok, resolved_parent, resolved_role}
              end
            end
        end
    end
  end

  defp resolve_parent_step(parent_entry, parent_cid, requested_at_entry_id, opts) do
    if Keyword.get(opts, :parent_verified, false) == true do
      {:ok, requested_at_entry_id}
    else
      case Validation.ensure_not_quarantined(parent_entry) do
        {:error, _} ->
          {:ok, requested_at_entry_id}

        :ok ->
          Coordinator.call_session(parent_entry, opts, fn server ->
            cond do
              server == self() ->
                {:ok, requested_at_entry_id}

              is_nil(requested_at_entry_id) ->
                case Server.scan_entries(server, parent_cid, %{order: :desc, limit: 1}) do
                  {:ok, %{items: [latest | _]}} ->
                    {:ok, latest.id}

                  {:error, :not_found} ->
                    {:error, {:bad_request, "parent conversation not found: #{parent_cid}"}}

                  _ ->
                    {:ok, nil}
                end

              true ->
                case Server.verify_visible_entry(server, parent_cid, requested_at_entry_id) do
                  {:error, :not_found} ->
                    {:error, {:bad_request, "parent conversation not found: #{parent_cid}"}}

                  {:error, :entry_not_visible} ->
                    {:error, {:bad_request, "parent at_entry_id not visible"}}

                  _ ->
                    {:ok, requested_at_entry_id}
                end
            end
          end)
          |> case do
            {:error, {:bad_request, _}} = error -> error
            {:error, _} -> {:ok, requested_at_entry_id}
            result -> result
          end
      end
    end
  end

  defp bootstrap_agent(harness, env, agent_opts, opts) do
    with {:ok, agent} when is_map(agent) <- harness.bootstrap_agent(env, agent_opts, opts),
         {:ok, validated} <- Validation.validate_optional_agent(agent) do
      {:ok, validated}
    else
      _ -> {:error, :harness_unavailable}
    end
  rescue
    _ -> {:error, :harness_unavailable}
  catch
    :exit, _ -> {:error, :harness_unavailable}
  end

  defp do_triage_session(session_id, params, opts) do
    catalog = Keyword.get(opts, :catalog, @default_catalog)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, updated} <- Catalog.set_triage(catalog, session_id, params) do
      {:ok, %{session: Catalog.wire_session(updated, opts)}}
    else
      {:error, msg} when is_binary(msg) -> {:error, {:bad_request, msg}}
      {:error, _} = err -> err
    end
  end

  defp do_stop_session(session_id, params, opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    catalog = Keyword.get(opts, :catalog, @default_catalog)
    registry = Keyword.get(opts, :registry, @default_registry)
    raw_reason = Schema.get_field(params, :reason)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, reason} <- parse_stop_reason(raw_reason),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry),
         :ok <-
           if(entry.status == "archived",
             do: {:error, {:conflict, "session is archived"}},
             else: :ok
           ),
         :ok <-
           stop_runtime(
             Coordinator.lookup_live_server(registry, session_id),
             entry,
             reason,
             catalog
           ) do
      latest =
        case Catalog.get_session(session_id, table) do
          {:ok, cur} -> cur
          _ -> entry
        end

      {:ok, %{session: Catalog.wire_session(latest, opts)}}
    end
  end

  defp stop_runtime({:ok, pid, marker}, _entry, reason, _catalog) do
    case Coordinator.call_live(pid, marker, &Server.abort_all(&1, reason)) do
      {:ok, _} -> :ok
      :idle_unload -> :ok
      {:error, _} = error -> error
    end
  end

  defp stop_runtime(:not_running, entry, _reason, catalog) do
    if entry.active or entry.attention in ["running", "sleeping", "retrying"] do
      Catalog.report_runtime(catalog, entry.session_id, %{
        active: false,
        attention: "idle",
        activity_kind: nil,
        activity_label: nil
      })
    end

    :ok
  end

  defp do_archive_session(session_id, params, opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    catalog = Keyword.get(opts, :catalog, @default_catalog)
    registry = Keyword.get(opts, :registry, @default_registry)
    runtime_sup = Keyword.get(opts, :runtime_sup, @default_runtime_sup)

    raw_archived = Schema.get_field(params, :archived)

    raw_stop =
      case Schema.get_field(params, :stop) do
        nil -> Schema.get_field(params, :force)
        val -> val
      end

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, archived?} <- Validation.parse_strict_bool(raw_archived, true, "archived"),
         {:ok, stop?} <- Validation.parse_strict_bool(raw_stop, false, "stop"),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- if(archived?, do: :ok, else: Validation.ensure_not_quarantined(entry)) do
      if archived? do
        live_server = Coordinator.lookup_live_server(registry, session_id)

        busy? =
          case live_server do
            {:ok, pid, _marker} ->
              try do
                not Server.idle?(pid)
              catch
                :exit, _ -> false
              end

            :not_running ->
              entry.active == true
          end

        if busy? and not stop? do
          {:error, {:conflict, "session_busy"}}
        else
          if busy? do
            case live_server do
              {:ok, pid, _marker} ->
                {:ok, _} = Server.abort_all(pid, "archived")

              :not_running ->
                :ok
            end
          end

          :ok = Supervisor.stop_session(registry, runtime_sup, session_id)
          {:ok, updated} = Catalog.set_archived(catalog, session_id, true)
          {:ok, %{session: Catalog.wire_session(updated, opts)}}
        end
      else
        needs_attention =
          case Schema.fetch_field(params, :needs_attention) do
            {:ok, v} when is_boolean(v) -> v
            _ -> true
          end

        case Catalog.set_archived(catalog, session_id, false, needs_attention: needs_attention) do
          {:ok, updated} -> {:ok, %{session: Catalog.wire_session(updated, opts)}}
          {:error, _} = err -> err
        end
      end
    end
  end

  defp do_fork_session(source_session_id, params, opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    catalog = Keyword.get(opts, :catalog, @default_catalog)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(source_session_id),
         {:ok, validated} <- Validation.validate_fork_session_params(params),
         {:ok, source_entry} <- Catalog.get_session(source_session_id, table),
         :ok <- Validation.ensure_not_quarantined(source_entry),
         target_env_id = Map.get(validated, :env_id) || Map.get(source_entry, :env_id) || "host",
         harness_id =
           if(source_entry.status == "archived",
             do: "coding",
             else: Map.get(source_entry, :harness_id) || "coding"
           ),
         {:ok, harness} <- resolve_harness(harness_id, opts),
         {:ok, ws} <- resolve_session_workspace(target_env_id, validated.cwd, opts),
         source_cid =
           Map.get(validated, :conversation_id) || Map.get(source_entry, :root_conversation_id) ||
             1,
         {:ok, %{entries: exported_entries, agent: source_agent}} <-
           export_source_branch(
             source_entry,
             source_cid,
             Map.get(validated, :at_entry_id),
             opts
           ),
         agent_overrides = build_fork_agent_overrides(source_agent),
         {:ok, bootstrapped} <- bootstrap_agent(harness, ws.env, agent_overrides, opts) do
      new_sid = Map.get(validated, :session_id) || mint_session_id(ws.cwd, table)

      new_title =
        if Map.has_key?(validated, :title) do
          validated.title
        else
          source_entry.title
        end

      attrs =
        %{
          session_id: new_sid,
          env_id: ws.env_id,
          harness_id: harness.id(),
          cwd: ws.cwd,
          tags: source_entry.tags
        }
        |> maybe_put(:title, new_title)

      case Catalog.insert_session(catalog, attrs) do
        {:ok, new_entry} ->
          with :ok <-
                 Coordinator.call_session(
                   new_entry,
                   opts,
                   &Server.mark_forked(&1, source_session_id),
                   initial_agent: bootstrapped
                 ),
               {:ok, %{seq: seq}} <-
                 Coordinator.call_session(
                   new_entry,
                   opts,
                   &Server.seed_entries(&1, exported_entries, 1),
                   initial_agent: bootstrapped
                 ) do
            latest_new_entry =
              case Catalog.get_session(new_entry.session_id, table) do
                {:ok, latest} -> latest
                _ -> new_entry
              end

            {:ok, %{session: Catalog.wire_session(latest_new_entry, opts), seq: seq}}
          end

        {:existing, _} ->
          {:error, {:conflict, "session already exists"}}

        {:error, _} = err ->
          err
      end
    end
  end

  defp export_source_branch(%{status: "archived"} = source_entry, cid, at_entry_id, opts) do
    H.Archive.export_branch(source_entry, cid, at_entry_id, opts)
  end

  defp export_source_branch(source_entry, cid, at_entry_id, opts) do
    registry = Keyword.get(opts, :registry, @default_registry)

    if Map.get(source_entry, :archived) == true and
         Coordinator.lookup_live_server(registry, source_entry.session_id) == :not_running do
      ColdSession.export_branch(
        source_entry,
        cid,
        at_entry_id,
        opts,
        Coordinator.cold_default_model(opts)
      )
    else
      Coordinator.call_session(source_entry, opts, &Server.export_branch(&1, cid, at_entry_id),
        preserve_archive: true
      )
    end
  end

  defp build_fork_agent_overrides(source_agent) when is_map(source_agent) do
    ["model", "thinking", "system_prompt", "tools", "budget", "approval_policy"]
    |> Enum.reduce(%{}, fn key, acc ->
      case Map.fetch(source_agent, key) do
        {:ok, val} -> Map.put(acc, key, val)
        :error -> acc
      end
    end)
  end

  defp build_fork_agent_overrides(_), do: %{}

  defp do_deliver_signal(session_id, params, opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry),
         :ok <-
           if(entry.status == "archived",
             do: {:error, {:conflict, "session is archived"}},
             else: :ok
           ),
         {:ok, validated} <- Validation.validate_signal_params(params) do
      Coordinator.call_session(entry, opts, &Server.deliver_signal(&1, validated))
    end
  end

  defp dispatch_command(session_id, raw_envelope, opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry),
         :ok <-
           if(entry.status == "archived",
             do: {:error, {:conflict, "session is archived"}},
             else: :ok
           ),
         {:ok, envelope} <- Validation.validate_envelope(raw_envelope) do
      Coordinator.call_session(entry, opts, &Server.execute_command(&1, envelope))
    end
  end

  defp resolve_harness(harness_id, opts) do
    case Harness.resolve(harness_id, opts) do
      {:ok, mod} -> {:ok, mod}
      {:error, :unknown_harness} -> {:error, {:bad_request, "unknown harness: #{harness_id}"}}
    end
  end

  defp parse_archived_filter(nil), do: {:ok, :all}
  defp parse_archived_filter(""), do: {:ok, :all}

  defp parse_archived_filter(val) do
    Validation.parse_strict_bool(val, false, "archived")
  end

  defp filter_archived(entries, :all), do: entries

  defp filter_archived(entries, archived?) when is_boolean(archived?) do
    Enum.filter(entries, &(Map.get(&1, :archived, false) == archived?))
  end

  defp parse_stop_reason(nil), do: {:ok, "stopped"}
  defp parse_stop_reason(""), do: {:ok, "stopped"}

  defp parse_stop_reason(val) when is_binary(val) do
    if String.contains?(val, <<0>>) do
      {:error, {:bad_request, "invalid reason"}}
    else
      {:ok, val}
    end
  end

  defp parse_stop_reason(_), do: {:error, {:bad_request, "reason must be a string"}}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp mint_session_id(cwd, table) do
    base =
      cwd
      |> Path.basename()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_-]+/, "-")
      |> String.trim("-")
      |> case do
        "" -> "session"
        slug -> String.slice(slug, 0, 32)
      end

    suffix = :crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)
    candidate = "#{base}-#{suffix}"

    case Catalog.get_session(candidate, table) do
      {:error, :not_found} -> candidate
      {:ok, _} -> mint_session_id(cwd, table)
    end
  end
end
