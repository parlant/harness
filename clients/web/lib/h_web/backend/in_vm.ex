defmodule HWeb.Backend.InVM do
  @moduledoc """
  In-VM `HWeb.Backend` adapter calling `H.Daemon` directly and managing
  `H.PubSub` (`Registry`) subscriptions inside the shared BEAM VM.
  """

  @behaviour HWeb.Backend

  alias H.Schema
  alias HWeb.CatalogState

  @harness_specs [
    {:id, default: nil},
    {:name, default: nil},
    {:description, default: nil},
    {:aliases, omit_nil: true, cast: :list_or_nil}
  ]

  @entry_specs [
    {:id, default: "", cast: :string},
    {:conversation_id, default: "", cast: :string},
    {:seq, default: nil},
    {:kind, default: nil},
    {:data, default: nil},
    {:created_at, default: nil}
  ]

  @doc "Uses the booted daemon options, with a fixture fallback when no instance is running."
  @spec daemon_opts(keyword()) :: keyword()
  def daemon_opts(opts \\ []) when is_list(opts) do
    H.Daemon.instance_options() ||
      Keyword.merge(Application.get_env(:harness_web, :daemon_opts, []), opts)
  end

  @impl HWeb.Backend
  def list_environments(opts \\ []) do
    H.Daemon.list_environments(daemon_opts(opts))
  end

  @impl HWeb.Backend
  def list_harnesses(opts \\ []) do
    opts
    |> daemon_opts()
    |> H.Daemon.list_harnesses()
    |> Enum.map(&H.Schema.extract_fields(&1, @harness_specs))
  end

  @impl HWeb.Backend
  def browse_workspace(params \\ %{}, opts \\ []) do
    with {:ok, view} <- H.Daemon.browse_workspace(params, daemon_opts(opts)) do
      {:ok, %{view | directories: Enum.map(view.directories, &normalize_directory/1)}}
    end
  end

  @impl HWeb.Backend
  def stream_workspace(params, emit, opts) do
    wrapped_emit = fn
      %{type: "directories", directories: dirs} = frame when is_list(dirs) ->
        emit.(%{frame | directories: Enum.map(dirs, &normalize_directory/1)})

      frame ->
        emit.(frame)
    end

    H.Daemon.stream_workspace(params, wrapped_emit, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def list_files(params \\ %{}, opts \\ []) do
    H.Daemon.list_files(params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def list_session_files(session_id, params \\ %{}, opts \\ []) do
    H.Daemon.list_session_files(session_id, params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def list_sessions(params \\ %{}, opts \\ []) do
    with {:ok, sessions} <- H.Daemon.list_sessions(params, daemon_opts(opts)) do
      {:ok, Enum.map(sessions, &CatalogState.normalize_session/1)}
    end
  end

  @impl HWeb.Backend
  def change_session_harness(session_id, harness_id, opts \\ []) do
    with {:ok, %{session: session}} <-
           H.Daemon.change_session_harness(session_id, harness_id, daemon_opts(opts)) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def create_session(params, opts \\ []) do
    with {:ok, %{session: session} = resp} <- H.Daemon.create_session(params, daemon_opts(opts)) do
      {:ok, %{resp | session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def read_workspace_agents(env_id, cwd, opts \\ []),
    do: H.Daemon.read_workspace_agents(env_id, cwd, daemon_opts(opts))

  @impl HWeb.Backend
  def save_workspace_agents(env_id, cwd, revision, text, opts \\ []),
    do: H.Daemon.save_workspace_agents(env_id, cwd, revision, text, daemon_opts(opts))

  @impl HWeb.Backend
  def open_workspace_review(params, opts \\ []) do
    with {:ok, %{session: session} = resp} <-
           H.Daemon.open_workspace_review(params, daemon_opts(opts)) do
      {:ok, %{resp | session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def list_workspace_presets(opts \\ []) do
    H.Daemon.list_workspace_presets(daemon_opts(opts))
  end

  @impl HWeb.Backend
  def save_workspace_preset(params, opts \\ []) do
    H.Daemon.save_workspace_preset(params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def set_default_workspace_preset(preset_id, opts \\ []) do
    H.Daemon.set_default_workspace_preset(preset_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def delete_workspace_preset(preset_id, opts \\ []) do
    H.Daemon.delete_workspace_preset(preset_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def get_workbench(workbench_id \\ "default", opts \\ []) do
    H.Daemon.get_workbench(workbench_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def open_workbench(params \\ %{}, opts \\ []) do
    H.Daemon.open_workbench(params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def update_workbench(workbench_id, action_args, opts \\ []) do
    H.Daemon.update_workbench(workbench_id, action_args, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def review_workspace(sid, params, opts \\ []),
    do: H.Daemon.review_workspace(sid, params, daemon_opts(opts))

  @impl HWeb.Backend
  def read_review_file(sid, path, source, opts \\ []) do
    {offset_opts, rest} = Keyword.split(opts, [:offset])
    H.Daemon.read_review_file(sid, path, source, offset_opts ++ daemon_opts(rest))
  end

  @impl HWeb.Backend
  def save_review_file(sid, path, revision, text, opts \\ []),
    do: H.Daemon.save_review_file(sid, path, revision, text, daemon_opts(opts))

  @impl HWeb.Backend
  def get_session_detail(session_id, opts \\ []) do
    with {:ok, %{session: session} = detail} <-
           H.Daemon.get_session_detail(session_id, daemon_opts(opts)) do
      {:ok, %{detail | session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def get_session_tree(session_id, opts \\ []) do
    with {:ok, %{session: session} = tree} <-
           H.Daemon.get_session_tree(session_id, daemon_opts(opts)) do
      {:ok, %{tree | session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def scan_entries(session_id, conversation_id, params \\ %{}, opts \\ []) do
    with {:ok, page} <-
           H.Daemon.scan_entries(session_id, conversation_id, params, daemon_opts(opts)) do
      {:ok,
       %{
         items: Enum.map(page.items, &Schema.extract_fields(&1, @entry_specs)),
         next_cursor: page.next_cursor
       }}
    end
  end

  @impl HWeb.Backend
  def get_extension_status(session_id, conversation_id, opts \\ []) do
    H.Daemon.extension_status(session_id, conversation_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def list_models(opts \\ []) do
    H.Daemon.list_models(daemon_opts(opts))
  end

  @impl HWeb.Backend
  def list_all_stock_models(opts \\ []) do
    H.Daemon.list_all_stock_models(daemon_opts(opts))
  end

  @impl HWeb.Backend
  def execute_command(session_id, envelope, opts \\ []) do
    H.Daemon.execute_command(session_id, envelope, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def deliver_signal(session_id, params, opts \\ []) do
    H.Daemon.deliver_signal(session_id, params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def triage_branch(session_id, cid, params, opts \\ []) do
    with {:ok, %{session: session}} <-
           H.Daemon.triage_branch(session_id, cid, params, daemon_opts(opts)) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def triage_session(session_id, params, opts \\ []) do
    with {:ok, %{session: session}} <-
           H.Daemon.triage_session(session_id, params, daemon_opts(opts)) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def stop_session(session_id, params \\ %{}, opts \\ []) do
    with {:ok, %{session: session}} <-
           H.Daemon.stop_session(session_id, params, daemon_opts(opts)) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def archive_session(session_id, params \\ %{}, opts \\ []) do
    with {:ok, %{session: session}} <-
           H.Daemon.archive_session(session_id, params, daemon_opts(opts)) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def fork_session(session_id, params, opts \\ []) do
    with {:ok, %{session: session} = resp} <-
           H.Daemon.fork_session(session_id, params, daemon_opts(opts)) do
      {:ok, %{resp | session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def api_keys(opts \\ []) do
    resolved = daemon_opts(opts)
    H.Accounts.api_keys(resolved[:accounts])
  end

  @impl HWeb.Backend
  def put_api_key(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.put_api_key(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def use_api_key(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.use_api_key(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def remove_api_key(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.remove_api_key(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def discover_logins(opts \\ []) do
    resolved = daemon_opts(opts)
    H.Accounts.discover(resolved[:accounts], resolved[:codex_account_policy])
  end

  @impl HWeb.Backend
  def start_login(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.start(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def login_operation(action, params, opts \\ []) when action in [:status, :cancel] do
    resolved = daemon_opts(opts)
    H.Accounts.operation(resolved[:accounts], action, params)
  end

  @impl HWeb.Backend
  def add_account(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.add(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def activate_account(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.activate(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def remove_account(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.remove(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def set_codex_credits(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.set_codex_credits(resolved[:accounts], params, resolved[:codex_account_policy])
    end)
  end

  @impl HWeb.Backend
  def provider_catalog(opts \\ []) do
    resolved = daemon_opts(opts)

    with {:ok, catalog} <- H.Accounts.provider_catalog(resolved[:accounts]) do
      running = resolved |> Keyword.get(:compatible_providers, %{}) |> Map.keys() |> Enum.sort()
      {:ok, Map.put(catalog, :running, running)}
    end
  end

  @impl HWeb.Backend
  def stage_provider(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.stage_provider(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def remove_provider(params, opts \\ []) do
    resolved = daemon_opts(opts)

    H.Daemon.Maintenance.admit(resolved, fn ->
      H.Accounts.remove_provider(resolved[:accounts], params)
    end)
  end

  @impl HWeb.Backend
  def subscribe_sessions(subscriber_pid, opts \\ []) do
    H.Daemon.subscribe_sessions(subscriber_pid, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def unsubscribe_sessions(opts \\ []) do
    H.Daemon.unsubscribe_sessions(daemon_opts(opts))
  end

  @impl HWeb.Backend
  def subscribe_workbench(workbench_id, subscriber_pid, opts \\ []) do
    H.Daemon.subscribe_workbench(workbench_id, subscriber_pid, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def unsubscribe_workbench(workbench_id, opts \\ []) do
    H.Daemon.unsubscribe_workbench(workbench_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def subscribe_conversation(
        session_id,
        conversation_id,
        subscriber_pid,
        last_event_id \\ nil,
        opts \\ []
      ) do
    H.Daemon.subscribe_conversation(
      session_id,
      conversation_id,
      subscriber_pid,
      last_event_id,
      daemon_opts(opts)
    )
  end

  @impl HWeb.Backend
  def unsubscribe_conversation(session_id, conversation_id, opts \\ []) do
    H.Daemon.unsubscribe_conversation(session_id, conversation_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def verify_browser_session(session_token, opts \\ []) do
    resolved = daemon_opts(opts)
    table = Keyword.get(resolved, :auth_table, :h_auth)
    H.Auth.verify_cookie(session_token, table)
  end

  @impl HWeb.Backend
  def create_browser_session(owner_token, opts \\ []) do
    resolved = daemon_opts(opts)
    server = Keyword.get(resolved, :auth_server, H.Auth)
    table = Keyword.get(resolved, :auth_table, :h_auth)
    H.Auth.create_browser_session(owner_token, server, table)
  end

  @impl HWeb.Backend
  def redeem_sign_in_code(code, opts \\ []) do
    resolved = daemon_opts(opts)
    server = Keyword.get(resolved, :auth_server, H.Auth)
    table = Keyword.get(resolved, :auth_table, :h_auth)
    H.Auth.redeem_sign_in_code(code, server, table)
  end

  defp normalize_directory(%{latest_session: latest} = dir) when is_map(latest) do
    %{dir | latest_session: CatalogState.normalize_session(latest)}
  end

  defp normalize_directory(dir), do: dir
end
