defmodule HWeb.Backend.InVM do
  @moduledoc """
  In-VM `HWeb.Backend` adapter calling `H.Daemon` directly and managing
  `H.PubSub` (`Registry`) subscriptions inside the shared BEAM VM.
  """

  @behaviour HWeb.Backend

  @default_pubsub H.PubSub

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
    |> Enum.map(&normalize_harness/1)
  end

  defp normalize_harness(h) when is_map(h) do
    base = %{
      id: h["id"],
      name: h["name"],
      description: h["description"]
    }

    case Map.fetch(h, "aliases") do
      {:ok, aliases} when is_list(aliases) -> Map.put(base, :aliases, aliases)
      _ -> base
    end
  end

  @impl HWeb.Backend
  def browse_workspace(params \\ %{}, opts \\ []) do
    H.Daemon.browse_workspace(params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def stream_workspace(params, emit, opts) do
    H.Daemon.stream_workspace(params, emit, daemon_opts(opts))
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
    H.Daemon.list_sessions(params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def create_session(params, opts \\ []) do
    H.Daemon.create_session(params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def read_workspace_agents(env_id, cwd, opts \\ []),
    do: H.Daemon.read_workspace_agents(env_id, cwd, daemon_opts(opts))

  @impl HWeb.Backend
  def save_workspace_agents(env_id, cwd, revision, text, opts \\ []),
    do: H.Daemon.save_workspace_agents(env_id, cwd, revision, text, daemon_opts(opts))

  @impl HWeb.Backend
  def open_workspace_review(params, opts \\ []),
    do: H.Daemon.open_workspace_review(params, daemon_opts(opts))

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
    H.Daemon.get_session_detail(session_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def get_session_tree(session_id, opts \\ []) do
    H.Daemon.get_session_tree(session_id, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def scan_entries(session_id, conversation_id, params \\ %{}, opts \\ []) do
    H.Daemon.scan_entries(session_id, conversation_id, params, daemon_opts(opts))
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
  def triage_session(session_id, params, opts \\ []) do
    H.Daemon.triage_session(session_id, params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def stop_session(session_id, params \\ %{}, opts \\ []) do
    H.Daemon.stop_session(session_id, params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def archive_session(session_id, params \\ %{}, opts \\ []) do
    H.Daemon.archive_session(session_id, params, daemon_opts(opts))
  end

  @impl HWeb.Backend
  def fork_session(session_id, params, opts \\ []) do
    H.Daemon.fork_session(session_id, params, daemon_opts(opts))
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
    resolved = daemon_opts(opts)

    case H.Daemon.subscribe_sessions(subscriber_pid, resolved) do
      {:ok, result} ->
        ensure_catalog_registered(resolved, subscriber_pid)
        {:ok, result}

      {:error, _} = err ->
        err
    end
  end

  @impl HWeb.Backend
  def unsubscribe_sessions(opts \\ []) do
    resolved = daemon_opts(opts)
    pubsub = Keyword.get(resolved, :pubsub, @default_pubsub)

    if not is_nil(pubsub) and not is_nil(Process.whereis(pubsub)) do
      Registry.unregister(pubsub, :catalog)
    end

    :ok
  end

  @impl HWeb.Backend
  def subscribe_conversation(
        session_id,
        conversation_id,
        subscriber_pid,
        last_event_id \\ nil,
        opts \\ []
      ) do
    resolved = daemon_opts(opts)

    case H.Daemon.subscribe_conversation(
           session_id,
           conversation_id,
           subscriber_pid,
           last_event_id,
           resolved
         ) do
      {:ok, result} ->
        ensure_registered(resolved, session_id, conversation_id, subscriber_pid)
        {:ok, result}

      {:error, _} = err ->
        err
    end
  end

  @impl HWeb.Backend
  def unsubscribe_conversation(session_id, conversation_id, opts \\ []) do
    resolved = daemon_opts(opts)
    pubsub = Keyword.get(resolved, :pubsub, @default_pubsub)

    with cid when is_integer(cid) <- parse_cid(conversation_id),
         true <- not is_nil(pubsub) and not is_nil(Process.whereis(pubsub)) do
      Registry.unregister(pubsub, {:conversation, session_id, cid})
    end

    :ok
  end

  defp ensure_catalog_registered(resolved, subscriber_pid) do
    pubsub = Keyword.get(resolved, :pubsub, @default_pubsub)

    if subscriber_pid == self() and not is_nil(pubsub) and not is_nil(Process.whereis(pubsub)) and
         :catalog not in Registry.keys(pubsub, self()) do
      Registry.register(pubsub, :catalog, nil)
    end

    :ok
  end

  defp ensure_registered(resolved, session_id, conversation_id, subscriber_pid) do
    pubsub = Keyword.get(resolved, :pubsub, @default_pubsub)

    if subscriber_pid == self() and not is_nil(pubsub) do
      case parse_cid(conversation_id) do
        cid when is_integer(cid) ->
          topic = {:conversation, session_id, cid}

          if topic not in Registry.keys(pubsub, self()) do
            Registry.register(pubsub, topic, nil)
          end

        nil ->
          :ok
      end
    end

    :ok
  end

  defp parse_cid(cid) when is_integer(cid) and cid > 0, do: cid

  defp parse_cid(cid) when is_binary(cid) do
    case Integer.parse(cid) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_cid(_), do: nil
end
