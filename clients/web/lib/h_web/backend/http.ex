defmodule HWeb.Backend.HTTP do
  @moduledoc """
  HTTP / Unix domain socket `HWeb.Backend` adapter communicating with a running
  `H.HTTP.Router` daemon via `Req` and supervised SSE stream bridges.

  Delegates connection config resolution to `HWeb.Backend.HTTP.Config`, request
  and NDJSON transport plumbing to `HWeb.Backend.HTTP.Transport`, wire query
  building and response normalization to `HWeb.Backend.HTTP.Wire`, and live SSE
  stream fan-out to `HWeb.Backend.HTTP.SSEBridge`.
  """

  @behaviour HWeb.Backend

  alias HWeb.Backend.HTTP.{Config, SSEBridge, Transport, Wire}
  alias HWeb.CatalogState

  @doc "Resolves HTTP client config (`base_url`, `unix_socket`, redacted `token`, `host`)."
  @spec config(keyword()) :: {:ok, Config.t()} | {:error, term()}
  defdelegate config(opts \\ []), to: Config

  @doc "Configures `:harness_web` `:backend` from environment (`H_WEB_BACKEND=http`)."
  @spec configure_from_env() :: :ok
  defdelegate configure_from_env(), to: Config

  @doc false
  @spec build_req_opts(Config.t(), String.t(), keyword()) :: keyword()
  defdelegate build_req_opts(cfg, path, extra \\ []), to: Transport

  # --- Browser auth callbacks ---

  @impl HWeb.Backend
  def create_browser_session(owner_token, opts \\ []) when is_binary(owner_token) do
    case config(Keyword.put(opts, :token, owner_token)) do
      {:ok, cfg} ->
        Transport.post_browser_auth(cfg, "/api/v1/auth/session", %{"token" => owner_token})

      {:error, _} ->
        {:error, :auth_unavailable}
    end
  end

  @impl HWeb.Backend
  def redeem_sign_in_code(code, opts \\ []) when is_binary(code) do
    case config(Keyword.put(opts, :allow_missing_token, true)) do
      {:ok, cfg} ->
        Transport.post_browser_auth(cfg, "/api/v1/auth/sign-in-link/redeem", %{"code" => code})

      {:error, _} ->
        {:error, :auth_unavailable}
    end
  end

  @impl HWeb.Backend
  def verify_browser_session(cookie, opts \\ [])

  def verify_browser_session(cookie, opts) when is_binary(cookie) and byte_size(cookie) > 0 do
    case config(Keyword.put(opts, :allow_missing_token, true)) do
      {:ok, cfg} ->
        req_opts =
          build_req_opts(cfg, "/api/v1/daemon/status",
            bearer?: false,
            headers: [{"cookie", "h_owner=#{cookie}"}]
          )

        match?({:ok, %Req.Response{status: 200}}, Req.get(req_opts))

      {:error, _} ->
        false
    end
  end

  def verify_browser_session(_, _), do: false

  # --- Environment, workspace, harness, model endpoints ---

  @impl HWeb.Backend
  def list_environments(opts \\ []) do
    case Transport.request(:get, "/api/v1/environments", opts) do
      {:ok, %{"environments" => envs}} when is_list(envs) ->
        Enum.map(envs, &Wire.normalize_environment/1)

      _ ->
        []
    end
  end

  @impl HWeb.Backend
  def list_harnesses(opts \\ []) do
    case Transport.request(:get, "/api/v1/harnesses", opts) do
      {:ok, %{"harnesses" => harnesses}} when is_list(harnesses) ->
        Enum.map(harnesses, &Wire.normalize_harness/1)

      _ ->
        []
    end
  end

  @impl HWeb.Backend
  def browse_workspace(params \\ %{}, opts \\ []) do
    query = Wire.compact_query(params, [:env_id, :path, :include_hidden, :include_subsessions])

    with {:ok, body} <- Transport.get_query("/api/v1/fs", query, opts) do
      {:ok, Wire.normalize_browse_workspace(body)}
    end
  end

  @impl HWeb.Backend
  def stream_workspace(params, emit, opts) do
    with {:ok, cfg} <- config(opts) do
      query = Wire.compact_query(params, [:env_id, :path, :include_hidden])

      case Transport.stream_workspace(cfg, query, emit) do
        :fallback_browse ->
          with {:ok, view} <- browse_workspace(params, opts),
               :ok <-
                 emit.(Map.put(Map.take(view, [:env_id, :path, :parent_path]), :type, "opened")),
               :ok <- emit.(%{type: "directories", directories: view.directories}) do
            emit.(%{type: "done", partial: false})
          end

        other ->
          other
      end
    end
  end

  @impl HWeb.Backend
  def list_files(params \\ %{}, opts \\ []) do
    allowed = [
      :env_id,
      :cwd,
      :query,
      :include_hidden,
      :include_dirs,
      :exclude,
      :limit,
      :max_depth
    ]

    query = Wire.compact_query(params, allowed)

    with {:ok, body} <- Transport.get_query("/api/v1/fs/files", query, opts) do
      {:ok, Wire.normalize_list_files(body)}
    end
  end

  @impl HWeb.Backend
  def list_session_files(session_id, params \\ %{}, opts \\ []) do
    allowed = [:query, :include_hidden, :include_dirs, :exclude, :limit, :max_depth]
    query = Wire.compact_query(params, allowed)
    path = "/api/v1/sessions/#{URI.encode(session_id)}/files"

    with {:ok, body} <- Transport.get_query(path, query, opts) do
      {:ok, Wire.normalize_list_files(body)}
    end
  end

  @impl HWeb.Backend
  def list_models(opts \\ []) do
    case Transport.request(:get, "/api/v1/models", opts) do
      {:ok, %{"models" => models}} when is_list(models) ->
        Enum.map(models, &Wire.normalize_model/1)

      _ ->
        []
    end
  end

  @impl HWeb.Backend
  def list_all_stock_models(opts \\ []) do
    with {:ok, body} <- Transport.request(:get, "/api/v1/stock-models", opts) do
      Wire.normalize_stock_models(body)
    end
  end

  # --- Sessions & reviews ---

  @impl HWeb.Backend
  def list_sessions(params \\ %{}, opts \\ []) do
    query = Wire.compact_query(params, [:env_id, :cwd, :subtree, :archived, :include_subsessions])

    with {:ok, %{"sessions" => sessions}} <-
           Transport.get_query("/api/v1/sessions", query, opts) do
      {:ok, Enum.map(sessions, &CatalogState.normalize_session/1)}
    end
  end

  @impl HWeb.Backend
  def change_session_harness(session_id, harness_id, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/harness"

    with {:ok, %{"session" => session}} <-
           Transport.post_json(path, %{"harness_id" => harness_id}, opts) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def create_session(params, opts \\ []) do
    with {:ok, %{"session" => session, "seq" => seq}} <-
           Transport.post_json("/api/v1/sessions", params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session), seq: seq}}
    end
  end

  @impl HWeb.Backend
  def read_workspace_agents(env_id, cwd, opts \\ []) do
    with {:ok, body} <-
           Transport.get_query(
             "/api/v1/workspaces/agents",
             %{"env_id" => env_id, "cwd" => cwd},
             opts
           ) do
      Wire.normalize_workspace_agents(body)
    end
  end

  @impl HWeb.Backend
  def save_workspace_agents(env_id, cwd, revision, text, opts \\ []) do
    payload = %{"env_id" => env_id, "cwd" => cwd, "revision" => revision, "text" => text}

    with {:ok, %{"revision" => next_revision}} <-
           Transport.post_json("/api/v1/workspaces/agents", payload, opts) do
      {:ok, next_revision}
    end
  end

  @impl HWeb.Backend
  def open_workspace_review(params, opts \\ []) do
    with {:ok, %{"session" => session, "seq" => seq}} <-
           Transport.post_json("/api/v1/workspaces/review", params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session), seq: seq}}
    end
  end

  @impl HWeb.Backend
  def list_workspace_presets(opts \\ []) do
    with {:ok, body} <- Transport.request(:get, "/api/v1/workspace-presets", opts) do
      Wire.normalize_workspace_presets(body)
    end
  end

  @impl HWeb.Backend
  def save_workspace_preset(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/workspace-presets", params, opts) do
      Wire.normalize_save_workspace_preset(body)
    end
  end

  @impl HWeb.Backend
  def set_default_workspace_preset(preset_id, opts \\ []) do
    with {:ok, body} <-
           Transport.post_json(
             "/api/v1/workspace-presets/default",
             %{"preset_id" => preset_id},
             opts
           ) do
      Wire.normalize_default_workspace_preset(body)
    end
  end

  @impl HWeb.Backend
  def delete_workspace_preset(preset_id, opts \\ []) do
    with {:ok, body} <-
           Transport.post_json(
             "/api/v1/workspace-presets/remove",
             %{"preset_id" => preset_id},
             opts
           ) do
      Wire.normalize_delete_workspace_preset(body)
    end
  end

  @impl HWeb.Backend
  def get_workbench(workbench_id \\ "default", opts \\ []) do
    path = "/api/v1/workbenches/#{URI.encode(workbench_id)}"
    Transport.request(:get, path, opts)
  end

  @impl HWeb.Backend
  def open_workbench(params \\ %{}, opts \\ []) do
    Transport.post_json("/api/v1/workbenches", params, opts)
  end

  @impl HWeb.Backend
  def update_workbench(workbench_id, action_args, opts \\ []) do
    path = "/api/v1/workbenches/#{URI.encode(workbench_id)}"
    Transport.post_json(path, action_args, opts)
  end

  @impl HWeb.Backend
  def review_workspace(session_id, params, opts \\ []) do
    query = Wire.build_review_query(params)
    path = "/api/v1/sessions/#{URI.encode(session_id)}/review"

    with {:ok, body} <- Transport.get_query(path, query, opts) do
      {:ok, Wire.normalize_review_browse(body)}
    end
  end

  @impl HWeb.Backend
  def read_review_file(session_id, path, source, opts \\ []) do
    endpoint = "/api/v1/sessions/#{URI.encode(session_id)}/review/file"

    with {:ok, query} <- Wire.build_review_file_query(path, source, opts),
         {:ok, body} <- Transport.get_query(endpoint, query, opts) do
      Wire.normalize_review_file(body)
    end
  end

  @impl HWeb.Backend
  def save_review_file(session_id, path, revision, text, opts \\ []) do
    endpoint = "/api/v1/sessions/#{URI.encode(session_id)}/review/file"
    payload = %{"path" => path, "revision" => revision, "text" => text}

    with {:ok, %{"revision" => new_revision}} <- Transport.post_json(endpoint, payload, opts) do
      {:ok, new_revision}
    end
  end

  @impl HWeb.Backend
  def get_session_detail(session_id, opts \\ []) do
    with {:ok, body} <-
           Transport.request(:get, "/api/v1/sessions/#{URI.encode(session_id)}", opts) do
      {:ok, Wire.normalize_session_detail(body)}
    end
  end

  @impl HWeb.Backend
  def get_session_tree(session_id, opts \\ []) do
    with {:ok, body} <-
           Transport.request(:get, "/api/v1/sessions/#{URI.encode(session_id)}/tree", opts) do
      {:ok, Wire.normalize_session_tree(body)}
    end
  end

  @impl HWeb.Backend
  def scan_entries(session_id, conversation_id, params \\ %{}, opts \\ []) do
    query = Wire.compact_query(params, [:order, :cursor, :limit])
    cid = URI.encode(to_string(conversation_id))
    path = "/api/v1/sessions/#{URI.encode(session_id)}/conversations/#{cid}/entries"

    with {:ok, %{"items" => items} = body} when is_list(items) <-
           Transport.get_query(path, query, opts) do
      {:ok, Wire.normalize_scan_entries(body)}
    end
  end

  @impl HWeb.Backend
  def get_extension_status(session_id, conversation_id, opts \\ []) do
    cid = URI.encode(to_string(conversation_id))
    path = "/api/v1/sessions/#{URI.encode(session_id)}/conversations/#{cid}/extension-status"
    Transport.request(:get, path, opts)
  end

  @impl HWeb.Backend
  def execute_command(session_id, envelope, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/commands"

    with {:ok, body} <- Transport.post_json(path, envelope, opts) do
      {:ok, Wire.normalize_receipt(body)}
    end
  end

  @impl HWeb.Backend
  def deliver_signal(session_id, params, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/signals"

    with {:ok, body} <- Transport.post_json(path, params, opts) do
      {:ok, Wire.normalize_receipt(body)}
    end
  end

  @impl HWeb.Backend
  def triage_branch(session_id, cid, params, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/branches/#{URI.encode(cid)}/triage"

    with {:ok, %{"session" => session}} <- Transport.post_json(path, params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def triage_session(session_id, params, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/triage"

    with {:ok, %{"session" => session}} <- Transport.post_json(path, params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def stop_session(session_id, params \\ %{}, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/stop"

    with {:ok, %{"session" => session}} <- Transport.post_json(path, params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def archive_session(session_id, params \\ %{}, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/archive"

    with {:ok, %{"session" => session}} <- Transport.post_json(path, params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session)}}
    end
  end

  @impl HWeb.Backend
  def fork_session(session_id, params, opts \\ []) do
    path = "/api/v1/sessions/#{URI.encode(session_id)}/fork"

    with {:ok, %{"session" => session, "seq" => seq}} <- Transport.post_json(path, params, opts) do
      {:ok, %{session: CatalogState.normalize_session(session), seq: seq}}
    end
  end

  # --- Accounts & provider catalog ---

  @impl HWeb.Backend
  def api_keys(opts \\ []) do
    with {:ok, %{"providers" => providers}} <-
           Transport.request(:get, "/api/v1/provider-keys", opts) do
      {:ok, %{providers: Enum.map(providers, &Wire.normalize_api_key_profile/1)}}
    end
  end

  @impl HWeb.Backend
  def put_api_key(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-keys/set", params, opts) do
      {:ok, Wire.normalize_key_mutation(body)}
    end
  end

  @impl HWeb.Backend
  def use_api_key(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-keys/use", params, opts) do
      {:ok, Wire.normalize_key_mutation(body)}
    end
  end

  @impl HWeb.Backend
  def remove_api_key(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-keys/remove", params, opts) do
      {:ok, Wire.normalize_key_mutation(body)}
    end
  end

  @impl HWeb.Backend
  def discover_logins(opts \\ []) do
    with {:ok, %{"providers" => providers}} <-
           Transport.request(:get, "/api/v1/provider-logins", opts) do
      {:ok, %{providers: Enum.map(providers, &Wire.normalize_login_provider/1)}}
    end
  end

  @impl HWeb.Backend
  def start_login(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-logins/start", params, opts) do
      {:ok, Wire.normalize_login_flow(body)}
    end
  end

  @impl HWeb.Backend
  def login_operation(action, params, opts \\ []) when action in [:status, :cancel] do
    path =
      case action do
        :status -> "/api/v1/provider-logins/status"
        :cancel -> "/api/v1/provider-logins/cancel"
      end

    with {:ok, body} <- Transport.post_json(path, params, opts) do
      {:ok, Wire.normalize_login_flow(body)}
    end
  end

  @impl HWeb.Backend
  def add_account(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-accounts/add", params, opts) do
      {:ok, %{source: body["source"]}}
    end
  end

  @impl HWeb.Backend
  def activate_account(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-accounts/activate", params, opts) do
      {:ok, %{active: body["active"]}}
    end
  end

  @impl HWeb.Backend
  def remove_account(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-accounts/remove", params, opts) do
      {:ok, %{removed: body["removed"], active: body["active"]}}
    end
  end

  @impl HWeb.Backend
  def set_codex_credits(params, opts \\ []) do
    with {:ok, body} <- Transport.post_json("/api/v1/provider-accounts/credits", params, opts) do
      {:ok, %{allow_credits: body["allow_credits"] == true}}
    end
  end

  @impl HWeb.Backend
  def provider_catalog(opts \\ []) do
    with {:ok, body} <- Transport.request(:get, "/api/v1/provider-catalog", opts) do
      {:ok,
       %{
         providers: body["providers"] || %{},
         revision: body["revision"],
         pending?: body["pending?"] == true,
         running: body["running"] || []
       }}
    end
  end

  @impl HWeb.Backend
  def stage_provider(params, opts \\ []) do
    case Transport.post_json("/api/v1/provider-catalog", params, opts) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  @impl HWeb.Backend
  def remove_provider(params, opts \\ []) do
    case Transport.post_json("/api/v1/provider-catalog/remove", params, opts) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  # --- Supervised SSE subscriptions ---

  @impl HWeb.Backend
  def subscribe_sessions(subscriber_pid, opts \\ []) when is_pid(subscriber_pid) do
    with {:ok, cfg} <- config(opts) do
      SSEBridge.subscribe_catalog(cfg, subscriber_pid)
    end
  end

  @impl HWeb.Backend
  def unsubscribe_sessions(opts \\ []) do
    with {:ok, cfg} <- config(opts) do
      SSEBridge.unsubscribe_catalog(cfg, self())
    else
      _ -> :ok
    end
  end

  @impl HWeb.Backend
  def subscribe_workbench(workbench_id, subscriber_pid, opts \\ [])
      when is_binary(workbench_id) and is_pid(subscriber_pid) do
    with {:ok, cfg} <- config(opts) do
      SSEBridge.subscribe_workbench(cfg, workbench_id, subscriber_pid)
    end
  end

  @impl HWeb.Backend
  def unsubscribe_workbench(workbench_id, opts \\ []) when is_binary(workbench_id) do
    with {:ok, cfg} <- config(opts) do
      SSEBridge.unsubscribe_workbench(cfg, workbench_id, self())
    else
      _ -> :ok
    end
  end

  @impl HWeb.Backend
  def subscribe_conversation(
        session_id,
        conversation_id,
        subscriber_pid,
        last_event_id \\ nil,
        opts \\ []
      )
      when is_binary(session_id) and is_pid(subscriber_pid) do
    with {:ok, cfg} <- config(opts) do
      SSEBridge.subscribe_conversation(
        cfg,
        session_id,
        to_string(conversation_id),
        subscriber_pid,
        last_event_id
      )
    end
  end

  @impl HWeb.Backend
  def unsubscribe_conversation(session_id, conversation_id, opts \\ []) do
    with {:ok, cfg} <- config(opts) do
      SSEBridge.unsubscribe_conversation(cfg, session_id, to_string(conversation_id), self())
    else
      _ -> :ok
    end
  end
end
