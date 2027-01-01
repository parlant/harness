defmodule HWeb.Backend do
  @moduledoc """
  Backend contract decoupling `HWeb` LiveViews and controllers from how
  `:harness` is reached (in-VM `H.Daemon` + `H.PubSub` by default).
  """

  @callback list_environments(keyword()) :: [map()]
  @callback list_harnesses(keyword()) :: [map()]
  @callback browse_workspace(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback stream_workspace(map(), (map() -> :ok | :halt), keyword()) ::
              :ok | :halt | {:error, term()}
  @callback list_files(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback list_session_files(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback list_sessions(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  @callback change_session_harness(String.t(), String.t(), keyword()) ::
              {:ok, %{session: map()}} | {:error, term()}
  @callback create_session(map(), keyword()) ::
              {:ok, %{session: map(), seq: non_neg_integer()}} | {:error, term()}
  @callback read_workspace_agents(String.t(), String.t(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback save_workspace_agents(String.t(), String.t(), String.t(), String.t(), keyword()) ::
              {:ok, String.t()} | {:error, term()}
  @callback open_workspace_review(map(), keyword()) ::
              {:ok, %{session: map(), seq: non_neg_integer()}} | {:error, term()}
  @callback list_workspace_presets(keyword()) ::
              {:ok, %{default_preset_id: String.t(), presets: [map()]}} | {:error, term()}
  @callback save_workspace_preset(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback set_default_workspace_preset(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback delete_workspace_preset(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback get_workbench(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback open_workbench(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback update_workbench(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback subscribe_workbench(String.t(), pid(), keyword()) ::
              {:ok, {:snapshot, non_neg_integer(), binary()}} | {:error, term()}
  @callback unsubscribe_workbench(String.t(), keyword()) :: :ok
  @callback review_workspace(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback read_review_file(String.t(), String.t(), :working | :head | String.t(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback save_review_file(String.t(), String.t(), String.t(), String.t(), keyword()) ::
              {:ok, String.t()} | {:error, term()}
  @callback get_session_detail(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback get_session_tree(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback scan_entries(String.t(), term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback get_extension_status(String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback list_models(keyword()) :: [map()]
  @callback list_all_stock_models(keyword()) :: {:ok, [map()]} | {:error, term()}
  @callback execute_command(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback deliver_signal(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback triage_branch(String.t(), String.t(), map(), keyword()) ::
              {:ok, %{session: map()}} | {:error, term()}
  @callback triage_session(String.t(), map(), keyword()) ::
              {:ok, %{session: map()}} | {:error, term()}
  @callback stop_session(String.t(), map(), keyword()) ::
              {:ok, %{session: map()}} | {:error, term()}
  @callback archive_session(String.t(), map(), keyword()) ::
              {:ok, %{session: map()}} | {:error, term()}
  @callback fork_session(String.t(), map(), keyword()) ::
              {:ok, %{session: map(), seq: non_neg_integer()}} | {:error, term()}
  @callback api_keys(keyword()) :: {:ok, map()} | {:error, term()}
  @callback put_api_key(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback use_api_key(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback remove_api_key(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback discover_logins(keyword()) :: {:ok, map()} | {:error, term()}
  @callback start_login(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback login_operation(:status | :cancel, map(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback add_account(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback activate_account(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback remove_account(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback set_codex_credits(map(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback provider_catalog(keyword()) :: {:ok, map()} | {:error, term()}
  @callback stage_provider(map(), keyword()) :: :ok | {:error, term()}
  @callback remove_provider(map(), keyword()) :: :ok | {:error, term()}
  @callback subscribe_sessions(pid(), keyword()) ::
              {:ok, {:snapshot, non_neg_integer(), binary()}} | {:error, term()}
  @callback unsubscribe_sessions(keyword()) :: :ok
  @callback subscribe_conversation(String.t(), term(), pid(), term(), keyword()) ::
              {:ok,
               {:snapshot, non_neg_integer(), binary()}
               | {:replay, [{non_neg_integer(), binary()}]}}
              | {:error, term()}
  @callback unsubscribe_conversation(String.t(), term(), keyword()) :: :ok
  @callback create_browser_session(String.t(), keyword()) ::
              {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  @callback redeem_sign_in_code(String.t(), keyword()) ::
              {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  @callback verify_browser_session(String.t(), keyword()) :: boolean()

  @optional_callbacks [
    set_codex_credits: 2,
    provider_catalog: 1,
    create_browser_session: 2,
    redeem_sign_in_code: 2,
    verify_browser_session: 2,
    stream_workspace: 3,
    get_workbench: 2,
    open_workbench: 2,
    update_workbench: 3,
    subscribe_workbench: 3,
    unsubscribe_workbench: 2
  ]

  @doc "Returns the configured backend adapter module."
  @spec impl() :: module()
  def impl do
    Application.get_env(:harness_web, :backend, HWeb.Backend.InVM)
  end

  def list_environments(opts \\ []), do: impl().list_environments(opts)

  def list_harnesses(opts \\ []), do: impl().list_harnesses(opts)

  def browse_workspace(params \\ %{}, opts \\ []), do: impl().browse_workspace(params, opts)

  def stream_workspace(params, emit, opts \\ []) do
    backend = impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :stream_workspace, 3) do
      backend.stream_workspace(params, emit, opts)
    else
      with {:ok, view} <- backend.browse_workspace(params, opts),
           :ok <-
             emit.(Map.merge(Map.take(view, [:env_id, :path, :parent_path]), %{type: "opened"})),
           :ok <- emit.(%{type: "directories", directories: view.directories}) do
        emit.(%{type: "done", partial: false})
      end
    end
  end

  def list_files(params \\ %{}, opts \\ []), do: impl().list_files(params, opts)

  def list_session_files(session_id, params \\ %{}, opts \\ []),
    do: impl().list_session_files(session_id, params, opts)

  def list_sessions(params \\ %{}, opts \\ []), do: impl().list_sessions(params, opts)

  def change_session_harness(session_id, harness_id, opts \\ []),
    do: impl().change_session_harness(session_id, harness_id, opts)

  def create_session(params, opts \\ []), do: impl().create_session(params, opts)

  def read_workspace_agents(env_id, cwd, opts \\ []),
    do: impl().read_workspace_agents(env_id, cwd, opts)

  def save_workspace_agents(env_id, cwd, revision, text, opts \\ []),
    do: impl().save_workspace_agents(env_id, cwd, revision, text, opts)

  def open_workspace_review(params, opts \\ []), do: impl().open_workspace_review(params, opts)

  def list_workspace_presets(opts \\ []), do: impl().list_workspace_presets(opts)

  def save_workspace_preset(params, opts \\ []), do: impl().save_workspace_preset(params, opts)

  def set_default_workspace_preset(preset_id, opts \\ []),
    do: impl().set_default_workspace_preset(preset_id, opts)

  def delete_workspace_preset(preset_id, opts \\ []),
    do: impl().delete_workspace_preset(preset_id, opts)

  def get_workbench(workbench_id \\ "default", opts \\ []) do
    backend = impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :get_workbench, 2) do
      backend.get_workbench(workbench_id, opts)
    else
      {:error, :workbench_unavailable}
    end
  end

  def open_workbench(params \\ %{}, opts \\ []) do
    backend = impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :open_workbench, 2) do
      backend.open_workbench(params, opts)
    else
      {:error, :workbench_unavailable}
    end
  end

  def update_workbench(workbench_id, action_args, opts \\ []) do
    backend = impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :update_workbench, 3) do
      backend.update_workbench(workbench_id, action_args, opts)
    else
      {:error, :workbench_unavailable}
    end
  end

  def subscribe_workbench(workbench_id, subscriber_pid, opts \\ []) do
    backend = impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :subscribe_workbench, 3) do
      backend.subscribe_workbench(workbench_id, subscriber_pid, opts)
    else
      {:error, :workbench_unavailable}
    end
  end

  def unsubscribe_workbench(workbench_id, opts \\ []) do
    backend = impl()

    if Code.ensure_loaded?(backend) and function_exported?(backend, :unsubscribe_workbench, 2) do
      backend.unsubscribe_workbench(workbench_id, opts)
    else
      :ok
    end
  end

  def review_workspace(sid, params, opts \\ []), do: impl().review_workspace(sid, params, opts)

  def read_review_file(sid, path, source, opts \\ []),
    do: impl().read_review_file(sid, path, source, opts)

  def save_review_file(sid, path, revision, text, opts \\ []),
    do: impl().save_review_file(sid, path, revision, text, opts)

  def get_session_detail(session_id, opts \\ []), do: impl().get_session_detail(session_id, opts)

  def get_session_tree(session_id, opts \\ []), do: impl().get_session_tree(session_id, opts)

  def scan_entries(session_id, conversation_id, params \\ %{}, opts \\ []),
    do: impl().scan_entries(session_id, conversation_id, params, opts)

  def get_extension_status(session_id, conversation_id, opts \\ []),
    do: impl().get_extension_status(session_id, conversation_id, opts)

  def list_models(opts \\ []), do: impl().list_models(opts)

  def list_all_stock_models(opts \\ []), do: impl().list_all_stock_models(opts)

  def execute_command(session_id, envelope, opts \\ []),
    do: impl().execute_command(session_id, envelope, opts)

  def deliver_signal(session_id, params, opts \\ []),
    do: impl().deliver_signal(session_id, params, opts)

  def triage_branch(session_id, cid, params, opts \\ []),
    do: impl().triage_branch(session_id, cid, params, opts)

  def triage_session(session_id, params, opts \\ []),
    do: impl().triage_session(session_id, params, opts)

  def stop_session(session_id, params \\ %{}, opts \\ []),
    do: impl().stop_session(session_id, params, opts)

  def archive_session(session_id, params \\ %{}, opts \\ []),
    do: impl().archive_session(session_id, params, opts)

  def fork_session(session_id, params, opts \\ []),
    do: impl().fork_session(session_id, params, opts)

  def api_keys(opts \\ []), do: impl().api_keys(opts)

  def put_api_key(params, opts \\ []), do: impl().put_api_key(params, opts)

  def use_api_key(params, opts \\ []), do: impl().use_api_key(params, opts)

  def remove_api_key(params, opts \\ []), do: impl().remove_api_key(params, opts)

  def discover_logins(opts \\ []), do: impl().discover_logins(opts)

  def start_login(params, opts \\ []), do: impl().start_login(params, opts)

  def login_operation(action, params, opts \\ []),
    do: impl().login_operation(action, params, opts)

  def add_account(params, opts \\ []), do: impl().add_account(params, opts)

  def activate_account(params, opts \\ []), do: impl().activate_account(params, opts)

  def remove_account(params, opts \\ []), do: impl().remove_account(params, opts)

  def set_codex_credits(params, opts \\ []) do
    mod = impl()

    if function_exported?(mod, :set_codex_credits, 2) do
      mod.set_codex_credits(params, opts)
    else
      {:error, :accounts_unavailable}
    end
  end

  def provider_catalog(opts \\ []) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :provider_catalog, 1) do
      mod.provider_catalog(opts)
    else
      {:error, :unavailable}
    end
  end

  def stage_provider(params, opts \\ []), do: impl().stage_provider(params, opts)

  def remove_provider(params, opts \\ []), do: impl().remove_provider(params, opts)

  def subscribe_sessions(subscriber_pid, opts \\ []),
    do: impl().subscribe_sessions(subscriber_pid, opts)

  def unsubscribe_sessions(opts \\ []), do: impl().unsubscribe_sessions(opts)

  def subscribe_conversation(
        session_id,
        conversation_id,
        subscriber_pid,
        last_event_id \\ nil,
        opts \\ []
      ),
      do:
        impl().subscribe_conversation(
          session_id,
          conversation_id,
          subscriber_pid,
          last_event_id,
          opts
        )

  def unsubscribe_conversation(session_id, conversation_id, opts \\ []),
    do: impl().unsubscribe_conversation(session_id, conversation_id, opts)
end
