defmodule H.HTTP.Router do
  @moduledoc """
  `Plug.Router` for the local `H` HTTP/JSON and SSE daemon.

  Runtime options:
    * `:port` - expected HTTP port for `Host` / `Origin` checks (defaults to `conn.port` when omitted or `0`)
    * `:auth_server` - `H.Auth` GenServer name/pid (default `H.Auth`)
    * `:auth_table` - `H.Auth` ETS table name (default `:h_auth`)
    * `:daemon` - transport-agnostic backend module (default `H.Daemon`)
    * `:daemon_opts` - keyword list forwarded to `daemon` calls (default `[]`)
    * `:allow_localhost` - allow `localhost:<port>` in `Host`/`Origin` checks (default `false`)
    * `:unix_socket` - treat connections as Unix domain socket requests (default `false`; also auto-detected via `conn.remote_ip`)
    * `:sse_keepalive_ms` - SSE `: keepalive` interval in ms (default `15_000`)
    * `:sse_max_queue_len` - max mailbox messages before SSE snapshot reset (default `128`)
    * `:sse_max_queue_bytes` - max queued SSE frame payload bytes before snapshot reset (default `2_097_152`)
  """

  use Plug.Router, copy_opts_to_assign: :h_opts

  alias H.Daemon.Maintenance
  alias H.HTTP.{Archive, Providers, Responses, Review, SecurityPlug, SSE}

  plug(:security_plug)
  plug(Plug.Head)

  plug(:match)
  plug(:dispatch)

  get "/api/v1/daemon/status" do
    {_daemon, opts} = Responses.daemon_config(conn)

    case Maintenance.status(opts) do
      {:ok, payload} -> Responses.send_json(conn, 200, payload)
      {:error, _} -> Responses.send_json(conn, 503, %{"error" => "daemon unavailable"})
    end
  end

  post "/api/v1/daemon/shutdown" do
    {_daemon, opts} = Responses.daemon_config(conn)
    body = if is_map(conn.body_params), do: conn.body_params, else: %{}

    case Map.get(body, "mode") do
      mode when mode in [nil, "idle"] ->
        case Maintenance.stop_if_idle(opts) do
          {:ok, payload} ->
            try do
              Responses.send_json(conn, 202, payload)
            after
              send(opts[:shutdown_owner], :shutdown_when_idle)
            end

          {:error, reason} when reason in [:daemon_busy, :shutdown_not_supported] ->
            Responses.send_json(conn, 409, %{"error" => Atom.to_string(reason)})

          {:error, _} ->
            Responses.send_json(conn, 503, %{"error" => "daemon unavailable"})
        end

      "drain" ->
        case Maintenance.drain_and_stop(opts) do
          {:ok, payload} ->
            Responses.send_json(conn, 202, payload)

          {:error, :shutdown_not_supported} ->
            Responses.send_json(conn, 409, %{"error" => "shutdown_not_supported"})

          {:error, _} ->
            Responses.send_json(conn, 503, %{"error" => "daemon unavailable"})
        end

      _other ->
        Responses.send_json(conn, 422, %{"error" => "invalid_shutdown_mode"})
    end
  end

  get "/api/v1/extensions" do
    {_daemon, opts} = Responses.daemon_config(conn)

    case Maintenance.extensions_status(opts) do
      {:ok, payload} -> Responses.send_json(conn, 200, payload)
      {:error, _} -> Responses.send_json(conn, 503, %{"error" => "daemon unavailable"})
    end
  end

  get "/api/v1/harnesses" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    harnesses = apply(daemon, :list_harnesses, [daemon_opts])
    Responses.send_json(conn, 200, %{"harnesses" => harnesses})
  end

  get "/api/v1/environments" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    envs = apply(daemon, :list_environments, [daemon_opts])
    Responses.send_json(conn, 200, %{"environments" => envs})
  end

  get "/api/v1/fs" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    Responses.send_fs_result(
      conn,
      apply(daemon, :browse_workspace, [conn.query_params, daemon_opts])
    )
  end

  get "/api/v1/fs/stream" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    conn =
      conn
      |> put_resp_content_type("application/x-ndjson")
      |> put_resp_header("cache-control", "no-store, no-transform")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    {_, conn} =
      apply(daemon, :stream_workspace, [
        conn.query_params,
        conn,
        fn frame, conn ->
          case chunk(conn, [JSON.encode_to_iodata!(frame), "\n"]) do
            {:ok, conn} -> {:cont, conn}
            {:error, _reason} -> {:halt, conn}
          end
        end,
        daemon_opts
      ])

    conn
  end

  get "/api/v1/fs/files" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    Responses.send_fs_result(conn, apply(daemon, :list_files, [conn.query_params, daemon_opts]))
  end

  get "/api/v1/fs/file" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    Responses.send_fs_result(conn, apply(daemon, :read_file, [conn.query_params, daemon_opts]))
  end

  get "/api/v1/models" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    models = apply(daemon, :list_models, [daemon_opts])
    Responses.send_json(conn, 200, %{"models" => models})
  end

  get "/api/v1/stock-models" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :list_all_stock_models, [daemon_opts]) do
      {:ok, models} ->
        Responses.send_json(conn, 200, %{"models" => models})

      {:error, _} ->
        Responses.send_json(conn, 503, %{"error" => "stock model catalog unavailable"})
    end
  end

  get "/api/v1/provider-keys" do
    Providers.api_keys(conn)
  end

  post "/api/v1/provider-keys/set" do
    Providers.put_api_key(conn)
  end

  post "/api/v1/provider-keys/use" do
    Providers.use_api_key(conn)
  end

  post "/api/v1/provider-keys/remove" do
    Providers.remove_api_key(conn)
  end

  get "/api/v1/provider-logins" do
    Providers.discover_logins(conn)
  end

  post "/api/v1/provider-logins/start" do
    Providers.start_login(conn)
  end

  post "/api/v1/provider-logins/status" do
    Providers.login_operation(conn, :status)
  end

  post "/api/v1/provider-logins/cancel" do
    Providers.login_operation(conn, :cancel)
  end

  post "/api/v1/provider-accounts/add" do
    Providers.add_account(conn)
  end

  post "/api/v1/provider-accounts/activate" do
    Providers.activate_account(conn)
  end

  post "/api/v1/provider-accounts/remove" do
    Providers.remove_account(conn)
  end

  post "/api/v1/provider-accounts/credits" do
    Providers.set_credits(conn)
  end

  get "/api/v1/provider-catalog" do
    Providers.get_catalog(conn)
  end

  post "/api/v1/provider-catalog" do
    Providers.stage_catalog(conn)
  end

  post "/api/v1/provider-catalog/remove" do
    Providers.remove_catalog(conn)
  end

  get "/api/v1/workspaces/agents" do
    Review.read_workspace_agents(conn)
  end

  post "/api/v1/workspaces/agents" do
    Review.save_workspace_agents(conn)
  end

  post "/api/v1/workspaces/review" do
    Review.open_workspace_review(conn)
  end

  get "/api/v1/workspace-presets" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :list_workspace_presets, [daemon_opts]) do
      {:ok, %{default_preset_id: default_id, presets: presets}} ->
        Responses.send_json(conn, 200, %{
          "default_preset_id" => default_id,
          "presets" => presets
        })

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  post "/api/v1/workspace-presets" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :save_workspace_preset, [conn.body_params, daemon_opts]) do
      {:ok, %{preset: preset, default_preset_id: default_id}} ->
        Responses.send_json(conn, 200, %{
          "preset" => preset,
          "default_preset_id" => default_id
        })

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  post "/api/v1/workspace-presets/default" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case conn.body_params do
      %{"preset_id" => preset_id} ->
        case apply(daemon, :set_default_workspace_preset, [preset_id, daemon_opts]) do
          {:ok, %{default_preset_id: default_id}} ->
            Responses.send_json(conn, 200, %{"default_preset_id" => default_id})

          {:error, reason} ->
            Responses.send_route_error(conn, reason, "preset not found")
        end

      _ ->
        Responses.send_route_error(conn, {:bad_request, "preset_id is required"})
    end
  end

  post "/api/v1/workspace-presets/remove" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case conn.body_params do
      %{"preset_id" => preset_id} ->
        case apply(daemon, :delete_workspace_preset, [preset_id, daemon_opts]) do
          {:ok, %{deleted_id: deleted_id, default_preset_id: default_id}} ->
            Responses.send_json(conn, 200, %{
              "deleted_id" => deleted_id,
              "default_preset_id" => default_id
            })

          {:error, reason} ->
            Responses.send_route_error(conn, reason, "preset not found")
        end

      _ ->
        Responses.send_route_error(conn, {:bad_request, "preset_id is required"})
    end
  end

  post "/api/v1/workbenches" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :open_workbench, [conn.body_params, daemon_opts]) do
      {:ok, payload} -> Responses.send_json(conn, 200, payload)
      {:error, reason} -> Responses.send_route_error(conn, reason)
    end
  end

  get "/api/v1/workbenches/:id/events" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    sse_opts =
      (conn.assigns[:h_opts] || [])
      |> Keyword.put(:daemon, daemon)
      |> Keyword.put(:daemon_opts, daemon_opts)

    SSE.stream_workbench(conn, id, sse_opts)
  end

  get "/api/v1/workbenches/:id" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :get_workbench, [id, daemon_opts]) do
      {:ok, payload} -> Responses.send_json(conn, 200, payload)
      {:error, reason} -> Responses.send_route_error(conn, reason, "workbench not found")
    end
  end

  post "/api/v1/workbenches/:id" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :update_workbench, [id, conn.body_params, daemon_opts]) do
      {:ok, payload} -> Responses.send_json(conn, 200, payload)
      {:error, reason} -> Responses.send_route_error(conn, reason, "workbench not found")
    end
  end

  get "/api/v1/sessions" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    if conn.query_params != %{} and Code.ensure_loaded?(daemon) and
         function_exported?(daemon, :list_sessions, 2) do
      case apply(daemon, :list_sessions, [conn.query_params, daemon_opts]) do
        {:ok, sessions} ->
          Responses.send_json(conn, 200, %{"sessions" => sessions})

        sessions when is_list(sessions) ->
          Responses.send_json(conn, 200, %{"sessions" => sessions})

        {:error, {:bad_request, msg}} ->
          Responses.send_json(conn, 422, %{"error" => msg})
      end
    else
      sessions = apply(daemon, :list_sessions, [daemon_opts])
      Responses.send_json(conn, 200, %{"sessions" => sessions})
    end
  end

  get "/api/v1/archives" do
    {_daemon, opts} = Responses.daemon_config(conn)

    archives =
      (opts[:catalog_table] || :h_catalog)
      |> H.Catalog.list_sessions()
      |> Enum.flat_map(fn entry ->
        if entry.archive, do: [Map.put(entry.archive, :session_id, entry.session_id)], else: []
      end)

    Responses.send_json(conn, 200, %{archives: archives})
  end

  post "/api/v1/archives" do
    {_daemon, opts} = Responses.daemon_config(conn)

    case Archive.upload(conn, opts) do
      {:ok, receipt, conn} ->
        Responses.send_json(conn, 200, receipt)

      {:error, {:bad_request, reason}} ->
        Responses.send_json(conn, 422, %{error: reason})

      {:error, {:conflict, reason}} ->
        Responses.send_json(conn, 409, %{error: reason})

      {:error, :archive_too_large} ->
        Responses.send_json(conn, 413, %{error: "archive upload exceeds limits"})

      {:error, reason} ->
        Responses.send_session_error(conn, reason)
    end
  end

  post "/api/v1/sessions" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :create_session, [conn.body_params, daemon_opts]) do
      {:ok, %{session: session, seq: seq}} ->
        Responses.send_json(conn, 200, %{"session" => session, "seq" => seq})

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  get "/api/v1/sessions/events" do
    SSE.stream_sessions(conn, conn.assigns[:h_opts] || [])
  end

  get "/api/v1/sessions/:sid" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :get_session_detail, [sid, daemon_opts]) do
      {:ok, detail_map} -> Responses.send_json(conn, 200, detail_map)
      {:error, reason} -> Responses.send_route_error(conn, reason, "session not found")
    end
  end

  get "/api/v1/sessions/:sid/tree" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :get_session_tree, [sid, daemon_opts]) do
      {:ok, tree_map} -> Responses.send_json(conn, 200, tree_map)
      {:error, reason} -> Responses.send_route_error(conn, reason, "session not found")
    end
  end

  get "/api/v1/sessions/:sid/files" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    Responses.send_fs_result(
      conn,
      apply(daemon, :list_session_files, [sid, conn.query_params, daemon_opts])
    )
  end

  get "/api/v1/sessions/:sid/file" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    Responses.send_fs_result(
      conn,
      apply(daemon, :read_session_file, [sid, conn.query_params, daemon_opts])
    )
  end

  get "/api/v1/sessions/:sid/review" do
    Review.browse(conn, sid)
  end

  get "/api/v1/sessions/:sid/review/file" do
    Review.read_file(conn, sid)
  end

  post "/api/v1/sessions/:sid/review/file" do
    Review.save_file(conn, sid)
  end

  get "/api/v1/sessions/:sid/submissions/:request_id" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :get_submission, [sid, request_id, daemon_opts]) do
      {:ok, outcome} ->
        Responses.send_json(conn, 200, H.Daemon.wire_submission_outcome(outcome))

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  get "/api/v1/sessions/:sid/conversations/:cid/entries" do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :scan_entries, [sid, cid, conn.query_params, daemon_opts]) do
      {:ok, %{items: items, next_cursor: next_cursor}} ->
        Responses.send_json(conn, 200, %{"items" => items, "next_cursor" => next_cursor})

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  get "/api/v1/sessions/:sid/conversations/:cid/extension-status" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :extension_status, [sid, cid, daemon_opts]) do
      {:ok, payload} -> Responses.send_json(conn, 200, payload)
      {:error, reason} -> Responses.send_route_error(conn, reason)
    end
  end

  get "/api/v1/sessions/:sid/conversations/:cid/events" do
    SSE.stream(conn, sid, cid, conn.assigns[:h_opts] || [])
  end

  post "/api/v1/sessions/:sid/branches/:cid/triage" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :triage_branch, [sid, cid, conn.body_params, daemon_opts]) do
      {:ok, %{session: session}} -> Responses.send_json(conn, 200, %{"session" => session})
      {:error, reason} -> Responses.send_route_error(conn, reason, "branch not found")
    end
  end

  post "/api/v1/sessions/:sid/harness" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case conn.body_params do
      %{"harness_id" => id} when is_binary(id) ->
        case apply(daemon, :change_session_harness, [sid, id, daemon_opts]) do
          {:ok, %{session: session}} -> Responses.send_json(conn, 200, %{"session" => session})
          {:error, reason} -> Responses.send_route_error(conn, reason, "session not found")
        end

      _ ->
        Responses.send_route_error(conn, {:bad_request, "harness_id is required"})
    end
  end

  post "/api/v1/sessions/:sid/triage" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :triage_session, [sid, conn.body_params, daemon_opts]) do
      {:ok, %{session: session}} -> Responses.send_json(conn, 200, %{"session" => session})
      {:error, reason} -> Responses.send_route_error(conn, reason, "session not found")
    end
  end

  post "/api/v1/sessions/:sid/stop" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :stop_session, [sid, conn.body_params, daemon_opts]) do
      {:ok, %{session: session}} -> Responses.send_json(conn, 200, %{"session" => session})
      {:error, reason} -> Responses.send_route_error(conn, reason, "session not found")
    end
  end

  post "/api/v1/sessions/:sid/archive" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :archive_session, [sid, conn.body_params, daemon_opts]) do
      {:ok, %{session: session}} -> Responses.send_json(conn, 200, %{"session" => session})
      {:error, reason} -> Responses.send_route_error(conn, reason, "session not found")
    end
  end

  post "/api/v1/sessions/:sid/fork" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :fork_session, [sid, conn.body_params, daemon_opts]) do
      {:ok, %{session: session, seq: seq}} ->
        Responses.send_json(conn, 200, %{"session" => session, "seq" => seq})

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  post "/api/v1/sessions/:sid/commands" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :execute_command, [sid, conn.body_params, daemon_opts]) do
      {:ok, receipt_map} -> Responses.send_json(conn, 200, receipt_map)
      {:error, reason} -> Responses.send_route_error(conn, reason)
    end
  end

  post "/api/v1/sessions/:sid/signals" do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :deliver_signal, [sid, conn.body_params, daemon_opts]) do
      {:ok, receipt_map} -> Responses.send_json(conn, 200, receipt_map)
      {:error, reason} -> Responses.send_route_error(conn, reason)
    end
  end

  match _ do
    Responses.send_json(conn, 404, %{"error" => "not found"})
  end

  defp security_plug(conn, _opts) do
    SecurityPlug.call(conn, conn.assigns[:h_opts] || [])
  end
end
