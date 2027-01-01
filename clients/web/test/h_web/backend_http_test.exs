defmodule HWeb.BackendHTTPTest do
  use ExUnit.Case, async: false

  alias H.{Accounts, Auth, Catalog, Daemon, StoreLock, Workbench, WorkspaceLease}
  alias H.HTTP.{Router, UnixListener}
  alias H.Provider.Fake
  alias HWeb.Backend.{HTTP, InVM}

  defmodule StockProvider do
    def list_all_stock_models(config), do: config.result
  end

  defmodule MalformedStockResponse do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"models":[{"id":"incomplete"}]}))
    end
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:req)
    :ok
  end

  setup do
    id = System.unique_integer([:positive, :monotonic])
    tmp_root = Path.join("/private/tmp", "hweb-http-#{id}")
    data_dir = Path.join(tmp_root, "data")
    projects_dir = Path.join(tmp_root, "projects")
    File.mkdir_p!(data_dir)
    File.mkdir_p!(projects_dir)

    registry = :"HWeb.HTTP.Reg.#{id}"
    pubsub = :"HWeb.HTTP.Pub.#{id}"
    catalog = :"HWeb.HTTP.Cat.#{id}"
    catalog_table = :"hweb_http_cat_#{id}"
    auth = :"HWeb.HTTP.Auth.#{id}"
    auth_table = :"hweb_http_auth_#{id}"
    lease = :"HWeb.HTTP.Lease.#{id}"
    workbench = :"HWeb.HTTP.Workbench.#{id}"
    runtime_sup = :"HWeb.HTTP.Sup.#{id}"
    fake_name = :"HWeb.HTTP.Fake.#{id}"
    sse_reg = :"HWeb.HTTP.SSEReg.#{id}"
    sse_sup = :"HWeb.HTTP.SSESup.#{id}"

    start_supervised!({StoreLock, data_dir: data_dir, name: :"HWeb.HTTP.Lock.#{id}"})
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Auth, data_dir: data_dir, name: auth, table: auth_table})

    start_supervised!(
      {Catalog,
       data_dir: data_dir, name: catalog, table: catalog_table, pubsub: pubsub, registry: registry}
    )

    scanner = start_supervised!({H.Daemon.WorkspaceScan, []})
    start_supervised!({Scandir.Reaper, []})
    start_supervised!({WorkspaceLease, name: lease})
    start_supervised!({Workbench, name: workbench, data_dir: data_dir, pubsub: pubsub})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime_sup})

    start_supervised!({Registry, keys: :unique, name: sse_reg})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: sse_sup})

    fake =
      start_supervised!(
        {Fake,
         name: fake_name,
         script: [
           fn _req, emit ->
             emit.(%{type: :text_delta, text: "HTTP ", metadata: %{}})
             Process.sleep(25)
             emit.(%{type: :text_delta, text: "reply!", metadata: %{}})
             {:ok, %{content: [%{type: "text", text: "HTTP reply!"}], finish_reason: "stop"}}
           end
         ]}
      )

    accounts =
      start_supervised!(
        {Accounts,
         data_dir: data_dir,
         sources: ["work"],
         http: fn _ ->
           {:ok,
            %Req.Response{
              status: 200,
              body: %{
                "device_auth_id" => "dev-1",
                "user_code" => "ABCD-9999",
                "interval" => 5
              }
            }}
         end}
      )

    daemon_opts = [
      data_dir: data_dir,
      default_cwd: projects_dir,
      stop_dir: projects_dir,
      registry: registry,
      pubsub: pubsub,
      catalog: catalog,
      catalog_table: catalog_table,
      auth_server: auth,
      auth_table: auth_table,
      workspace_lease: lease,
      workbench: workbench,
      workspace_scan: scanner,
      runtime_sup: runtime_sup,
      accounts: accounts,
      provider: Fake,
      provider_config: %{server: fake},
      storage_mod: H.Storage.File,
      storage_opts: [sync: :none],
      default_model: "fake:chat",
      ephemeral_interval_ms: 5
    ]

    router_opts = [
      auth_server: auth,
      auth_table: auth_table,
      daemon: Daemon,
      daemon_opts: daemon_opts,
      sse_keepalive_ms: 100
    ]

    bandit =
      start_supervised!(
        {Bandit,
         plug: {Router, router_opts},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    daemon_url = "http://127.0.0.1:#{port}"

    sock_path = H.api_socket_path(data_dir)
    start_supervised!({UnixListener, {sock_path, router_opts}})

    prev_invm = Application.get_env(:harness_web, :daemon_opts)
    prev_http = Application.get_env(:harness_web, :http_backend)
    prev_backend = Application.get_env(:harness_web, :backend)
    Application.put_env(:harness_web, :daemon_opts, daemon_opts)

    on_exit(fn ->
      restore_env(:daemon_opts, prev_invm)
      restore_env(:http_backend, prev_http)
      restore_env(:backend, prev_backend)
      File.rm(sock_path)
      File.rm(StoreLock.socket_path(data_dir))
      File.rm_rf(tmp_root)
    end)

    token = Auth.owner_token(auth_table)

    http_opts = [
      daemon_url: daemon_url,
      token: token,
      sse_sup: sse_sup,
      sse_registry: sse_reg
    ]

    uds_opts = [
      data_dir: data_dir,
      unix_socket: sock_path,
      sse_sup: sse_sup,
      sse_registry: sse_reg
    ]

    {:ok,
     data_dir: data_dir,
     projects_dir: projects_dir,
     token: token,
     http_opts: http_opts,
     uds_opts: uds_opts,
     daemon_opts: daemon_opts,
     sse_reg: sse_reg}
  end

  defp restore_env(key, nil), do: Application.delete_env(:harness_web, key)
  defp restore_env(key, val), do: Application.put_env(:harness_web, key, val)

  test "attach-only development client probes, reads and disconnects without stopping daemon",
       ctx do
    {:ok, config} = HWeb.DevServer.parse(["--attach", "--data-dir", ctx.data_dir])
    assert :ok = HWeb.DevServer.probe(config)

    opts = Keyword.merge(HWeb.DevServer.backend_options(config), ctx.uds_opts)
    assert {:ok, _} = HTTP.list_sessions(%{}, opts)
    assert {:ok, {:snapshot, _, _}} = HTTP.subscribe_sessions(self(), opts)
    assert :ok = HTTP.unsubscribe_sessions(opts)
    # The remote services still respond after the client subscription is gone.
    assert :ok = HWeb.DevServer.probe(config)
    assert {:ok, _} = HTTP.list_sessions(%{}, opts)

    File.write!(Path.join(ctx.data_dir, "auth.token"), "wrong-credential-sentinel")
    assert {:error, message} = HWeb.DevServer.probe(config)
    assert message =~ "authentication failed"
    refute message =~ "wrong-credential-sentinel"
  end

  test "stock catalog normalizes HTTP to InVM and preserves failures", ctx do
    model = %{
      id: "openrouter:fixture/model",
      provider: "openrouter",
      name: "Fixture",
      context_window: 100,
      max_output_tokens: 20,
      supports_tools: true,
      supports_reasoning: false,
      unavailable_reason: "not available"
    }

    opts =
      Keyword.merge(ctx.daemon_opts,
        provider: StockProvider,
        provider_config: %{result: {:ok, [model]}}
      )

    router_opts = [
      auth_table: opts[:auth_table],
      auth_server: opts[:auth_server],
      daemon: Daemon,
      daemon_opts: opts,
      port: 4000
    ]

    http_opts = [
      daemon_url: "http://127.0.0.1:4000",
      token: ctx.token,
      req_opts: [plug: {Router, router_opts}]
    ]

    assert {:ok, [^model]} = InVM.list_all_stock_models(opts)
    assert {:ok, [^model]} = HTTP.list_all_stock_models(http_opts)

    failed_opts = Keyword.put(opts, :provider_config, %{result: {:error, :offline}})
    failed_router = Keyword.put(router_opts, :daemon_opts, failed_opts)
    assert {:error, :offline} = InVM.list_all_stock_models(failed_opts)

    assert {:error, :daemon_unavailable} =
             HTTP.list_all_stock_models(
               Keyword.put(http_opts, :req_opts, plug: {Router, failed_router})
             )

    assert {:error, _} = HTTP.list_all_stock_models(Keyword.put(ctx.http_opts, :token, "wrong"))

    malformed_opts = Keyword.put(http_opts, :req_opts, plug: MalformedStockResponse)
    assert {:error, :invalid_response} = HTTP.list_all_stock_models(malformed_opts)
  end

  test "stock ReqLLM catalog matches across in-VM and HTTP", ctx do
    opts =
      Keyword.merge(ctx.daemon_opts,
        provider: H.Provider.ReqLLM,
        provider_config: %{provider: :openai, credentials_opts: [env: %{}]}
      )

    router_opts = [
      auth_table: opts[:auth_table],
      auth_server: opts[:auth_server],
      daemon: Daemon,
      daemon_opts: opts,
      port: 4000
    ]

    http_opts = [
      daemon_url: "http://127.0.0.1:4000",
      token: ctx.token,
      req_opts: [plug: {Router, router_opts}]
    ]

    assert {:ok, models} = InVM.list_all_stock_models(opts)
    assert {:ok, ^models} = HTTP.list_all_stock_models(http_opts)
    assert Enum.any?(models, &(&1.provider == "openrouter"))
    assert Enum.any?(models, &(&1.provider == "openai_codex"))
    assert Enum.all?(InVM.list_models(opts), &(&1.provider == "openai"))
  end

  test "streams authenticated workspace batches over TCP and Unix sockets", ctx do
    subdir = Path.join(ctx.projects_dir, "project")
    File.mkdir!(subdir)
    File.write!(Path.join(subdir, "mix.exs"), "marker")

    for opts <- [ctx.http_opts, ctx.uds_opts] do
      ref = make_ref()
      path = ctx.projects_dir

      assert :ok =
               HTTP.stream_workspace(
                 %{},
                 fn frame ->
                   send(self(), {ref, frame})
                   :ok
                 end,
                 opts
               )

      assert_receive {^ref, %{type: "opened", path: ^path}}
      assert_receive {^ref, %{type: "directories", directories: [%{path: ^subdir, markers: []}]}}

      assert_receive {^ref,
                      %{
                        type: "directories",
                        directories: [%{path: ^subdir, markers: ["mix.exs"]}]
                      }}

      assert_receive {^ref, %{type: "done", partial: false}}
    end
  end

  test "preserves the resume branch and branch summaries across the HTTP backend", ctx do
    assert {:ok, %{session: %{session_id: sid}}} =
             InVM.create_session(%{cwd: ctx.projects_dir})

    assert {:ok, _} =
             InVM.execute_command(sid, %{
               version: 1,
               conversation_id: 1,
               request_id: "http-resume-note",
               command: "submit",
               args: %{type: "write", content: "Fork here"}
             })

    assert {:ok, %{items: [%{id: entry_id}]}} = InVM.scan_entries(sid, "1")

    assert {:ok, %{conversation_id: fork}} =
             InVM.execute_command(sid, %{
               version: 1,
               conversation_id: 1,
               request_id: "http-resume-fork",
               command: "fork",
               args: %{at_entry_id: entry_id}
             })

    assert {:ok, %{session: session}} = HTTP.get_session_detail(sid, ctx.http_opts)
    assert session.root_conversation_id == "1"
    assert session.resume_conversation_id == fork
    assert Enum.map(session.branches, & &1.id) == [fork, "1"]
    assert {:ok, [^session]} = HTTP.list_sessions(%{"cwd" => ctx.projects_dir}, ctx.http_opts)
  end

  test "redacts owner token in HTTP config and matches InVM shapes across HTTP & api.sock",
       ctx do
    {:ok, cfg} = HTTP.config(ctx.uds_opts)
    assert %H.Credentials.Redacted{} = cfg.token
    refute inspect(cfg) =~ ctx.token

    assert HTTP.list_environments(ctx.http_opts) == InVM.list_environments()
    assert HTTP.list_harnesses(ctx.http_opts) == InVM.list_harnesses()
    assert HTTP.list_models(ctx.http_opts) == InVM.list_models()
    assert {:ok, []} = InVM.list_all_stock_models()
    assert {:ok, []} = HTTP.list_all_stock_models(ctx.http_opts)
    assert {:ok, []} = HTTP.list_all_stock_models(ctx.uds_opts)

    # Compare browse_workspace, session creation, detail, tree, files, entries, extension status
    assert {:ok, invm_browse} = InVM.browse_workspace(%{"path" => ctx.projects_dir})

    assert {:ok, ^invm_browse} =
             HTTP.browse_workspace(%{"path" => ctx.projects_dir}, ctx.uds_opts)

    File.write!(Path.join(ctx.projects_dir, "hello.txt"), "hello world\n")
    File.write!(Path.join(ctx.projects_dir, "pixel.png"), <<137, 80, 78, 71, 13, 10, 26, 10>>)

    assert {:ok, %{session: session, seq: _}} =
             HTTP.create_session(
               %{"cwd" => ctx.projects_dir, "title" => "HTTP Sync"},
               ctx.http_opts
             )

    sid = session.session_id
    assert is_binary(sid)

    assert {:ok, [invm_session]} = InVM.list_sessions(%{"cwd" => ctx.projects_dir})

    assert {:ok, [^invm_session]} =
             HTTP.list_sessions(%{"cwd" => ctx.projects_dir}, ctx.http_opts)

    assert {:ok, invm_detail} = InVM.get_session_detail(sid)
    assert {:ok, ^invm_detail} = HTTP.get_session_detail(sid, ctx.http_opts)

    assert {:ok, invm_tree} = InVM.get_session_tree(sid)
    assert {:ok, ^invm_tree} = HTTP.get_session_tree(sid, ctx.http_opts)

    assert {:ok, invm_files} = InVM.list_files(%{"env_id" => "host", "cwd" => ctx.projects_dir})

    assert {:ok, ^invm_files} =
             HTTP.list_files(%{"env_id" => "host", "cwd" => ctx.projects_dir}, ctx.uds_opts)

    assert {:ok, invm_sfiles} = InVM.list_session_files(sid, %{})
    assert {:ok, ^invm_sfiles} = HTTP.list_session_files(sid, %{}, ctx.http_opts)

    assert {:ok, invm_ext} = InVM.get_extension_status(sid, "1")
    assert {:ok, ^invm_ext} = HTTP.get_extension_status(sid, "1", ctx.http_opts)

    # Browser auth exchange & verify
    assert {:error, :unauthorized} = HTTP.create_browser_session("wrong", ctx.http_opts)
    assert {:ok, cookie} = HTTP.create_browser_session(ctx.token, ctx.http_opts)
    assert HTTP.verify_browser_session(cookie, ctx.http_opts)
    refute HTTP.verify_browser_session("bad-cookie", ctx.http_opts)
  end

  test "workspace presets CRUD matches InVM shapes over HTTP and Unix socket", ctx do
    assert {:ok, invm_list} = InVM.list_workspace_presets()
    assert {:ok, ^invm_list} = HTTP.list_workspace_presets(ctx.http_opts)
    assert {:ok, ^invm_list} = HTTP.list_workspace_presets(ctx.uds_opts)
    assert invm_list.default_preset_id == "default"

    {:ok, custom_layout} =
      H.WorkspaceLayout.apply_action(H.WorkspaceLayout.default(), %{
        "action" => "open_pane",
        "kind" => "file_browser",
        "position" => "left"
      })

    assert {:ok, saved} =
             HTTP.save_workspace_preset(
               %{
                 "name" => "HTTP Desk",
                 "layout" => custom_layout,
                 "set_default" => false
               },
               ctx.http_opts
             )

    assert saved.preset["id"] == "http-desk"
    assert saved.preset["name"] == "HTTP Desk"
    assert saved.preset["builtin"] == false
    assert saved.default_preset_id == "default"

    assert {:ok, %{default_preset_id: "http-desk"}} =
             HTTP.set_default_workspace_preset("http-desk", ctx.http_opts)

    assert {:ok, invm_after_default} = InVM.list_workspace_presets()
    assert {:ok, ^invm_after_default} = HTTP.list_workspace_presets(ctx.uds_opts)
    assert invm_after_default.default_preset_id == "http-desk"

    assert {:ok, %{deleted_id: "http-desk", default_preset_id: "default"}} =
             HTTP.delete_workspace_preset("http-desk", ctx.http_opts)

    assert {:ok, invm_after_delete} = InVM.list_workspace_presets()
    assert {:ok, ^invm_after_delete} = HTTP.list_workspace_presets(ctx.http_opts)
    assert invm_after_delete.default_preset_id == "default"
    refute Enum.any?(invm_after_delete.presets, &(&1["id"] == "http-desk"))
  end

  test "supports review routes, media base64 roundtrip, and save conflict codes over HTTP", ctx do
    File.write!(Path.join(ctx.projects_dir, "notes.txt"), "before\n")
    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>
    File.write!(Path.join(ctx.projects_dir, "img.png"), png)

    assert {:ok, %{session: review_sess}} =
             HTTP.open_workspace_review(%{"cwd" => ctx.projects_dir}, ctx.http_opts)

    sid = review_sess.session_id

    assert {:ok, invm_browse} =
             InVM.review_workspace(sid, %{dir: "", page: 0, changes?: true})

    assert {:ok, ^invm_browse} =
             HTTP.review_workspace(sid, %{dir: "", page: 0, changes?: true}, ctx.http_opts)

    assert {:ok, invm_text} = InVM.read_review_file(sid, "notes.txt", :working)
    assert {:ok, ^invm_text} = HTTP.read_review_file(sid, "notes.txt", :working, ctx.http_opts)

    assert {:ok, invm_media} = InVM.read_review_file(sid, "img.png", :working)
    assert {:ok, ^invm_media} = HTTP.read_review_file(sid, "img.png", :working, ctx.http_opts)

    assert {:ok, new_rev} =
             HTTP.save_review_file(sid, "notes.txt", invm_text.revision, "after\n", ctx.http_opts)

    assert is_binary(new_rev)

    assert {:error, :file_changed} =
             HTTP.save_review_file(sid, "notes.txt", invm_text.revision, "stale\n", ctx.http_opts)
  end

  test "transports bounded UTF-8 review pages and validates partial requests", ctx do
    content = String.duplicate("a", 65_535) <> "€" <> String.duplicate("b", 520_000)
    File.write!(Path.join(ctx.projects_dir, "large.txt"), content)
    File.write!(Path.join(ctx.projects_dir, "image.png"), <<137, 80, 78, 71>>)

    assert {:ok, %{session: review_sess}} =
             HTTP.open_workspace_review(%{"cwd" => ctx.projects_dir}, ctx.http_opts)

    sid = review_sess.session_id
    opts = [offset: 0] ++ ctx.http_opts

    assert {:ok, %{kind: :text_page, text: first, offset: 0, next_offset: 65_535} = page} =
             HTTP.read_review_file(sid, "large.txt", :working, opts)

    assert byte_size(first) == 65_535

    assert {:ok, ^page} =
             InVM.read_review_file(
               sid,
               "large.txt",
               :working,
               [offset: 0] ++ ctx.daemon_opts
             )

    assert {:error, :invalid_offset} =
             HTTP.read_review_file(sid, "large.txt", :working, [offset: -1] ++ ctx.http_opts)

    assert {:error, :invalid_offset} =
             HTTP.read_review_file(sid, "large.txt", :working, [offset: nil] ++ ctx.http_opts)

    assert {:error, :invalid_offset} =
             InVM.read_review_file(sid, "large.txt", :working, [offset: nil] ++ ctx.daemon_opts)

    assert {:error, :invalid_offset} =
             HTTP.read_review_file(sid, "large.txt", :working, [offset: 65_536] ++ ctx.http_opts)

    assert {:error, :partial_unsupported} =
             HTTP.read_review_file(sid, "image.png", :working, opts)

    assert {:error, :partial_unsupported} =
             HTTP.read_review_file(sid, "large.txt", :head, opts)
  end

  test "supports accounts, API keys, provider catalog, commands, signals, and triage over HTTP",
       ctx do
    # API keys CRUD
    assert {:ok, _} =
             HTTP.put_api_key(
               %{"provider" => "openai", "source" => "primary", "api_key" => "sk-http-1"},
               ctx.http_opts
             )

    assert {:ok, _} =
             HTTP.put_api_key(
               %{"provider" => "openai", "source" => "backup", "api_key" => "sk-http-2"},
               ctx.http_opts
             )

    assert {:ok, %{active: "backup"}} =
             HTTP.use_api_key(%{"provider" => "openai", "source" => "backup"}, ctx.http_opts)

    assert {:ok, invm_keys} = InVM.api_keys()
    assert {:ok, ^invm_keys} = HTTP.api_keys(ctx.http_opts)

    assert {:ok, %{removed: "backup", active: "primary"}} =
             HTTP.remove_api_key(%{"provider" => "openai", "source" => "backup"}, ctx.http_opts)

    # Accounts add/discover/activate/remove & login flow
    assert {:ok, %{source: "personal"}} =
             HTTP.add_account(%{"source" => "personal"}, ctx.http_opts)

    assert {:ok, invm_disc} = InVM.discover_logins()
    assert {:ok, ^invm_disc} = HTTP.discover_logins(ctx.http_opts)

    assert {:ok, flow} =
             HTTP.start_login(
               %{
                 "provider" => "openai_codex",
                 "request_id" => "http-login-1",
                 "source" => "personal"
               },
               ctx.http_opts
             )

    assert {:ok, %{operation: op, state: "cancelled"}} =
             HTTP.login_operation(:cancel, %{"operation" => flow.operation}, ctx.http_opts)

    assert op == flow.operation

    assert {:ok, %{removed: "personal"}} =
             HTTP.remove_account(%{"source" => "personal"}, ctx.http_opts)

    # Provider catalog & staging
    assert {:ok, invm_cat} = InVM.provider_catalog()
    assert {:ok, ^invm_cat} = HTTP.provider_catalog(ctx.http_opts)

    models_json =
      JSON.encode!(%{
        "vendor/m1" => %{
          "name" => "M1",
          "context_window" => 32_000,
          "max_output_tokens" => 4_096,
          "supports_reasoning" => false,
          "supports_images" => false,
          "price_per_million_tokens" => %{
            "input" => 0,
            "output" => 0,
            "cache_read" => 0,
            "cache_write" => 0
          }
        }
      })

    assert :ok =
             HTTP.stage_provider(
               %{
                 "id" => "custom-http",
                 "name" => "Custom HTTP",
                 "base_url" => "https://custom.example.invalid/v1",
                 "models" => models_json,
                 "revision" => invm_cat.revision
               },
               ctx.http_opts
             )

    assert {:ok, %{pending?: true, revision: rev2}} = HTTP.provider_catalog(ctx.http_opts)

    assert :ok =
             HTTP.remove_provider(
               %{"id" => "custom-http", "revision" => rev2},
               ctx.http_opts
             )

    assert {:ok, %{providers: %{}, pending?: false}} = HTTP.provider_catalog(ctx.http_opts)

    # Commands, triage, stop, archive, fork, deliver_signal
    assert {:ok, %{session: sess}} =
             HTTP.create_session(%{"cwd" => ctx.projects_dir}, ctx.http_opts)

    sid = sess.session_id

    assert {:ok, receipt} =
             HTTP.execute_command(
               sid,
               %{
                 "version" => 1,
                 "conversation_id" => 1,
                 "request_id" => "http-cmd-1",
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Hello HTTP"}
               },
               ctx.http_opts
             )

    assert receipt.status == "done"

    assert {:ok, sig_receipt} =
             HTTP.deliver_signal(
               sid,
               %{"request_id" => "sig-1", "topic" => "build", "payload" => %{"ok" => true}},
               ctx.http_opts
             )

    assert sig_receipt.topic == "build"

    assert {:ok, invm_entries} = InVM.scan_entries(sid, "1", %{"limit" => 10})
    assert {:ok, ^invm_entries} = HTTP.scan_entries(sid, "1", %{"limit" => 10}, ctx.http_opts)

    assert {:ok, %{session: triaged}} =
             HTTP.triage_session(sid, %{"needs_attention" => false}, ctx.http_opts)

    assert triaged.needs_attention == false

    assert {:ok, %{session: stopped}} = HTTP.stop_session(sid, %{}, ctx.http_opts)
    assert stopped.session_id == sid

    assert {:ok, %{session: forked}} =
             HTTP.fork_session(
               sid,
               %{"cwd" => ctx.projects_dir, "conversation_id" => "1"},
               ctx.http_opts
             )

    refute forked.session_id == sid

    assert {:ok, %{session: archived}} =
             HTTP.archive_session(sid, %{"archived" => true}, ctx.http_opts)

    assert archived.archived == true
  end

  test "supports configure approval_policy/budget, approve_tool, and abort task_id over HTTP",
       ctx do
    assert {:ok, %{session: sess}} =
             HTTP.create_session(
               %{"cwd" => ctx.projects_dir, "harness_id" => "coding"},
               ctx.http_opts
             )

    sid = sess.session_id
    assert sess.harness_id == "coding"

    assert {:ok, ext_status} = HTTP.get_extension_status(sid, "1", ctx.http_opts)
    assert ext_status["session_id"] == sid
    assert ext_status["conversation_id"] == "1"

    assert {:ok, cfg_receipt} =
             HTTP.execute_command(
               sid,
               %{
                 "version" => 1,
                 "conversation_id" => 1,
                 "request_id" => "http-cfg-policy-budget",
                 "command" => "configure",
                 "args" => %{
                   "approval_policy" => "mutating",
                   "budget" => %{"max_turns" => 3, "max_cost_usd" => 1.5}
                 }
               },
               ctx.http_opts
             )

    assert cfg_receipt.status == "done"

    assert {:error, :not_found} =
             HTTP.execute_command(
               sid,
               %{
                 "version" => 1,
                 "conversation_id" => 1,
                 "request_id" => "http-approve-missing",
                 "command" => "approve_tool",
                 "args" => %{"task_id" => 9999, "decision" => "allow"}
               },
               ctx.http_opts
             )

    assert {:error, :not_found} =
             HTTP.execute_command(
               sid,
               %{
                 "version" => 1,
                 "conversation_id" => 1,
                 "request_id" => "http-abort-missing",
                 "command" => "abort",
                 "args" => %{"task_id" => 9999}
               },
               ctx.http_opts
             )
  end

  test "a second HTTP subscriber gets the latest subagent blocker at the same cursor", ctx do
    assert {:ok, %{session: session}} =
             HTTP.create_session(%{"cwd" => ctx.projects_dir}, ctx.http_opts)

    sid = session.session_id

    assert {:ok, {:snapshot, seq, _}} =
             HTTP.subscribe_conversation(sid, "1", self(), nil, ctx.http_opts)

    wait_frame =
      JSON.encode!(%{
        "base_seq" => seq,
        "doc_ops" => %{
          "live" => [["set", ["subagent_waits"], %{"call" => %{"detail" => "quota"}}]]
        }
      })

    Registry.dispatch(ctx.daemon_opts[:pubsub], {:conversation, sid, 1}, fn entries ->
      for {pid, _} <- entries, do: send(pid, {:ephemeral_frame, wait_frame})
    end)

    assert_receive {:ephemeral_frame, ^wait_frame}, 2_000

    second =
      Task.async(fn ->
        initial = HTTP.subscribe_conversation(sid, "1", self(), nil, ctx.http_opts)
        frame = receive do: ({:ephemeral_frame, bin} -> bin)
        {initial, frame}
      end)

    assert {{:ok, {:snapshot, ^seq, _}}, ^wait_frame} = Task.await(second)
  end

  test "SSE bridge streams catalog frames, conversation commits, and ephemeral deltas", ctx do
    assert {:ok, {:snapshot, cat_seq, cat_bin}} = HTTP.subscribe_sessions(self(), ctx.http_opts)
    assert is_integer(cat_seq)
    assert %{"sessions" => []} = JSON.decode!(cat_bin)

    assert {:ok, %{session: sess}} =
             HTTP.create_session(
               %{"cwd" => ctx.projects_dir, "title" => "SSE Demo"},
               ctx.http_opts
             )

    sid = sess.session_id
    assert_receive {:catalog_frame, _seq, frame_bin}, 2_000
    assert %{"type" => "upsert", "session" => %{"session_id" => ^sid}} = JSON.decode!(frame_bin)

    assert {:ok, {:snapshot, conv_seq, conv_bin}} =
             HTTP.subscribe_conversation(sid, "1", self(), nil, ctx.http_opts)

    assert is_integer(conv_seq)
    assert %{"session_id" => ^sid} = JSON.decode!(conv_bin)

    assert {:ok, _} =
             HTTP.execute_command(
               sid,
               %{
                 "version" => 1,
                 "conversation_id" => 1,
                 "request_id" => "sse-turn-1",
                 "command" => "submit",
                 "args" => %{"type" => "input", "content" => "Say hi"}
               },
               ctx.http_opts
             )

    assert_receive {:ephemeral_frame, eph_bin}, 2_000
    assert is_binary(eph_bin) and byte_size(eph_bin) > 0
    assert is_map(JSON.decode!(eph_bin))

    assert_receive {:commit_frame, user_seq, user_bin}, 2_000
    assert user_seq > conv_seq
    assert JSON.decode!(user_bin)["session_id"] == sid

    assert_receive {:commit_frame, commit_seq, commit_bin}, 2_000
    assert commit_seq > user_seq
    assert JSON.decode!(commit_bin)["session_id"] == sid

    # Verify replay when re-subscribing with last_event_id
    # Keep another subscriber attached or wait for bridge shutdown; re-subscribing
    # after the last subscriber leaves starts a fresh bridge with a snapshot at commit_seq.
    assert :ok = HTTP.unsubscribe_conversation(sid, "1", ctx.http_opts)

    assert {:ok, initial_rejoin} =
             HTTP.subscribe_conversation(sid, "1", self(), commit_seq, ctx.http_opts)

    assert initial_rejoin == {:replay, []} or
             match?({:snapshot, ^commit_seq, _bin}, initial_rejoin)

    # Also verify replay when a new subscriber joins with an older seq
    assert {:ok, _} =
             HTTP.execute_command(
               sid,
               %{
                 "version" => 1,
                 "conversation_id" => 1,
                 "request_id" => "sse-turn-2",
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Note"}
               },
               ctx.http_opts
             )

    assert_receive {:commit_frame, commit_seq_2, _}, 2_000
    assert commit_seq_2 > commit_seq

    assert :ok = HTTP.unsubscribe_conversation(sid, "1", ctx.http_opts)
    assert :ok = HTTP.unsubscribe_sessions(ctx.http_opts)
  end

  test "reads and saves workspace AGENTS.md over HTTP with revision fencing", ctx do
    assert {:error, :enoent} =
             HTTP.read_workspace_agents("host", ctx.projects_dir, ctx.http_opts)

    path = Path.join(ctx.projects_dir, "AGENTS.md")
    File.write!(path, "initial\n")

    assert {:ok, %{text: "initial\n", revision: rev1}} =
             HTTP.read_workspace_agents("host", ctx.projects_dir, ctx.http_opts)

    assert {:ok, rev2} =
             HTTP.save_workspace_agents(
               "host",
               ctx.projects_dir,
               rev1,
               "updated\n",
               ctx.http_opts
             )

    assert rev2 != rev1
    assert File.read!(path) == "updated\n"

    assert {:error, :file_changed} =
             HTTP.save_workspace_agents("host", ctx.projects_dir, rev1, "stale\n", ctx.http_opts)
  end

  test "SSEBridge handles missing session 404 for concurrent initial waiters, stalled initial snapshot timeout, and >64-commit ring eviction",
       ctx do
    start_supervised!({Task.Supervisor, name: HWeb.TaskSupervisor})

    # 1. Two concurrent initial subscribers on a non-existent session both get {:error, :not_found}
    waiters_404 =
      for _ <- 1..2 do
        Task.async(fn ->
          HTTP.subscribe_conversation("missing-sse-session", "1", self(), nil, ctx.http_opts)
        end)
      end

    assert [{:error, :not_found}, {:error, :not_found}] = Task.await_many(waiters_404, 2_000)

    # 2. Upstream returns 200 OK headers for SSE but stalls without sending initial snapshot:
    #    bridge times out, unregisters itself, and replies {:error, :daemon_unavailable}
    stalled_plug = fn conn, _opts ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)
      |> then(fn c ->
        receive do
        after
          300 -> c
        end
      end)
    end

    stalled_listener =
      start_supervised!(
        {Bandit, plug: stalled_plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :stalled_sse_bandit
      )

    {:ok, {_ip, stalled_port}} = ThousandIsland.listener_info(stalled_listener)

    stalled_opts =
      ctx.http_opts
      |> Keyword.put(:daemon_url, "http://127.0.0.1:#{stalled_port}")
      |> Keyword.put(:subscribe_timeout_ms, 80)

    assert {:error, :daemon_unavailable} = HTTP.subscribe_sessions(self(), stalled_opts)

    # 3. Ring eviction past 64 commits: an evicted cursor (< ring_base_seq) fetches fresh from daemon
    #    instead of returning a truncated partial replay!
    assert {:ok, %{session: sess}} =
             HTTP.create_session(%{"cwd" => ctx.projects_dir}, ctx.http_opts)

    sid = sess.session_id

    assert {:ok, {:snapshot, snap_seq, _}} =
             HTTP.subscribe_conversation(sid, "1", self(), nil, ctx.http_opts)

    for i <- 1..68 do
      assert {:ok, _} =
               HTTP.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "conversation_id" => 1,
                   "request_id" => "ring-evict-#{i}",
                   "command" => "submit",
                   "args" => %{"type" => "write", "content" => "Msg #{i}"}
                 },
                 ctx.http_opts
               )
    end

    # Wait until the 68th commit arrives on the bridge
    last_seq =
      Enum.reduce(1..68, snap_seq, fn _, _acc ->
        assert_receive {:commit_frame, seq, _}, 2_000
        seq
      end)

    assert last_seq >= snap_seq + 68

    # Late subscriber with evicted cursor `snap_seq` must NOT lose the first 4 evicted commits:
    late =
      Task.async(fn ->
        HTTP.subscribe_conversation(sid, "1", self(), snap_seq, ctx.http_opts)
      end)

    case Task.await(late, 3_000) do
      {:ok, {:snapshot, fresh_seq, bin}} ->
        assert fresh_seq >= snap_seq + 68
        assert length(JSON.decode!(bin)["entries"]) == 50

      {:ok, {:replay, frames}} ->
        # If daemon replayed all 68 (impossible since daemon ring is also 64, so daemon sends snapshot!),
        # ensure zero silent frame drops:
        assert length(frames) >= 68
    end

    assert :ok = HTTP.unsubscribe_conversation(sid, "1", ctx.http_opts)
  end

  test "Transport passes finch: [name: pool] without Req deprecation warnings and omits :finch when :connect_options is set",
       ctx do
    start_supervised!({Finch, name: HWeb.Backend.Finch, pools: %{default: [size: 4, count: 1]}})

    assert {:ok, cfg} = HTTP.config(ctx.http_opts)
    req_opts = HTTP.build_req_opts(cfg, "/api/v1/sessions")
    assert Keyword.get(req_opts, :finch) == [name: HWeb.Backend.Finch]

    atom_override = HTTP.build_req_opts(cfg, "/api/v1/sessions", finch: HWeb.Backend.Finch)
    assert Keyword.get(atom_override, :finch) == [name: HWeb.Backend.Finch]

    probe_cfg = %{cfg | req_opts: [connect_options: [timeout: 2_000], redirect: false]}
    probe_opts = HTTP.build_req_opts(probe_cfg, "/api/v1/daemon/status")
    refute Keyword.has_key?(probe_opts, :finch)

    stderr =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, sessions} = HTTP.list_sessions(%{}, ctx.http_opts)
        assert is_list(sessions)
      end)

    refute stderr =~ "setting `:finch` to a Finch pool name is deprecated"
  end

  test "workbench CRUD and SSEBridge streaming match InVM shapes over HTTP and Unix socket",
       ctx do
    assert {:ok, invm_default} = InVM.get_workbench("default")
    assert {:ok, ^invm_default} = HTTP.get_workbench("default", ctx.http_opts)
    assert {:ok, ^invm_default} = HTTP.get_workbench("default", ctx.uds_opts)
    assert invm_default["workbench_id"] == "default"
    assert invm_default["active_session_id"] == nil
    assert invm_default["layout"]["preset_id"] == "empty-workbench"

    assert {:ok, {:snapshot, snap_seq, snap_bin}} =
             HTTP.subscribe_workbench("tab-http-1", self(), ctx.http_opts)

    assert snap_seq >= 1
    assert %{"workbench_id" => "tab-http-1"} = JSON.decode!(snap_bin)

    assert {:ok, %{session: sess}} =
             HTTP.create_session(
               %{"cwd" => ctx.projects_dir, "title" => "WB HTTP"},
               ctx.http_opts
             )

    sid = sess.session_id

    assert {:ok, opened} =
             HTTP.open_workbench(
               %{"workbench_id" => "tab-http-1", "session_id" => sid, "conversation_id" => "1"},
               ctx.uds_opts
             )

    assert opened["active_session_id"] == sid
    assert opened["active_conversation_id"] == "1"
    assert Map.has_key?(opened["layout"]["panes"], "chat")

    assert_receive {:workbench_frame, "tab-http-1", bind_seq, bind_bin}, 2_000
    assert bind_seq > snap_seq
    assert %{"active_session_id" => ^sid} = JSON.decode!(bind_bin)

    assert {:ok, closed_chat} =
             HTTP.update_workbench(
               "tab-http-1",
               %{"action" => "close_pane", "pane_id" => "chat"},
               ctx.http_opts
             )

    assert closed_chat["active_session_id"] == nil
    refute Map.has_key?(closed_chat["layout"]["panes"], "chat")

    assert_receive {:workbench_frame, "tab-http-1", close_seq, close_bin}, 2_000
    assert close_seq > bind_seq
    assert %{"active_session_id" => nil} = JSON.decode!(close_bin)

    assert :ok = HTTP.unsubscribe_workbench("tab-http-1", ctx.http_opts)
  end
end
