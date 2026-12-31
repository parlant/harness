defmodule H.Daemon.Coordinator do
  @moduledoc false

  require Logger

  alias H.{
    Catalog,
    Daemon.ColdSession,
    Daemon.Validation,
    EnvRegistry,
    ExecutionEnv,
    Harness,
    Session.Server.Recovery,
    Session.Supervisor
  }

  @default_registry H.Registry
  @default_pubsub H.PubSub
  @default_runtime_sup H.Session.RuntimeSupervisor
  @default_catalog H.Catalog
  @default_catalog_table :h_catalog
  @default_workspace_lease H.WorkspaceLease
  @default_max_subagent_depth 1

  def lookup_live_server(registry, session_id) do
    if is_atom(registry) and not is_nil(registry) and Process.whereis(registry) != nil do
      case Registry.lookup(registry, {:session, session_id}) do
        [{pid, marker}] when is_pid(pid) ->
          if Process.alive?(pid) and not Supervisor.idly_retired?(marker),
            do: {:ok, pid, marker},
            else: :not_running

        _ ->
          :not_running
      end
    else
      :not_running
    end
  end

  def lookup_active_session_entry(session_id, opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    with {:ok, _sid} <- Validation.validate_sid_or_not_found(session_id),
         {:ok, entry} <- Catalog.get_session(session_id, table),
         :ok <- Validation.ensure_not_quarantined(entry) do
      {:ok, entry}
    end
  end

  def list_models(opts \\ []) when is_list(opts) do
    provider_mod = Keyword.get(opts, :provider, H.Provider.ReqLLM)
    provider_mod.list_models(provider_config(opts))
  end

  def list_all_stock_models(opts \\ []) when is_list(opts) do
    provider_mod = Keyword.get(opts, :provider, H.Provider.ReqLLM)

    if Code.ensure_loaded?(provider_mod) and
         function_exported?(provider_mod, :list_all_stock_models, 1) do
      provider_mod.list_all_stock_models(provider_config(opts))
    else
      {:ok, []}
    end
  end

  def provider_config(opts) do
    config = Keyword.get(opts, :provider_config, %{})

    if Keyword.get(opts, :provider, H.Provider.ReqLLM) == H.Provider.ReqLLM do
      data_dir = Keyword.get(opts, :data_dir) || Application.get_env(:harness, :data_dir)

      overrides =
        opts
        |> Keyword.take([
          :accounts,
          :codex_account_policy,
          :compatible_providers,
          :model_discovery
        ])
        |> Map.new()

      config
      |> Map.merge(overrides)
      |> Map.put(:data_dir, data_dir)
    else
      config
    end
  end

  def cold_default_model(opts) do
    provider_mod = Keyword.get(opts, :provider, H.Provider.ReqLLM)
    Recovery.resolve_default_model(opts[:default_model], provider_mod, provider_config(opts))
  end

  # Retry only a coordinator's explicit idle retirement. A call that timed out
  # or lost its server to a crash may have committed (or already run an effect).
  def call_session(entry, opts, fun, call_opts \\ [], retries \\ 2) do
    init_opts = Keyword.take(call_opts, [:initial_agent, :initial_workspace])

    started =
      if call_opts[:preserve_archive] do
        ensure_session_started_preserving_archive(entry, opts, init_opts)
      else
        ensure_session_started(entry, opts, init_opts)
      end

    with {:ok, pid, marker} <- started do
      case call_live(pid, marker, fun) do
        :idle_unload when retries > 0 ->
          table = Keyword.get(opts, :catalog_table, @default_catalog_table)

          with :ok <- ensure_runtime_open(opts),
               {:ok, current} <- Catalog.get_session(entry.session_id, table),
               :ok <- Validation.ensure_not_quarantined(current),
               :ok <- ensure_archive_unchanged(retry_origin(entry, call_opts), current) do
            call_session(current, opts, fun, call_opts, retries - 1)
          end

        :idle_unload ->
          {:error, :session_start_failed}

        result ->
          result
      end
    end
  end

  def call_live(pid, marker, fun) do
    fun.(pid)
  catch
    :exit, {{:shutdown, :idle_unload}, {GenServer, :call, [^pid | _]}} ->
      :idle_unload

    :exit, {:noproc, {GenServer, :call, [^pid | _]}} = reason ->
      if Supervisor.idly_retired?(marker), do: :idle_unload, else: exit(reason)
  end

  def recover_active_sessions(opts \\ []) when is_list(opts) do
    table = Keyword.get(opts, :catalog_table, @default_catalog_table)

    table
    |> Catalog.list_sessions()
    |> Enum.each(fn entry ->
      if entry.active and entry.status == "ok" do
        case ensure_session_started(entry, opts, []) do
          {:ok, _pid, _marker} ->
            :ok

          {:error, reason} ->
            kind =
              if reason in [:harness_unavailable, :workspace_unavailable],
                do: reason,
                else: :session_start_failed

            Logger.warning("Session #{entry.session_id}: boot recovery unavailable (#{kind})")
        end
      end
    end)

    :ok
  end

  def backfill_catalog_branches(opts) do
    if Keyword.get(opts, :storage_mod, H.Storage.File) == H.Storage.File do
      table = Keyword.get(opts, :catalog_table, @default_catalog_table)
      catalog = Keyword.get(opts, :catalog, @default_catalog)

      table
      |> Catalog.list_sessions()
      |> Stream.filter(&match?(%{status: "ok", active: false, branches: nil}, &1))
      |> Stream.chunk_every(64)
      |> Enum.each(fn entries ->
        summaries =
          for entry <- entries,
              {:ok, branches} <- [ColdSession.branch_summaries(entry, opts)],
              into: %{},
              do: {entry.session_id, branches}

        :ok = Catalog.backfill_branches(catalog, summaries)
      end)
    end

    :ok
  end

  defp retry_origin(entry, call_opts) do
    if call_opts[:preserve_archive], do: entry, else: %{entry | archived: false}
  end

  defp ensure_runtime_open(opts) do
    case opts[:maintenance_table] do
      nil ->
        :ok

      table ->
        if :ets.lookup_element(table, :open, 2, false) == true,
          do: :ok,
          else: {:error, :daemon_draining}
    end
  rescue
    ArgumentError -> {:error, :daemon_draining}
  end

  defp ensure_archive_unchanged(%{archived: archived}, %{archived: archived}), do: :ok

  defp ensure_archive_unchanged(_before, _after),
    do: {:error, {:conflict, "session archive changed"}}

  defp ensure_session_started(entry, opts, init_opts) do
    catalog = Keyword.get(opts, :catalog, @default_catalog)

    if Map.get(entry, :archived) == true do
      _ = Catalog.safe_set_archived(catalog, entry.session_id, false, needs_attention: true)
    end

    ensure_session_started_preserving_archive(%{entry | archived: false}, opts, init_opts)
  end

  defp ensure_session_started_preserving_archive(entry, opts, init_opts) do
    ensure_runtime(entry, opts, init_opts, System.monotonic_time(:millisecond) + 5_000)
  end

  defp ensure_runtime(entry, opts, init_opts, deadline) do
    sid = entry.session_id
    registry = Keyword.get(opts, :registry, @default_registry)

    case lookup_live_server(registry, sid) do
      {:ok, _pid, _marker} = live ->
        live

      :not_running ->
        # Wait for the old wrapper to finish its exit notification, or for a
        # coordinator that is starting under an already-registered wrapper.
        case Supervisor.lookup_wrapper(registry, sid) do
          wrapper when is_pid(wrapper) ->
            await_runtime(entry, opts, init_opts, deadline, wrapper)

          nil ->
            start_runtime(entry, opts, init_opts, deadline)
        end
    end
  end

  defp start_runtime(entry, opts, init_opts, deadline) do
    runtime_sup = Keyword.get(opts, :runtime_sup, @default_runtime_sup)
    registry = Keyword.get(opts, :registry, @default_registry)

    with :ok <- ensure_runtime_open(opts),
         {:ok, sup_opts} <- build_session_sup_opts(entry, opts, init_opts) do
      case DynamicSupervisor.start_child(runtime_sup, {Supervisor, sup_opts}) do
        {:ok, sup_pid} ->
          case lookup_live_server(registry, entry.session_id) do
            {:ok, _pid, _marker} = live ->
              Catalog.safe_broadcast_live_state(
                Keyword.get(opts, :catalog, @default_catalog),
                entry.session_id
              )

              live

            :not_running ->
              await_runtime(entry, opts, init_opts, deadline, sup_pid)
          end

        {:error, {:already_started, sup_pid}} ->
          await_runtime(entry, opts, init_opts, deadline, sup_pid)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp await_runtime(entry, opts, init_opts, deadline, wrapper_pid) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      registry = Keyword.get(opts, :registry, @default_registry)
      wait_for_wrapper_change(wrapper_pid, registry, entry.session_id, min(remaining, 25))
      table = Keyword.get(opts, :catalog_table, @default_catalog_table)

      with {:ok, current} <- Catalog.get_session(entry.session_id, table),
           :ok <- Validation.ensure_not_quarantined(current),
           :ok <- ensure_archive_unchanged(entry, current) do
        ensure_runtime(current, opts, init_opts, deadline)
      end
    else
      {:error, :session_start_failed}
    end
  end

  defp wait_for_wrapper_change(wrapper_pid, registry, sid, wait_ms) when is_pid(wrapper_pid) do
    ref = Process.monitor(wrapper_pid)

    case lookup_live_server(registry, sid) do
      {:ok, _pid, _marker} ->
        Process.demonitor(ref, [:flush])
        :ok

      :not_running ->
        receive do
          {:DOWN, ^ref, :process, ^wrapper_pid, _reason} -> :ok
        after
          wait_ms ->
            Process.demonitor(ref, [:flush])
            :ok
        end
    end
  end

  defp wait_for_wrapper_change(_wrapper_pid, _registry, _sid, wait_ms) do
    receive do
    after
      min(wait_ms, 5) -> :ok
    end
  end

  defp build_session_sup_opts(entry, opts, init_opts) do
    with {:ok, entry} <- reconcile_harness_index(entry, opts) do
      do_build_session_sup_opts(entry, opts, init_opts)
    end
  end

  defp reconcile_harness_index(entry, opts) do
    if Keyword.get(opts, :storage_mod, H.Storage.File) == H.Storage.File do
      storage_opts = H.Session.Server.Recovery.build_storage_opts(opts, entry.session_id)

      with {:ok, store} <- H.Storage.File.open_read_only(storage_opts) do
        result = H.Storage.read_bootstrap(store)
        H.Storage.close(store)

        case result do
          {:ok, %{session_meta: meta}, _} ->
            id =
              Map.get(meta || %{}, :harness_id) || Map.get(meta || %{}, "harness_id") ||
                entry.harness_id

            if id == entry.harness_id do
              {:ok, entry}
            else
              with {:ok, updated} <-
                     Catalog.set_harness(
                       Keyword.get(opts, :catalog, @default_catalog),
                       entry.session_id,
                       id
                     ) do
                {:ok, updated}
              end
            end

          {:error, reason} ->
            {:error, reason}
        end
      end
    else
      {:ok, entry}
    end
  end

  defp do_build_session_sup_opts(entry, opts, init_opts) do
    registry = Keyword.get(opts, :registry, @default_registry)
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)
    catalog = Keyword.get(opts, :catalog, @default_catalog)
    catalog_table = Keyword.get(opts, :catalog_table, @default_catalog_table)
    runtime_sup = Keyword.get(opts, :runtime_sup, @default_runtime_sup)
    workspace_lease = Keyword.get(opts, :workspace_lease, @default_workspace_lease)
    storage_mod = Keyword.get(opts, :storage_mod, H.Storage.File)
    storage_opts = Keyword.get(opts, :storage_opts, [])
    data_dir = Keyword.get(opts, :data_dir) || Application.get_env(:harness, :data_dir)
    env_id = Map.get(entry, :env_id) || "host"
    harness_id = Map.get(entry, :harness_id) || "coding"
    session_depth = get_in(entry, [:parent, :depth]) || 0
    max_subagent_depth = Keyword.get(opts, :max_subagent_depth, @default_max_subagent_depth)

    workspace =
      case Keyword.fetch(opts, :execution_env) do
        {:ok, env} ->
          {:ok, %{env: env, cwd: entry.cwd}}

        :error ->
          resolve_existing_session_workspace(env_id, entry.cwd, opts)
      end

    with {:ok, %{env: execution_env, cwd: cwd}} when cwd == entry.cwd <- workspace,
         {:ok, harness} <- Harness.resolve(harness_id, opts) do
      harness_opts =
        opts
        |> Keyword.put(:session_depth, session_depth)
        |> Keyword.put(:max_subagent_depth, max_subagent_depth)

      tools = Keyword.get_lazy(opts, :tools, fn -> harness.tools(harness_opts) end)
      explicit_tools = Keyword.get(opts, :tools)

      sup_opts =
        [
          session_id: entry.session_id,
          env_id: env_id,
          harness_id: harness_id,
          cwd: entry.cwd,
          title: entry.title,
          parent: Map.get(entry, :parent),
          role: Map.get(entry, :role),
          registry: registry,
          pubsub: pubsub,
          catalog: catalog,
          catalog_table: catalog_table,
          runtime_sup: runtime_sup,
          workspace_lease: workspace_lease,
          storage_mod: storage_mod,
          storage_opts: storage_opts,
          data_dir: data_dir,
          execution_env: execution_env,
          tools: tools,
          max_subagent_depth: max_subagent_depth
        ]
        |> maybe_put_kw(:explicit_tools, explicit_tools)
        |> maybe_put_kw(:initial_agent, Keyword.get(init_opts, :initial_agent))
        |> maybe_put_kw(:initial_workspace, Keyword.get(init_opts, :initial_workspace))
        |> maybe_copy_kw(opts, :environments)
        |> maybe_copy_kw(opts, :harnesses)
        |> maybe_copy_kw(opts, :observers_server)
        |> maybe_copy_kw(opts, :max_subagent_depth_hard)
        |> maybe_copy_kw(opts, :maintenance_table)
        |> maybe_copy_kw(opts, :provider)
        |> Keyword.put(:provider_config, provider_config(opts))
        |> maybe_copy_kw(opts, :code_mode_audit_child)
        |> maybe_copy_kw(opts, :code_mode_runtime)
        |> maybe_copy_kw(opts, :code_mode_exposure)
        |> maybe_copy_kw(opts, :code_mode_inline_budget)
        |> maybe_copy_kw(opts, :default_model)
        |> maybe_copy_kw(opts, :persist_within_ms)
        |> maybe_copy_kw(opts, :ephemeral_interval_ms)
        |> maybe_copy_kw(opts, :idle_session_timeout_ms)
        |> maybe_copy_kw(opts, :retry_limit)
        |> maybe_copy_kw(opts, :retry_backoff_ms)
        |> maybe_copy_kw(opts, :restart_limit)
        |> maybe_copy_kw(opts, :auto_compaction)
        |> maybe_copy_kw(opts, :compaction_keep_recent_chars)
        |> maybe_copy_kw(opts, :compaction_max_tokens)
        |> maybe_copy_kw(opts, :max_restarts)
        |> maybe_copy_kw(opts, :max_seconds)

      {:ok, sup_opts}
    else
      {:error, :unknown_harness} -> {:error, :harness_unavailable}
      _ -> {:error, :workspace_unavailable}
    end
  end

  defp resolve_existing_session_workspace(env_id, cwd, opts) do
    case EnvRegistry.resolve_workspace(env_id, cwd, opts) do
      {:ok, ws} ->
        {:ok, ws}

      {:error, reason} when reason in [:enoent, :enotdir] ->
        with {:ok, base_env, desc} <- EnvRegistry.fetch_env(env_id, opts),
             {:ok, fallback_env} <- build_missing_cwd_env(base_env, desc, cwd) do
          {:ok, %{env: fallback_env, cwd: cwd}}
        else
          _ -> {:error, :workspace_unavailable}
        end

      {:error, _} ->
        {:error, :workspace_unavailable}
    end
  end

  defp build_missing_cwd_env({mod, state} = base_env, desc, cwd) do
    cond do
      desc.kind == "host" ->
        {:ok, H.ExecutionEnv.Host.new(cwd, env_id: desc.id)}

      is_map(state) and Map.has_key?(state, :cwd) ->
        case ExecutionEnv.resolve_path(base_env, cwd) do
          {:ok, resolved} -> {:ok, {mod, %{state | cwd: resolved}}}
          _ -> {:error, :workspace_unavailable}
        end

      true ->
        {:ok, base_env}
    end
  rescue
    _ -> {:error, :workspace_unavailable}
  catch
    :exit, _ -> {:error, :workspace_unavailable}
  end

  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, key, val), do: Keyword.put(opts, key, val)

  defp maybe_copy_kw(dst, src, key) do
    case Keyword.fetch(src, key) do
      {:ok, val} -> Keyword.put(dst, key, val)
      :error -> dst
    end
  end
end
