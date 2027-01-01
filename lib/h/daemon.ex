defmodule H.Daemon do
  @moduledoc """
  Transport-agnostic daemon API for `H` sessions, conversations, transcripts,
  SSE subscriptions, and idempotent commands.

  Every function accepts `opts \\ []` so isolated `--no-start` tests and the
  full `H.HTTP` daemon share the exact same contract. Read
  [Local HTTP and SSE API on hiness.dev](https://hiness.dev/docs/protocol/) for
  wire formats, idempotent `request_id` retries, and SSE cursor rules.
  """

  alias H.{
    Catalog,
    Daemon.Boot,
    Daemon.Coordinator,
    Daemon.Maintenance,
    Daemon.Projections,
    Daemon.Review,
    Daemon.Sessions,
    Daemon.Subscriptions,
    Daemon.Workspace,
    Daemon.WorkspaceAgents,
    Daemon.WorkspaceScan,
    EnvRegistry,
    Harness,
    Workbench,
    WorkspacePresets
  }

  @default_pubsub H.PubSub

  @doc "Returns the running instance's validated daemon options, or `nil` when not booted."
  @spec instance_options() :: keyword() | nil
  def instance_options, do: Boot.options()

  @doc "Lists startup-loaded extensions for the running daemon."
  @spec list_extensions(keyword()) :: {:ok, map()} | {:error, term()}
  def list_extensions(opts \\ []) when is_list(opts) do
    opts = if opts == [], do: instance_options() || [], else: opts
    Maintenance.extensions_status(opts)
  end

  @doc "Lists configured harness profile descriptors (`\"coding\"` first)."
  @spec list_harnesses(keyword()) :: [map()]
  defdelegate list_harnesses(opts \\ []), to: Harness

  @doc "Changes a session's harness only while its root conversation has no content or work."
  @spec change_session_harness(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defdelegate change_session_harness(session_id, harness_id, opts \\ []), to: Sessions

  @doc "Lists configured execution environments (`\"host\"` plus any custom/remote environments)."
  @spec list_environments(keyword()) :: [map()]
  defdelegate list_environments(opts \\ []), to: EnvRegistry

  @doc """
  Browses directories in an execution environment (`GET /api/v1/fs`), enriching
  each child directory with `H.Catalog` session counts/recency and listing
  sessions rooted directly at `path`.
  """
  @spec browse_workspace(map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :unknown_environment
             | :workspace_unavailable
             | {:bad_request, String.t()}}
  def browse_workspace(query_params \\ %{}, opts \\ [])
      when is_map(query_params) and is_list(opts) do
    Workspace.browse(query_params, opts, &Catalog.wire_session(&1, opts))
  end

  @doc """
  Streams an ephemeral Workspace listing to a callback (`GET /api/v1/fs/stream`).
  The callback returns `:ok` to request more or any other value to stop.
  """
  @spec stream_workspace(map(), (map() -> :ok | term()), keyword()) :: term()
  def stream_workspace(query, emit, opts \\ []) do
    {_, result} =
      stream_workspace(
        query,
        :ok,
        fn frame, _ ->
          case emit.(frame) do
            :ok -> {:cont, :ok}
            other -> {:halt, other}
          end
        end,
        opts
      )

    result
  end

  @doc false
  @spec stream_workspace(
          map(),
          acc,
          (map(), acc -> {:cont, acc} | {:halt, acc}),
          keyword()
        ) :: {:cont, acc} | {:halt, acc}
        when acc: var
  def stream_workspace(query, acc, emit, opts) do
    WorkspaceScan.stream(query, acc, emit, opts)
  end

  @doc "Environment-scoped bounded recursive file discovery (`GET /api/v1/fs/files`)."
  @spec list_files(map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :unknown_environment
             | :workspace_unavailable
             | {:forbidden, String.t()}
             | {:bad_request, String.t()}}
  defdelegate list_files(query_params \\ %{}, opts \\ []), to: Workspace

  @doc "Environment-scoped bounded read-only UTF-8 file reader (`GET /api/v1/fs/file`)."
  @spec read_file(map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :unknown_environment
             | :workspace_unavailable
             | {:forbidden, String.t()}
             | {:bad_request, String.t()}}
  defdelegate read_file(query_params \\ %{}, opts \\ []), to: Workspace

  @doc "Session-scoped bounded recursive file discovery (`GET /api/v1/sessions/:sid/files`)."
  @spec list_session_files(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate list_session_files(session_id, query_params \\ %{}, opts \\ []), to: Workspace

  @doc "Session-scoped bounded read-only UTF-8 file reader (`GET /api/v1/sessions/:sid/file`)."
  @spec read_session_file(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate read_session_file(session_id, query_params \\ %{}, opts \\ []), to: Workspace

  @doc "Reads an existing root AGENTS.md without creating a session."
  @spec read_workspace_agents(String.t(), String.t(), keyword()) ::
          {:ok, %{text: String.t(), revision: String.t()}} | {:error, term()}
  def read_workspace_agents(env_id, cwd, opts \\ []) do
    WorkspaceAgents.read(env_id, cwd, opts)
  end

  @doc "Saves an existing root AGENTS.md under the workspace writer lease."
  @spec save_workspace_agents(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def save_workspace_agents(env_id, cwd, revision, text, opts \\ []) do
    Maintenance.admit(opts, fn -> WorkspaceAgents.save(env_id, cwd, revision, text, opts) end)
  end

  @doc "Browses workspace directories, Git history, or a commit in the session's execution environment."
  @spec review_workspace(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate review_workspace(session_id, params, opts \\ []), to: Review

  @doc "Reads a bounded review file from the worktree, HEAD, or a pinned commit."
  @spec read_review_file(String.t(), String.t(), atom() | String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defdelegate read_review_file(session_id, path, source, opts \\ []), to: Review

  @doc "Saves an existing text file if its revision still matches, under the workspace lease."
  @spec save_review_file(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate save_review_file(session_id, path, revision, text, opts \\ []), to: Review

  @doc "Opens a dedicated review session, reusing the last one for this workspace while empty."
  @spec open_workspace_review(map(), keyword()) ::
          {:ok, %{session: map(), seq: non_neg_integer()}} | {:error, term()}
  defdelegate open_workspace_review(params, opts \\ []), to: Review

  @doc "Lists built-in and user-defined workspace layout presets plus the active default preset ID."
  @spec list_workspace_presets(keyword()) ::
          {:ok, %{default_preset_id: String.t(), presets: [map()]}}
  def list_workspace_presets(opts \\ []) when is_list(opts) do
    WorkspacePresets.list_presets(opts)
  end

  @doc "Creates or updates a user-defined workspace layout preset."
  @spec save_workspace_preset(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def save_workspace_preset(params, opts \\ []) when is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> WorkspacePresets.save_preset(params, opts) end)
  end

  @doc "Deletes a user-defined workspace layout preset by ID."
  @spec delete_workspace_preset(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def delete_workspace_preset(preset_id, opts \\ []) when is_list(opts) do
    Maintenance.admit(opts, fn -> WorkspacePresets.delete_preset(preset_id, opts) end)
  end

  @doc "Sets the default workspace layout preset used for newly created sessions."
  @spec set_default_workspace_preset(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_default_workspace_preset(preset_id, opts \\ []) when is_list(opts) do
    Maintenance.admit(opts, fn -> WorkspacePresets.set_default_preset(preset_id, opts) end)
  end

  @doc "Fetches the wire snapshot of a standalone workbench instance (`\"default\"` or per-tab ID)."
  @spec get_workbench(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_workbench(workbench_id \\ "default", opts \\ []) when is_list(opts) do
    Workbench.get_workbench(workbench_id, opts)
  end

  @doc "Opens or clones a live workbench instance, optionally binding `{session_id, conversation_id}`."
  @spec open_workbench(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def open_workbench(params \\ %{}, opts \\ []) when is_map(params) and is_list(opts) do
    Maintenance.admit(opts, fn -> Workbench.open_workbench(params, opts) end)
  end

  @doc "Applies a layout, preset, or session-binding action to `workbench_id`."
  @spec update_workbench(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_workbench(workbench_id, action_args, opts \\ [])
      when is_map(action_args) and is_list(opts) do
    Maintenance.admit(opts, fn -> Workbench.apply_action(workbench_id, action_args, opts) end)
  end

  @doc "Subscribes `subscriber_pid` to `{:workbench, workbench_id}` and returns `{:ok, {:snapshot, seq, json_bin}}`."
  @spec subscribe_workbench(String.t(), pid(), keyword()) ::
          {:ok, {:snapshot, non_neg_integer(), binary()}} | {:error, term()}
  def subscribe_workbench(workbench_id, subscriber_pid, opts \\ [])
      when is_pid(subscriber_pid) and is_list(opts) do
    Workbench.subscribe(workbench_id, subscriber_pid, opts)
  end

  @doc "Unregisters `self()` from `H.PubSub` topic `{:workbench, workbench_id}`."
  @spec unsubscribe_workbench(String.t(), keyword()) :: :ok
  def unsubscribe_workbench(workbench_id, opts \\ []) when is_list(opts) do
    Workbench.unsubscribe(workbench_id, opts)
  end

  @doc "Lists models from the configured `H.Provider`."
  @spec list_models(keyword()) :: [map()]
  defdelegate list_models(opts \\ []), to: Coordinator

  @doc "Lists the configured provider's full stock model catalog, if supported."
  @spec list_all_stock_models(keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate list_all_stock_models(opts \\ []), to: Coordinator

  @doc "Lists sessions directly from `H.Catalog` ETS without waking unloaded sessions."
  @spec list_sessions(keyword()) :: [map()]
  def list_sessions(opts \\ [])

  def list_sessions(opts) when is_list(opts), do: Sessions.list_sessions(opts)

  @doc "Lists sessions filtered by `env_id`, `cwd`, optional `subtree`, `archived`, and `include_subsessions`."
  @spec list_sessions(map(), keyword()) :: {:ok, [map()]} | {:error, {:bad_request, String.t()}}
  def list_sessions(query_params, opts) when is_map(query_params) and is_list(opts),
    do: Sessions.list_sessions(query_params, opts)

  @doc "Idempotently creates (or attaches to) a session, persists it in `H.Catalog`, and starts its coordinator."
  @spec create_session(map(), keyword()) ::
          {:ok, %{session: map(), seq: non_neg_integer()}}
          | {:error, {:bad_request, String.t()} | {:conflict, String.t()} | term()}
  defdelegate create_session(params, opts \\ []), to: Sessions

  @doc "Updates a session's `needs_attention` flag or `tags` without waking it."
  @spec triage_session(String.t(), map(), keyword()) ::
          {:ok, %{session: map()}}
          | {:error, :not_found | {:bad_request, String.t()} | term()}
  defdelegate triage_session(session_id, params, opts \\ []), to: Sessions

  @doc "Updates one branch's display title, read flag, or archive flag without waking the session."
  @spec triage_branch(String.t(), term(), map(), keyword()) ::
          {:ok, %{session: map()}}
          | {:error, :not_found | {:bad_request, String.t()} | term()}
  defdelegate triage_branch(session_id, conversation_id, params, opts \\ []), to: Sessions

  @doc "Stops all active runs across all conversations in a session."
  @spec stop_session(String.t(), map(), keyword()) ::
          {:ok, %{session: map()}}
          | {:error,
             :not_found | {:bad_request, String.t()} | {:quarantined, String.t()} | term()}
  defdelegate stop_session(session_id, params \\ %{}, opts \\ []), to: Sessions

  @doc "Archives (and unloads from RAM) or unarchives a session."
  @spec archive_session(String.t(), map(), keyword()) ::
          {:ok, %{session: map()}}
          | {:error,
             :not_found
             | {:bad_request, String.t()}
             | {:conflict, String.t()}
             | {:quarantined, String.t()}
             | term()}
  defdelegate archive_session(session_id, params \\ %{}, opts \\ []), to: Sessions

  @doc "Forks a session's visible conversation history into a new session bound to a target `cwd`."
  @spec fork_session(String.t(), map(), keyword()) ::
          {:ok, %{session: map(), seq: non_neg_integer()}}
          | {:error,
             :not_found
             | {:bad_request, String.t()}
             | {:conflict, String.t()}
             | {:quarantined, String.t()}
             | term()}
  defdelegate fork_session(source_session_id, params, opts \\ []), to: Sessions

  @doc "Returns session detail, conversation ancestry forest, and live tasks."
  @spec get_session_detail(String.t(), keyword()) ::
          {:ok, %{session: map(), conversations: [map()], tasks: [map()]}}
          | {:error, :not_found | {:quarantined, String.t()} | term()}
  defdelegate get_session_detail(session_id, opts \\ []), to: Projections

  @doc "Returns a bounded, read-only session-wide entry tree across all conversations and branches."
  @spec get_session_tree(String.t(), keyword()) ::
          {:ok, %{session: map(), conversations: [map()], nodes: [map()], truncated: boolean()}}
          | {:error, :not_found | {:quarantined, String.t()} | term()}
  defdelegate get_session_tree(session_id, opts \\ []), to: Projections

  @doc "Returns the read-only extension status projection for a conversation's configured model."
  @spec extension_status(String.t(), term(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found | {:bad_request, String.t()} | {:quarantined, String.t()} | term()}
  defdelegate extension_status(session_id, conversation_id, opts \\ []), to: Projections

  @doc "Scans cursor-paged raw transcript entries for a conversation."
  @spec scan_entries(String.t(), term(), map(), keyword()) ::
          {:ok, %{items: [map()], next_cursor: nil | String.t()}}
          | {:error, :not_found | {:bad_request, String.t()} | term()}
  defdelegate scan_entries(session_id, conversation_id, query_params \\ %{}, opts \\ []),
    to: Projections

  @doc "Subscribes `subscriber_pid` to `:catalog` events and returns an atomic catalog snapshot."
  @spec subscribe_sessions(pid(), keyword()) ::
          {:ok, {:snapshot, non_neg_integer(), binary()}} | {:error, term()}
  defdelegate subscribe_sessions(subscriber_pid, opts \\ []), to: Subscriptions

  @doc "Unsubscribes the calling process from `:catalog` events on `H.PubSub`."
  @spec unsubscribe_sessions(keyword()) :: :ok
  defdelegate unsubscribe_sessions(opts \\ []), to: Subscriptions

  @doc "Unsubscribes the calling process from `{:conversation, session_id, cid}` events on `H.PubSub`."
  @spec unsubscribe_conversation(String.t(), term(), keyword()) :: :ok
  defdelegate unsubscribe_conversation(session_id, conversation_id, opts \\ []), to: Subscriptions

  @doc "Broadcasts a `{:wait_signal, topic}` wake event to coordinators parked on `topic`."
  @spec broadcast_wait_signal(String.t(), atom() | nil) :: :ok
  defdelegate broadcast_wait_signal(topic, pubsub \\ @default_pubsub), to: Subscriptions

  @doc "Subscribes `subscriber_pid` to `{:conversation, session_id, cid}` and returns a snapshot or replay frames."
  @spec subscribe_conversation(String.t(), term(), pid(), term(), keyword()) ::
          {:ok,
           {:snapshot, non_neg_integer(), binary()}
           | {:replay, [{non_neg_integer(), binary()}]}}
          | {:error, :not_found | {:bad_request, String.t()} | term()}
  defdelegate subscribe_conversation(
                session_id,
                conversation_id,
                subscriber_pid,
                last_event_id_or_nil,
                opts \\ []
              ),
              to: Subscriptions

  @doc "Looks up the durable outcome/status of a submission by `request_id`."
  @spec get_submission(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | {:bad_request, String.t()} | term()}
  defdelegate get_submission(session_id, request_id, opts \\ []), to: Subscriptions

  @doc "Race-free submission settlement watcher on `{:submission, session_id, request_id}`."
  @spec watch_submission(String.t(), String.t(), pid(), keyword()) ::
          {:ok, {:settled, map()} | {:pending, map()}}
          | {:error, :not_found | {:bad_request, String.t()} | term()}
  defdelegate watch_submission(session_id, request_id, subscriber_pid \\ self(), opts \\ []),
    to: Subscriptions

  @doc "Unregisters `self()` from `H.PubSub` topic `{:submission, session_id, request_id}`."
  @spec unwatch_submission(String.t(), String.t(), keyword()) :: :ok
  defdelegate unwatch_submission(session_id, request_id, opts \\ []), to: Subscriptions

  @doc "Formats a submission outcome map into its JSON wire representation."
  @spec wire_submission_outcome(map()) :: map()
  defdelegate wire_submission_outcome(outcome), to: Projections

  @doc "Validates and dispatches a command envelope to `H.Session.Server`."
  @spec execute_command(String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error, :not_found | {:bad_request, String.t()} | {:conflict, String.t()} | term()}
  defdelegate execute_command(session_id, raw_envelope, opts \\ []), to: Sessions

  @doc "Validates and delivers an external wake signal to `H.Session.Server`."
  @spec deliver_signal(String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error, :not_found | {:bad_request, String.t()} | {:conflict, String.t()} | term()}
  defdelegate deliver_signal(session_id, params, opts \\ []), to: Sessions

  @doc "Boot recovery pass: starts supervised runtimes for every unquarantined `active: true` session."
  @spec recover_active_sessions(keyword()) :: :ok
  defdelegate recover_active_sessions(opts \\ []), to: Coordinator

  @doc false
  @spec backfill_catalog_branches(keyword()) :: :ok
  defdelegate backfill_catalog_branches(opts), to: Coordinator

  @doc false
  @spec provider_config(keyword()) :: map()
  defdelegate provider_config(opts), to: Coordinator
end
