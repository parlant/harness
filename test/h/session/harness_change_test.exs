defmodule H.Session.HarnessChangeTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon, Storage, WorkspaceLease}
  alias H.Provider.Fake

  defmodule BrokenTools do
    @behaviour H.Harness

    def id, do: "broken_tools"
    def descriptor, do: %{id: id(), name: "Broken tools", description: "Test only"}
    def tools(_opts), do: raise("tool configuration failed")
    def bootstrap_agent(_env, _overrides, _opts), do: {:ok, %{"instructions" => "test"}}
  end

  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "h-harness-change-#{n}")
    data_dir = Path.join(root, "data")
    File.mkdir_p!(data_dir)
    on_exit(fn -> File.rm_rf!(root) end)

    registry = :"H.HarnessChange.Registry.#{n}"
    pubsub = :"H.HarnessChange.PubSub.#{n}"
    catalog = :"H.HarnessChange.Catalog.#{n}"
    table = :"h_harness_change_#{n}"
    lease = :"H.HarnessChange.Lease.#{n}"
    runtime_sup = :"H.HarnessChange.RuntimeSup.#{n}"

    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime_sup})
    fake = start_supervised!({Fake, script: []})

    opts = [
      data_dir: data_dir,
      registry: registry,
      pubsub: pubsub,
      catalog: catalog,
      catalog_table: table,
      workspace_lease: lease,
      runtime_sup: runtime_sup,
      provider: Fake,
      provider_config: %{server: fake},
      storage_mod: H.Storage.File,
      storage_opts: [sync: :none],
      default_model: "fake:coder"
    ]

    %{
      opts: opts,
      root: root,
      data_dir: data_dir,
      registry: registry,
      catalog: catalog,
      table: table
    }
  end

  test "changes an untouched root in place, updating tools, agent, catalog and durable store",
       ctx do
    sid = "harness-root"

    assert {:ok, %{session: %{harness_id: "coding"}}} =
             Daemon.create_session(%{session_id: sid, cwd: ctx.root}, ctx.opts)

    [{pid, _}] = Registry.lookup(ctx.registry, {:session, sid})
    original_seq = :sys.get_state(pid).seq

    assert {:ok, %{session: %{session_id: ^sid, harness_id: "code_mode"}}} =
             Daemon.change_session_harness(sid, "code_mode", ctx.opts)

    state = :sys.get_state(pid)
    assert state.harness_id == "code_mode"
    assert state.seq > original_seq
    assert Map.has_key?(state.tools, "code")
    assert "code" in state.docs[1]["agent"]["tools"]
    assert {:ok, %{harness_id: "code_mode"}} = Catalog.get_session(sid, ctx.table)

    assert {:ok, store} =
             H.Storage.File.open_read_only(dir: Path.join([ctx.data_dir, "sessions", sid]))

    assert {:ok, bootstrap, _} = Storage.read_bootstrap(store)
    assert bootstrap.session_meta.harness_id == "code_mode"

    assert "code" in H.Document.unwrap(bootstrap.docs[{:conversation, 1, "agent"}], "agent")[
             "tools"
           ]

    :ok = Storage.close(store)

    :ok = H.Session.Supervisor.stop_session(ctx.registry, ctx.opts[:runtime_sup], sid)
    assert {:ok, _} = Catalog.set_harness(ctx.catalog, sid, "coding")
    assert {:ok, %{harness_id: "coding"}} = Catalog.get_session(sid, ctx.table)

    assert {:ok, %{session: %{harness_id: "code_mode"}}} =
             Daemon.get_session_detail(sid, ctx.opts)

    [{reopened, _}] = Registry.lookup(ctx.registry, {:session, sid})
    assert :sys.get_state(reopened).harness_id == "code_mode"
    assert Map.has_key?(:sys.get_state(reopened).tools, "code")

    reopened_seq = :sys.get_state(reopened).seq

    assert {:ok, %{session: %{harness_id: "code_mode"}}} =
             Daemon.change_session_harness(sid, "code_mode", ctx.opts)

    assert :sys.get_state(reopened).seq == reopened_seq
  end

  test "an empty fork retains its origin and cannot change harness after reopen", ctx do
    assert {:ok, _} = Daemon.create_session(%{session_id: "source", cwd: ctx.root}, ctx.opts)

    assert {:ok, %{session: %{session_id: "empty-fork"}}} =
             Daemon.fork_session(
               "source",
               %{session_id: "empty-fork", cwd: ctx.root},
               ctx.opts
             )

    assert {:error, {:conflict, "session is not empty"}} =
             Daemon.change_session_harness("empty-fork", "code_mode", ctx.opts)

    :ok = H.Session.Supervisor.stop_session(ctx.registry, ctx.opts[:runtime_sup], "empty-fork")

    assert {:error, {:conflict, "session is not empty"}} =
             Daemon.change_session_harness("empty-fork", "code_mode", ctx.opts)
  end

  test "a failing target tool profile cannot commit a partial change", ctx do
    sid = "broken-target"
    opts = Keyword.put(ctx.opts, :harnesses, %{"broken_tools" => BrokenTools})
    assert {:ok, _} = Daemon.create_session(%{session_id: sid, cwd: ctx.root}, opts)

    [{pid, _}] = Registry.lookup(ctx.registry, {:session, sid})
    seq = :sys.get_state(pid).seq

    assert {:error, :harness_unavailable} =
             Daemon.change_session_harness(sid, "broken_tools", opts)

    assert Process.alive?(pid)
    assert :sys.get_state(pid).seq == seq
    assert :sys.get_state(pid).harness_id == "coding"
    assert {:ok, %{harness_id: "coding"}} = Catalog.get_session(sid, ctx.table)
  end

  test "rejects unknown, missing, submitted, archived and forked sessions", ctx do
    assert {:error, :not_found} =
             Daemon.change_session_harness("missing", "code_mode", ctx.opts)

    assert {:ok, _} = Daemon.create_session(%{session_id: "root", cwd: ctx.root}, ctx.opts)

    assert {:error, {:bad_request, _}} =
             Daemon.change_session_harness("root", "not-registered", ctx.opts)

    assert {:ok, _} =
             Daemon.execute_command(
               "root",
               %{
                 "version" => 1,
                 "request_id" => "written",
                 "conversation_id" => "1",
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "hello"}
               },
               ctx.opts
             )

    assert {:error, {:conflict, "session is not empty"}} =
             Daemon.change_session_harness("root", "code_mode", ctx.opts)

    assert {:ok, _} = Daemon.create_session(%{session_id: "archived", cwd: ctx.root}, ctx.opts)
    assert {:ok, _} = Catalog.set_archived(ctx.catalog, "archived", true)

    assert {:error, {:conflict, "session is archived"}} =
             Daemon.change_session_harness("archived", "code_mode", ctx.opts)

    assert {:ok, _} = Daemon.create_session(%{session_id: "quarantined", cwd: ctx.root}, ctx.opts)
    assert {:ok, _} = Catalog.quarantine(ctx.catalog, "quarantined", :test)
    assert {:error, _} = Daemon.change_session_harness("quarantined", "code_mode", ctx.opts)

    assert {:ok, _} =
             Daemon.create_session(
               %{session_id: "child", cwd: ctx.root, parent: %{session_id: "root"}},
               ctx.opts
             )

    assert {:error, {:conflict, "session is not empty"}} =
             Daemon.change_session_harness("child", "code_mode", ctx.opts)
  end
end
