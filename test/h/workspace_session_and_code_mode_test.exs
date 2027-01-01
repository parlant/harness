defmodule H.WorkspaceSessionAndCodeModeTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias H.{Auth, Catalog, Daemon, Transcript, Workbench, WorkspaceLayout, WorkspaceLease}
  alias H.CodeMode.{Catalogue, Contracts, Result}
  alias H.Extensions.Web
  alias H.HTTP.Router
  alias H.Provider.Fake
  alias H.Storage.File.{Migration, Wal}
  alias H.Tools.Workspace

  defmodule DemoPaneComponent do
    def render(_assigns), do: :ok
    def custom_pane(_assigns), do: :ok
  end

  defmodule DemoLivePane do
    def __live__, do: %{kind: :component}
    def update(assigns, socket), do: {:ok, Map.merge(socket, assigns)}
    def render(_assigns), do: :ok
  end

  defmodule BadPaneModule do
    def not_render(_assigns), do: :ok
  end

  defp start_stack(script, extra_opts \\ []) do
    base = if File.dir?("/private/tmp"), do: "/private/tmp", else: System.tmp_dir!()
    id = System.unique_integer([:positive, :monotonic])
    root = Path.join(base, "h-ws-int-#{id}")
    data_dir = Path.join(root, "data")
    cwd = Path.join(root, "work")
    File.mkdir_p!(data_dir)
    File.mkdir_p!(cwd)
    File.write!(Path.join(cwd, "README.md"), "# Hello Workspace\n")
    on_exit(fn -> File.rm_rf!(root) end)

    registry = :"H.WsInt.Registry.#{id}"
    pubsub = :"H.WsInt.PubSub.#{id}"
    catalog = :"H.WsInt.Catalog.#{id}"
    table = :"h_ws_int_catalog_#{id}"
    lease = :"H.WsInt.Lease.#{id}"
    workbench = :"H.WsInt.Workbench.#{id}"
    runtime_sup = :"H.WsInt.RuntimeSup.#{id}"
    auth_server = :"H.WsInt.Auth.#{id}"
    auth_table = :"h_ws_int_auth_#{id}"
    fake = start_supervised!({Fake, script: script})

    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({WorkspaceLease, name: lease})

    start_supervised!({Workbench, [name: workbench, data_dir: data_dir, pubsub: pubsub]},
      id: workbench
    )

    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime_sup})
    start_supervised!({Auth, data_dir: data_dir, name: auth_server, table: auth_table})

    opts =
      Keyword.merge(
        [
          registry: registry,
          pubsub: pubsub,
          catalog: catalog,
          catalog_table: table,
          workspace_lease: lease,
          workbench: workbench,
          runtime_sup: runtime_sup,
          data_dir: data_dir,
          provider: Fake,
          provider_config: %{server: fake},
          storage_mod: H.Storage.File,
          storage_opts: [sync: :none],
          default_model: "fake:coder"
        ],
        extra_opts
      )

    %{
      id: id,
      root: root,
      data_dir: data_dir,
      cwd: cwd,
      opts: opts,
      registry: registry,
      pubsub: pubsub,
      lease: lease,
      workbench: workbench,
      runtime_sup: runtime_sup,
      auth_server: auth_server,
      auth_table: auth_table,
      token: Auth.owner_token(auth_table),
      fake: fake
    }
  end

  defp authed_conn(method, path, body, token) do
    base =
      if is_nil(body),
        do: conn(method, path),
        else: conn(method, path, body) |> put_req_header("content-type", "application/json")

    %{base | req_headers: [{"host", "127.0.0.1:4000"} | base.req_headers]}
    |> put_req_header("authorization", "Bearer #{token}")
  end

  describe "standalone H.Workbench and storage migration" do
    test "manages multi-tab instances, persists workbench.json, and omits workspace from session snapshots" do
      env = start_stack([])
      sid_a = "wb-sess-a-#{env.id}"
      sid_b = "wb-sess-b-#{env.id}"

      assert {:ok, _} =
               Daemon.create_session(%{"session_id" => sid_a, "cwd" => env.cwd}, env.opts)

      assert {:ok, _} =
               Daemon.create_session(%{"session_id" => sid_b, "cwd" => env.cwd}, env.opts)

      # Session snapshots (both live and cold/archived) no longer contain docs["workspace"],
      # and legacy "workspace" session commands are rejected at validation boundary.
      assert {:ok, {:snapshot, _seq, live_snap_bin}} =
               Daemon.subscribe_conversation(sid_a, "1", self(), nil, env.opts)

      live_snap = JSON.decode!(live_snap_bin)
      refute Map.has_key?(live_snap["docs"], "workspace")
      {:ok, t0} = Transcript.apply_snapshot(Transcript.new(), live_snap)
      refute Map.has_key?(t0.docs, "workspace")

      assert {:error, {:bad_request, msg}} =
               Daemon.execute_command(
                 sid_a,
                 %{
                   "version" => 1,
                   "request_id" => "legacy-ws-cmd",
                   "conversation_id" => 1,
                   "command" => "workspace",
                   "args" => %{"action" => "reset"}
                 },
                 env.opts
               )

      assert msg =~ "command"

      # Fresh unpersisted workbench starts in session-independent empty_workbench layout
      assert {:ok, wb0} = Daemon.get_workbench("default", env.opts)
      assert wb0["active_session_id"] == nil
      assert wb0["active_conversation_id"] == nil
      assert wb0["layout"] == WorkspaceLayout.empty_workbench()

      # Tab 1 subscribes to "default" and binds sid_a
      assert {:ok, {:snapshot, 1, _}} = Daemon.subscribe_workbench("default", self(), env.opts)

      assert {:ok, tab1} =
               Daemon.open_workbench(
                 %{"workbench_id" => "default", "session_id" => sid_a, "conversation_id" => "1"},
                 env.opts
               )

      assert tab1["active_session_id"] == sid_a
      assert tab1["active_conversation_id"] == "1"

      assert tab1["layout"]["panes"]["chat"]["params"] == %{
               "session_id" => sid_a,
               "conversation_id" => "1"
             }

      assert_receive {:workbench_frame, "default", seq1, frame1_bin}
      assert JSON.decode!(frame1_bin)["seq"] == seq1

      # Tab 2 opens an independent concurrent workbench instance bound to sid_b without clobbering Tab 1!
      assert {:ok, tab2} =
               Daemon.open_workbench(
                 %{"workbench_id" => "wb-tab-2", "session_id" => sid_b, "conversation_id" => "1"},
                 env.opts
               )

      assert tab2["workbench_id"] == "wb-tab-2"
      assert tab2["active_session_id"] == sid_b

      assert {:ok, tab2_updated} =
               Daemon.update_workbench(
                 "wb-tab-2",
                 %{
                   "action" => "open_pane",
                   "kind" => "file_preview",
                   "position" => "right",
                   "params" => %{"path" => "README.md"}
                 },
                 env.opts
               )

      assert tab2_updated["layout"]["active_pane_id"] == "preview"
      refute_receive {:workbench_frame, "default", _, _}

      # Tab 1 still holds sid_a without preview pane!
      assert {:ok, tab1_still} = Daemon.get_workbench("default", env.opts)
      assert tab1_still["active_session_id"] == sid_a
      refute Map.has_key?(tab1_still["layout"]["panes"], "preview")

      # Closing the chat pane in Tab 1 transitions cleanly to zero chat panes (active_session_id: nil)
      assert {:ok, tab1_no_chat} =
               Daemon.update_workbench(
                 "default",
                 %{"action" => "close_pane", "pane_id" => "chat"},
                 env.opts
               )

      assert tab1_no_chat["active_session_id"] == nil
      assert tab1_no_chat["active_conversation_id"] == nil
      refute Map.has_key?(tab1_no_chat["layout"]["panes"], "chat")
      assert Map.has_key?(tab1_no_chat["layout"]["panes"], "sidebar")

      # Persisted in <data_dir>/workbench.json across H.Workbench restart
      wb_file = Path.join(env.data_dir, "workbench.json")
      assert File.regular?(wb_file)

      stop_supervised!(env.workbench)

      restarted_wb = :"H.WsInt.WorkbenchRestarted.#{env.id}"

      start_supervised!(
        {Workbench, [name: restarted_wb, data_dir: env.data_dir, pubsub: env.pubsub]},
        id: restarted_wb
      )

      restarted_opts = Keyword.put(env.opts, :workbench, restarted_wb)
      assert {:ok, reloaded} = Daemon.get_workbench("default", restarted_opts)
      assert reloaded["active_session_id"] == nil
      refute Map.has_key?(reloaded["layout"]["panes"], "chat")
      assert Map.has_key?(reloaded["layout"]["panes"], "sidebar")

      # ColdSession snapshot also omits docs["workspace"]
      assert {:ok, _} = Daemon.archive_session(sid_b, %{"archived" => true}, restarted_opts)

      assert {:ok, {:snapshot, _cold_seq, cold_bin}} =
               Daemon.subscribe_conversation(sid_b, "1", self(), nil, restarted_opts)

      refute Map.has_key?(JSON.decode!(cold_bin)["docs"], "workspace")
    end

    test "Migration.purge_legacy_workspace_docs scrubs dirty snapshots and WALs while leaving clean stores untouched" do
      base = if File.dir?("/private/tmp"), do: "/private/tmp", else: System.tmp_dir!()
      id = System.unique_integer([:positive, :monotonic])
      data_dir = Path.join(base, "h-wb-mig-#{id}")
      dirty_dir = Path.join([data_dir, "sessions", "dirty-sess"])
      clean_dir = Path.join([data_dir, "sessions", "clean-sess"])
      File.mkdir_p!(dirty_dir)
      File.mkdir_p!(clean_dir)
      on_exit(fn -> File.rm_rf!(data_dir) end)

      {:ok, custom_legacy_ws} =
        WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), %{
          "action" => "open_pane",
          "kind" => "file_browser",
          "position" => "left"
        })

      # Write a clean session snapshot + empty WAL and record its exact bytes/inode
      clean_snap_path = Path.join(clean_dir, "snapshot.2.json")

      clean_snap = %{
        "v" => 1,
        "seq" => 2,
        "next_id" => 4,
        "session_meta" => %{"session_id" => "clean-sess", "cwd" => "/tmp"},
        "conversations" => [
          %{"id" => 1, "parent" => nil, "owner" => "ownerless", "entry_ids" => [3]}
        ],
        "entries" => [
          %{
            "id" => 3,
            "conversation_id" => 1,
            "seq" => 2,
            "kind" => "message",
            "data" => %{"role" => "user", "content" => "Keep me untouched"},
            "created_at" => 1_700_000_000_000
          }
        ],
        "submissions" => [],
        "tasks" => [],
        "docs" => [
          %{
            "address" => %{"scope" => "conversation", "id" => 1, "kind" => "agent"},
            "revisions" => [
              %{
                "seq" => 1,
                "value" => %{
                  "kind" => "agent",
                  "version" => 1,
                  "value" => %{"model" => "fake:coder"}
                }
              }
            ]
          }
        ]
      }

      File.write!(clean_snap_path, JSON.encode!(clean_snap))
      clean_bytes_before = File.read!(clean_snap_path)
      clean_inode_before = File.stat!(clean_snap_path).inode

      # Write a dirty session snapshot (with {:session, "workspace"} + workspace submission)
      # PLUS a WAL frame at seq 3 updating {:session, "workspace"} and appending entry 5!
      dirty_snap = %{
        "v" => 1,
        "seq" => 2,
        "next_id" => 5,
        "session_meta" => %{"session_id" => "dirty-sess", "cwd" => "/tmp"},
        "conversations" => [
          %{"id" => 1, "parent" => nil, "owner" => "ownerless", "entry_ids" => []}
        ],
        "entries" => [],
        "submissions" => [
          %{
            "id" => 2,
            "request_id" => "ws-req-1",
            "fingerprint" => "fp1",
            "kind" => "workspace",
            "status" => "done",
            "conversation_id" => 1,
            "seq" => 2
          },
          %{
            "id" => 4,
            "request_id" => "user-req-1",
            "fingerprint" => "fp2",
            "kind" => "input",
            "status" => "done",
            "conversation_id" => 1,
            "seq" => 2
          }
        ],
        "tasks" => [],
        "docs" => [
          %{
            "address" => %{"scope" => "session", "kind" => "workspace"},
            "revisions" => [
              %{
                "seq" => 2,
                "value" => %{
                  "kind" => "workspace",
                  "version" => 1,
                  "value" => WorkspaceLayout.default()
                }
              }
            ]
          },
          %{
            "address" => %{"scope" => "conversation", "id" => 1, "kind" => "agent"},
            "revisions" => [
              %{
                "seq" => 1,
                "value" => %{
                  "kind" => "agent",
                  "version" => 1,
                  "value" => %{"model" => "fake:coder"}
                }
              }
            ]
          }
        ]
      }

      File.write!(Path.join(dirty_dir, "snapshot.2.json"), JSON.encode!(dirty_snap))

      wal_frame =
        Wal.encode_frame(6, [
          {3,
           [
             {:append_entry,
              %{
                id: 5,
                conversation_id: 1,
                seq: 3,
                kind: "message",
                data: %{"role" => "user", "content" => "Preserved WAL message"},
                created_at: 1_700_000_000_100
              }},
             {:put_doc, {:session, "workspace"},
              %{"kind" => "workspace", "version" => 1, "value" => custom_legacy_ws}}
           ]}
        ])

      File.write!(Path.join(dirty_dir, "commit.log"), wal_frame)

      # Boot H.Workbench on data_dir -> runs Migration, scrubs dirty-sess, seeds workbench.json, leaves clean-sess untouched!
      wb_name = :"H.WbMig.#{id}"
      start_supervised!({Workbench, name: wb_name, data_dir: data_dir, pubsub: nil})

      # Clean directory was NOT rewritten on disk
      assert File.read!(clean_snap_path) == clean_bytes_before
      assert File.stat!(clean_snap_path).inode == clean_inode_before

      # Dirty directory was compacted to snapshot.3.json with zero workspace docs/submissions and truncated WAL
      refute File.exists?(Path.join(dirty_dir, "snapshot.2.json"))
      compacted_raw = Path.join(dirty_dir, "snapshot.3.json") |> File.read!()
      refute compacted_raw =~ ~s("kind":"workspace")
      compacted = JSON.decode!(compacted_raw)
      assert compacted["seq"] == 3
      assert [%{"request_id" => "user-req-1"}] = compacted["submissions"]
      assert [%{"id" => 5}] = compacted["entries"]
      assert File.stat!(Path.join(dirty_dir, "commit.log")).size == 0

      # Second migration pass is a pure no-op (migrated_count == 0)
      assert {:ok, %{migrated_count: 0}} = Migration.purge_legacy_workspace_docs(data_dir)

      # And workbench.json was seeded from the custom legacy layout!
      assert {:ok, seeded_wb} = Workbench.get_workbench("default", workbench: wb_name)
      assert Map.has_key?(seeded_wb["layout"]["panes"], "files")
      assert Map.has_key?(seeded_wb["layout"]["panes"], "chat")
    end
  end

  describe "HTTP /api/v1/workspace-presets routes" do
    test "lists, saves, sets default, and deletes user presets over HTTP" do
      env = start_stack([])

      router_opts =
        Router.init(
          port: 4000,
          auth_server: env.auth_server,
          auth_table: env.auth_table,
          daemon: H.Daemon,
          daemon_opts: env.opts
        )

      # GET /api/v1/workspace-presets
      conn =
        authed_conn(:get, "/api/v1/workspace-presets", nil, env.token)
        |> Router.call(router_opts)

      assert conn.status == 200
      body = JSON.decode!(conn.resp_body)
      assert body["default_preset_id"] == "default"
      assert length(body["presets"]) == 4

      # POST /api/v1/workspace-presets
      {:ok, custom_layout} =
        WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), %{
          "action" => "open_pane",
          "kind" => "sidebar"
        })

      save_conn =
        authed_conn(
          :post,
          "/api/v1/workspace-presets",
          JSON.encode!(%{"name" => "My Split", "layout" => custom_layout, "set_default" => true}),
          env.token
        )
        |> Router.call(router_opts)

      assert save_conn.status == 200
      saved = JSON.decode!(save_conn.resp_body)
      assert saved["preset"]["id"] == "my-split"
      assert saved["default_preset_id"] == "my-split"

      # POST /api/v1/workspace-presets/default
      def_conn =
        authed_conn(
          :post,
          "/api/v1/workspace-presets/default",
          JSON.encode!(%{"preset_id" => "chat-and-files"}),
          env.token
        )
        |> Router.call(router_opts)

      assert def_conn.status == 200
      assert JSON.decode!(def_conn.resp_body)["default_preset_id"] == "chat-and-files"

      # POST /api/v1/workspace-presets/remove on built-in -> 409 conflict
      conflict_conn =
        authed_conn(
          :post,
          "/api/v1/workspace-presets/remove",
          JSON.encode!(%{"preset_id" => "default"}),
          env.token
        )
        |> Router.call(router_opts)

      assert conflict_conn.status == 409

      # POST /api/v1/workspace-presets/remove on user preset -> 200
      del_conn =
        authed_conn(
          :post,
          "/api/v1/workspace-presets/remove",
          JSON.encode!(%{"preset_id" => "my-split"}),
          env.token
        )
        |> Router.call(router_opts)

      assert del_conn.status == 200
      assert JSON.decode!(del_conn.resp_body)["deleted_id"] == "my-split"

      # POST /api/v1/workbenches, GET /api/v1/workbenches/:id, and POST /api/v1/workbenches/:id
      open_wb_conn =
        authed_conn(
          :post,
          "/api/v1/workbenches",
          JSON.encode!(%{"workbench_id" => "wb-http-1"}),
          env.token
        )
        |> Router.call(router_opts)

      assert open_wb_conn.status == 200
      assert JSON.decode!(open_wb_conn.resp_body)["workbench_id"] == "wb-http-1"

      upd_wb_conn =
        authed_conn(
          :post,
          "/api/v1/workbenches/wb-http-1",
          JSON.encode!(%{"action" => "open_pane", "kind" => "settings", "position" => "tab"}),
          env.token
        )
        |> Router.call(router_opts)

      assert upd_wb_conn.status == 200
      assert JSON.decode!(upd_wb_conn.resp_body)["layout"]["active_pane_id"] == "settings"

      get_wb_conn =
        authed_conn(:get, "/api/v1/workbenches/wb-http-1", nil, env.token)
        |> Router.call(router_opts)

      assert get_wb_conn.status == 200
      assert JSON.decode!(get_wb_conn.resp_body)["layout"]["active_pane_id"] == "settings"
    end
  end

  describe "direct H.Tools.Workspace execution and zero WorkspaceLease contention" do
    test "executes workspace tool without waiting on a held filesystem WorkspaceLease and validates relative paths" do
      observer = self()

      env =
        start_stack([
          {:reply, [],
           %{
             content: [],
             tool_calls: [
               %{
                 id: "call_ws_1",
                 name: "workspace",
                 arguments: %{
                   "op" => "open_pane",
                   "kind" => "file_preview",
                   "path" => "README.md",
                   "position" => "right"
                 }
               }
             ],
             finish_reason: "tool_calls"
           }},
          fn request, _emit ->
            send(observer, {:second_request, request})

            {:ok,
             %{
               content: [%{type: "text", text: "Opened README.md preview."}],
               tool_calls: [],
               finish_reason: "stop",
               usage: %{}
             }}
          end
        ])

      sid = "ws-tool-#{env.id}"
      assert {:ok, _} = Daemon.create_session(%{"session_id" => sid, "cwd" => env.cwd}, env.opts)

      # Open a browser-tab workbench instance tracking sid ("wb-active-tab") so the tool targets it!
      assert {:ok, _} =
               Daemon.open_workbench(
                 %{
                   "workbench_id" => "wb-active-tab",
                   "session_id" => sid,
                   "conversation_id" => "1"
                 },
                 env.opts
               )

      # Hold the filesystem WorkspaceLease from an external owner; workspace tool must NOT block!
      {:ok, canonical_cwd} =
        H.ExecutionEnv.resolve_path(H.ExecutionEnv.Host.new(env.cwd), env.cwd)

      assert :ok =
               WorkspaceLease.safe_acquire(
                 env.lease,
                 {"host", canonical_cwd},
                 {"other-session", 1},
                 self()
               )

      assert {:ok, %{request_id: "run-ws-tool"}} =
               Daemon.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "request_id" => "run-ws-tool",
                   "conversation_id" => 1,
                   "command" => "submit",
                   "args" => %{"type" => "input", "content" => "Open README preview"}
                 },
                 env.opts
               )

      assert_receive {:second_request, _req}, 3_000

      assert {:ok, wb_after_tool} = Daemon.get_workbench("wb-active-tab", env.opts)
      ws = wb_after_tool["layout"]
      assert ws["active_pane_id"] == "preview"
      assert ws["panes"]["preview"]["params"]["path"] == "README.md"

      # Standalone path validation rejects absolute and traversal paths
      assert {:error, %{diagnostic: "invalid_path"}} =
               Workspace.execute(
                 %{"op" => "open_pane", "kind" => "file_preview", "path" => "/etc/passwd"},
                 %{workspace_call: fn _ -> flunk("must reject before coordinator call") end}
               )

      assert {:error, %{diagnostic: "invalid_path"}} =
               Workspace.execute(
                 %{"op" => "open_pane", "kind" => "file_preview", "path" => "../secret.txt"},
                 %{workspace_call: fn _ -> flunk("must reject before coordinator call") end}
               )

      assert {:error, %{diagnostic: "workspace_unavailable"}} =
               Workspace.execute(%{"op" => "get"}, %{})

      # Direct H.Tools.Workspace passes tab_pane/activate_tab index/focus and new kinds through
      {:ok, _} =
        Workspace.execute(
          %{
            "op" => "open_pane",
            "kind" => "conversations",
            "position" => "tab",
            "relative_to" => "chat"
          },
          %{
            workspace_call: fn req ->
              assert req.op == "open_pane"
              assert req.action_args["kind"] == "conversations"
              assert req.action_args["position"] == "tab"

              {:ok, ws_next} =
                WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), req.action_args)

              {:ok, %{"workspace" => ws_next}}
            end
          }
        )

      {:ok, _} =
        Workspace.execute(
          %{
            "op" => "arrange",
            "action" => "tab_pane",
            "pane_id" => "inbox",
            "target_pane_id" => "chat",
            "index" => 0,
            "focus" => false
          },
          %{
            workspace_call: fn req ->
              assert req.op == "arrange"
              assert req.action_args["action"] == "tab_pane"
              assert req.action_args["index"] == 0
              assert req.action_args["focus"] == false
              {:ok, %{"workspace" => WorkspaceLayout.default()}}
            end
          }
        )

      {:ok, _} =
        Workspace.execute(
          %{
            "op" => "arrange",
            "action" => "activate_tab",
            "pane_id" => "chat",
            "focus" => false
          },
          %{
            workspace_call: fn req ->
              assert req.op == "arrange"
              assert req.action_args["action"] == "activate_tab"
              assert req.action_args["focus"] == false
              {:ok, %{"workspace" => WorkspaceLayout.default()}}
            end
          }
        )
    end
  end

  describe "Code Mode workspace.* catalogue, contracts, result projection, and live execution" do
    test "exposes workspace.get/open_pane/close_pane/arrange with narrowed schemas and safe Result projection" do
      names = ~w(read write edit bash search_history subagent wait_signal workspace)
      modules = H.Harness.CodeMode.tools()
      tools_map = Map.new(modules, &{&1.name(), &1})
      scope = %{capabilities: names, tools: tools_map}

      for {id, op} <- [
            {"workspace.get", "get"},
            {"workspace.open_pane", "open_pane"},
            {"workspace.close_pane", "close_pane"},
            {"workspace.arrange", "arrange"}
          ] do
        assert {:ok, H.Tools.Workspace, %{"op" => ^op}} = Catalogue.resolve(id, scope)
        assert {:ok, %{"definitions" => [def_map]}} = Catalogue.describe([id], scope)
        schema = def_map["input_schema"]
        refute Map.has_key?(schema["properties"], "op")
        assert def_map["mutating"] == false
        assert def_map["replay_policy"] == "unsafe"

        [example] = def_map["examples"]
        assert {:ok, _} = JSV.validate(example["input"], JSV.build!(schema))
        assert example["source"] =~ "await tools.#{id}(input)"

        enriched = Contracts.enrich(def_map)
        assert enriched["signature"] == "tools.#{id}(arguments: Arguments): Promise<Result>"
      end

      assert {:ok, %{"definitions" => [open_def, arrange_def]}} =
               Catalogue.describe(["workspace.open_pane", "workspace.arrange"], scope)

      assert "conversations" in open_def["input_schema"]["properties"]["kind"]["enum"]
      assert "inbox" in open_def["input_schema"]["properties"]["kind"]["enum"]
      assert "workspaces" in open_def["input_schema"]["properties"]["kind"]["enum"]
      assert "tab" in open_def["input_schema"]["properties"]["position"]["enum"]
      assert "tab_pane" in arrange_def["input_schema"]["properties"]["action"]["enum"]
      assert "activate_tab" in arrange_def["input_schema"]["properties"]["action"]["enum"]
      assert Map.has_key?(arrange_def["input_schema"]["properties"], "index")
      assert Map.has_key?(arrange_def["input_schema"]["properties"], "focus")

      # Natural-language discovery finds workspace.* while preserving fs.read / exec.bash #1 rankings
      assert {:ok, %{"results" => [%{"id" => "fs.read"} | _]}} =
               Catalogue.search("OPEN FILE", names)

      assert {:ok, %{"results" => [%{"id" => "fs.read"} | _]}} =
               Catalogue.search("inspect image contents", names)

      assert {:ok, %{"results" => [%{"id" => "exec.bash"} | _]}} =
               Catalogue.search("terminal process command", names)

      assert {:ok, %{"results" => [%{"id" => "workspace.open_pane"} | _]}} =
               Catalogue.search("open pane", names)

      # Result projection allows only safe public fields and strips arbitrary private details
      projected =
        Result.from_output("workspace.get", %{
          content: [%{"type" => "text", "text" => "{}"}],
          details: %{
            "active_pane_id" => "chat",
            "preset_id" => "default",
            "pane_ids" => ["chat", "preview"],
            "panes" => [
              %{
                "id" => "chat",
                "kind" => "chat",
                "title" => "Chat",
                "floating" => false,
                "secret" => "NEVER_COPY"
              }
            ],
            "open_count" => 2,
            "floating_count" => 0,
            "private_blob" => "NEVER_COPY"
          },
          is_error: false,
          diagnostic: nil
        })

      assert projected["value"] == %{
               "active_pane_id" => "chat",
               "preset_id" => "default",
               "pane_ids" => ["chat", "preview"],
               "panes" => [
                 %{"id" => "chat", "kind" => "chat", "title" => "Chat", "floating" => false}
               ],
               "open_count" => 2,
               "floating_count" => 0
             }

      refute JSON.encode!(projected) =~ "NEVER_COPY"
    end

    test "executes workspace.get, workspace.open_pane, workspace.arrange, and workspace.close_pane live via Code Mode callback" do
      observer = self()

      calls = [
        %{"function" => "workspace.get", "arguments" => %{}},
        %{
          "function" => "workspace.open_pane",
          "arguments" => %{"kind" => "file_preview", "path" => "README.md", "position" => "right"}
        },
        %{
          "function" => "workspace.open_pane",
          "arguments" => %{
            "kind" => "file_browser",
            "position" => "tab",
            "relative_to" => "preview"
          }
        },
        %{
          "function" => "workspace.arrange",
          "arguments" => %{
            "action" => "activate_tab",
            "pane_id" => "preview"
          }
        },
        %{
          "function" => "workspace.arrange",
          "arguments" => %{
            "action" => "tab_pane",
            "pane_id" => "files",
            "target_pane_id" => "chat",
            "index" => 0
          }
        },
        %{
          "function" => "workspace.arrange",
          "arguments" => %{
            "action" => "float_pane",
            "pane_id" => "preview",
            "x" => 100,
            "y" => 80
          }
        },
        %{"function" => "workspace.close_pane", "arguments" => %{"pane_id" => "preview"}},
        %{"function" => "workspace.close_pane", "arguments" => %{"pane_id" => "files"}}
      ]

      env =
        start_stack(
          [
            {:reply, [],
             %{
               content: [],
               tool_calls: [
                 %{
                   id: "code_ws",
                   name: "code",
                   arguments: %{"source" => "live", "input" => calls}
                 }
               ],
               finish_reason: "tool_calls"
             }},
            fn request, _emit ->
              send(observer, {:final_request, request})

              {:ok,
               %{
                 content: [%{type: "text", text: "Code mode workspace calls done."}],
                 tool_calls: [],
                 finish_reason: "stop",
                 usage: %{}
               }}
            end
          ],
          tools: [H.Test.CodeModeTool, H.Tools.Workspace, H.Tools.Read, H.Tools.Discover],
          code_mode_runtime: [
            run: fn req, opts ->
              callback = Keyword.fetch!(opts, :call)

              results =
                Enum.map(req["input"], fn %{"function" => func, "arguments" => args} ->
                  case callback.(func, args) do
                    {:ok, res} ->
                      %{"function" => func, "ok" => true, "value" => res["value"]}

                    {:error, code, msg} ->
                      %{"function" => func, "ok" => false, "code" => code, "message" => msg}
                  end
                end)

              {:ok, results}
            end
          ]
        )

      sid = "ws-cm-#{env.id}"

      assert {:ok, _} =
               Daemon.create_session(
                 %{"session_id" => sid, "cwd" => env.cwd, "harness_id" => "code_mode"},
                 env.opts
               )

      assert {:ok, _} =
               Daemon.open_workbench(
                 %{"workbench_id" => "default", "session_id" => sid, "conversation_id" => "1"},
                 env.opts
               )

      assert {:ok, _} =
               Daemon.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "request_id" => "run-cm-ws",
                   "conversation_id" => 1,
                   "command" => "submit",
                   "args" => %{"type" => "input", "content" => "Exercise workspace code mode"}
                 },
                 env.opts
               )

      assert_receive {:final_request, request}, 5_000

      tool_result_msg =
        Enum.find(request.messages, fn msg ->
          msg.role == "tool" and msg.tool_call_id == "code_ws"
        end)

      assert tool_result_msg != nil
      decoded_results = JSON.decode!(hd(tool_result_msg.content).text)

      assert [
               %{"function" => "workspace.get", "is_error" => false, "value" => get_val},
               %{"function" => "workspace.open_pane", "is_error" => false, "value" => open_val},
               %{
                 "function" => "workspace.open_pane",
                 "is_error" => false,
                 "value" => tab_open_val
               },
               %{"function" => "workspace.arrange", "is_error" => false, "value" => act_tab_val},
               %{"function" => "workspace.arrange", "is_error" => false, "value" => tab_pane_val},
               %{"function" => "workspace.arrange", "is_error" => false, "value" => float_val},
               %{"function" => "workspace.close_pane", "is_error" => false, "value" => close_val},
               %{
                 "function" => "workspace.close_pane",
                 "is_error" => false,
                 "value" => close_files_val
               }
             ] = decoded_results

      assert get_val["active_pane_id"] == "chat"
      assert get_val["open_count"] == 4

      assert open_val["active_pane_id"] == "preview"
      assert open_val["open_count"] == 5
      assert open_val["floating_count"] == 0

      assert tab_open_val["active_pane_id"] == "files"
      assert tab_open_val["open_count"] == 6

      assert act_tab_val["active_pane_id"] == "preview"
      assert tab_pane_val["active_pane_id"] == "files"

      assert float_val["active_pane_id"] == "preview"
      assert float_val["floating_count"] == 1

      assert close_val["open_count"] == 5
      assert close_val["floating_count"] == 0

      assert close_files_val["active_pane_id"] == "chat"
      assert close_files_val["open_count"] == 4
      assert close_files_val["floating_count"] == 0
    end
  end

  describe "H.Extensions.Web :panes seam" do
    test "validates stateless component and LiveComponent :panes and rejects invalid specs" do
      base = if File.dir?("/private/tmp"), do: "/private/tmp", else: System.tmp_dir!()
      pkg = Path.join(base, "h-ext-panes-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([pkg, "priv", "static"]))
      on_exit(fn -> File.rm_rf!(pkg) end)

      # Existing extensions omitting :panes default to panes: []
      assert {:ok, %{panes: []}} = Web.validate(%{}, %{id: "demo.ext", path: pkg})

      # Valid component and LiveComponent panes
      spec = %{
        panes: [
          %{
            id: "metrics",
            title: "Metrics",
            module: DemoPaneComponent,
            function: :custom_pane,
            description: "Live metrics panel"
          },
          %{
            id: "board",
            title: "Task Board",
            module: DemoLivePane
          }
        ]
      }

      assert {:ok, %{panes: [p1, p2]}} = Web.validate(spec, %{id: "demo.ext", path: pkg})

      assert p1 == %{
               ext_id: "demo.ext",
               id: "metrics",
               title: "Metrics",
               module: DemoPaneComponent,
               function: :custom_pane,
               kind: :component,
               description: "Live metrics panel"
             }

      assert p2 == %{
               ext_id: "demo.ext",
               id: "board",
               title: "Task Board",
               module: DemoLivePane,
               function: :render,
               kind: :live_component,
               description: nil
             }

      # Invalid cases: bad slug, blank title, oversized description, missing render/function, duplicate id
      for bad_panes <- [
            [%{id: "BadSlug", title: "X", module: DemoPaneComponent}],
            [%{id: "ok", title: "   ", module: DemoPaneComponent}],
            [%{id: "ok", title: String.duplicate("a", 65), module: DemoPaneComponent}],
            [
              %{
                id: "ok",
                title: "OK",
                module: DemoPaneComponent,
                description: String.duplicate("x", 241)
              }
            ],
            [%{id: "ok", title: "OK", module: BadPaneModule}],
            [%{id: "ok", title: "OK", module: DemoPaneComponent, function: :missing_fn}],
            [
              %{id: "dup", title: "A", module: DemoPaneComponent},
              %{id: "dup", title: "B", module: DemoLivePane}
            ]
          ] do
        assert {:error, :invalid_web_contribution} =
                 Web.validate(%{panes: bad_panes}, %{id: "demo.ext", path: pkg})
      end
    end
  end
end
