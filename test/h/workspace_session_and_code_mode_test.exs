defmodule H.WorkspaceSessionAndCodeModeTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias H.{Auth, Catalog, Daemon, Transcript, WorkspaceLayout, WorkspaceLease}
  alias H.CodeMode.{Catalogue, Contracts, Result}
  alias H.Extensions.Web
  alias H.HTTP.Router
  alias H.Provider.Fake
  alias H.Session.Supervisor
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
    runtime_sup = :"H.WsInt.RuntimeSup.#{id}"
    auth_server = :"H.WsInt.Auth.#{id}"
    auth_table = :"h_ws_int_auth_#{id}"
    fake = start_supervised!({Fake, script: script})

    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({WorkspaceLease, name: lease})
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
      runtime_sup: runtime_sup,
      auth_server: auth_server,
      auth_table: auth_table,
      token: Auth.owner_token(auth_table),
      fake: fake
    }
  end

  defp ws_cmd(req_id, cid, args) do
    %{
      "version" => 1,
      "request_id" => req_id,
      "conversation_id" => cid,
      "command" => "workspace",
      "args" => args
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

  describe "workspace command idempotency, multi-branch SSE sync, cold snapshot, and VM restart" do
    test "broadcasts workspace doc_ops to every conversation branch, deduplicates retries, and survives unload/restart" do
      env = start_stack([])
      sid = "ws-sync-#{env.id}"
      assert {:ok, _} = Daemon.create_session(%{"session_id" => sid, "cwd" => env.cwd}, env.opts)

      # Seed an entry and fork branch 2 so we have 2 conversations
      assert {:ok, %{status: "done"}} =
               Daemon.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "request_id" => "seed-user",
                   "conversation_id" => 1,
                   "command" => "submit",
                   "args" => %{"type" => "write", "kind" => "user", "content" => "hi"}
                 },
                 env.opts
               )

      assert {:ok, %{items: [first_entry]}} =
               Daemon.scan_entries(sid, "1", %{"order" => "asc"}, env.opts)

      assert {:ok, %{conversation_id: branch_cid_str}} =
               Daemon.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "request_id" => "fork-b2",
                   "conversation_id" => 1,
                   "command" => "fork",
                   "args" => %{"at_entry_id" => first_entry.id}
                 },
                 env.opts
               )

      # Subscribe separate processes to root branch 1 and forked branch 2
      parent = self()

      {sub1, ref1} =
        spawn_monitor(fn ->
          {:ok, {:snapshot, _seq, snap}} =
            Daemon.subscribe_conversation(sid, "1", self(), nil, env.opts)

          send(parent, {:snap, 1, JSON.decode!(snap)})

          receive do
            {:commit_frame, seq, bin} -> send(parent, {:commit, 1, seq, JSON.decode!(bin)})
          end
        end)

      {sub2, ref2} =
        spawn_monitor(fn ->
          {:ok, {:snapshot, _seq, snap}} =
            Daemon.subscribe_conversation(sid, branch_cid_str, self(), nil, env.opts)

          send(parent, {:snap, 2, JSON.decode!(snap)})

          receive do
            {:commit_frame, seq, bin} -> send(parent, {:commit, 2, seq, JSON.decode!(bin)})
          end
        end)

      assert_receive {:snap, 1, snap1}
      assert_receive {:snap, 2, snap2}
      assert snap1["docs"]["workspace"] == WorkspaceLayout.default()
      assert snap2["docs"]["workspace"] == WorkspaceLayout.default()

      # Apply a workspace command on branch 1
      open_cmd =
        ws_cmd("ws-open-1", 1, %{
          "action" => "open_pane",
          "kind" => "file_preview",
          "position" => "right",
          "params" => %{"path" => "README.md"}
        })

      assert {:ok, %{status: "done", request_id: "ws-open-1", seq: commit_seq}} =
               Daemon.execute_command(sid, open_cmd, env.opts)

      # Both branch 1 and branch 2 subscribers receive the workspace doc_ops commit frame!
      assert_receive {:commit, 1, ^commit_seq, frame1}
      assert_receive {:commit, 2, ^commit_seq, frame2}

      assert [["replace", ws_from_frame1]] = frame1["doc_ops"]["workspace"]
      assert [["replace", ws_from_frame2]] = frame2["doc_ops"]["workspace"]
      assert ws_from_frame1 == ws_from_frame2
      assert ws_from_frame1["active_pane_id"] == "preview"
      assert ws_from_frame1["panes"]["preview"]["params"]["path"] == "README.md"

      # Transcript reducer applies both snapshot and workspace commit cleanly
      {:ok, t0} = Transcript.apply_snapshot(Transcript.new(), snap1)
      assert t0.docs["workspace"] == WorkspaceLayout.default()
      {:ok, t1, _} = Transcript.apply_commit(t0, frame1)
      assert t1.docs["workspace"] == ws_from_frame1

      # Wait for subscribers to exit normally
      assert_receive {:DOWN, ^ref1, :process, ^sub1, :normal}
      assert_receive {:DOWN, ^ref2, :process, ^sub2, :normal}

      # Idempotent retry with same request_id + payload returns same receipt
      assert {:ok, %{status: "done", request_id: "ws-open-1", seq: ^commit_seq}} =
               Daemon.execute_command(sid, open_cmd, env.opts)

      # Conflicting payload with same request_id is rejected
      conflict_cmd =
        ws_cmd("ws-open-1", 1, %{"action" => "open_pane", "kind" => "sidebar"})

      assert {:error, {:conflict, _}} = Daemon.execute_command(sid, conflict_cmd, env.opts)

      # Apply preset via workspace command
      assert {:ok, %{status: "done"}} =
               Daemon.execute_command(
                 sid,
                 ws_cmd("ws-preset-1", 1, %{
                   "action" => "apply_preset",
                   "preset_id" => "review-workbench"
                 }),
                 env.opts
               )

      # Archive (unload from RAM) and verify ColdSession snapshot preserves workspace layout!
      assert {:ok, _} = Daemon.archive_session(sid, %{"archived" => true}, env.opts)
      assert Registry.lookup(env.registry, {:session, sid}) == []

      assert {:ok, {:snapshot, _cold_seq, cold_bin}} =
               Daemon.subscribe_conversation(sid, "1", self(), nil, env.opts)

      cold_snap = JSON.decode!(cold_bin)
      assert cold_snap["docs"]["workspace"]["preset_id"] == "review-workbench"

      assert Enum.sort(Map.keys(cold_snap["docs"]["workspace"]["panes"])) == [
               "chat",
               "files",
               "preview"
             ]

      # Session-specific preview path was preserved across preset application!
      assert cold_snap["docs"]["workspace"]["panes"]["preview"]["params"]["path"] == "README.md"

      # Unarchive + stop + restart coordinator -> persisted layout still intact
      assert {:ok, _} = Daemon.archive_session(sid, %{"archived" => false}, env.opts)
      assert :ok = Supervisor.stop_session(env.registry, env.runtime_sup, sid)

      assert {:ok, {:snapshot, _reopened_seq, reopened_bin}} =
               Daemon.subscribe_conversation(sid, "1", self(), nil, env.opts)

      reopened_snap = JSON.decode!(reopened_bin)
      assert reopened_snap["docs"]["workspace"]["preset_id"] == "review-workbench"

      assert reopened_snap["docs"]["workspace"]["panes"]["preview"]["params"]["path"] ==
               "README.md"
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

      assert {:ok, {:snapshot, _seq, snap_bin}} =
               Daemon.subscribe_conversation(sid, "1", self(), nil, env.opts)

      ws = JSON.decode!(snap_bin)["docs"]["workspace"]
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
