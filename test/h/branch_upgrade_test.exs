defmodule H.BranchUpgradeTest do
  use ExUnit.Case, async: false

  alias H.Daemon
  alias H.Daemon.Instance
  alias H.Provider.Fake

  @moduletag :tmp_dir
  @fixtures Path.expand("../fixtures/branch_upgrade", __DIR__)
  @sid "legacy-fork"

  setup %{tmp_dir: dir, release: release} do
    data = Path.join(dir, "data")
    cwd = Path.join(dir, "work")
    File.mkdir!(cwd)
    File.cp_r!(Path.join(@fixtures, release), data)

    catalog_path = Path.join(data, "catalog/sessions.json")
    %{"sessions" => [legacy]} = catalog_path |> File.read!() |> JSON.decode!()
    refute Map.has_key?(legacy, "branches")

    # Point the copied catalog at a disposable workspace. Leave the released
    # snapshot and WAL bytes untouched, including their recorded path.
    legacy = Map.put(legacy, "cwd", cwd)
    File.write!(catalog_path, JSON.encode!(%{"version" => 1, "sessions" => [legacy]}))

    session_dir = Path.join([data, "sessions", @sid])

    fake = start_supervised!({Fake, script: []})

    instance_opts = [
      data_dir: data,
      stop_dir: cwd,
      provider: Fake,
      provider_config: %{server: fake, on_unscripted: :error},
      default_model: "fake:coder",
      no_extensions: true
    ]

    %{
      instance_opts: instance_opts,
      catalog_path: catalog_path,
      legacy: legacy,
      session_dir: session_dir,
      files: session_files(session_dir),
      fake: fake
    }
  end

  @tag release: "v0.5.3"
  test "boot backfills a native archive from the old snapshot and WAL without opening a runtime",
       ctx do
    opts = boot(ctx.instance_opts)
    updated_at = ctx.legacy["updated_at"]

    assert [
             %{
               session_id: @sid,
               status: "ok",
               archived: true,
               loaded: false,
               tags: ["legacy"],
               updated_at: ^updated_at,
               resume_conversation_id: "4",
               branches: [
                 %{id: "4", attention: "archived", activity_label: nil, needs_attention: false},
                 %{id: "1", attention: "archived", activity_label: nil, needs_attention: false}
               ]
             }
           ] = Daemon.list_sessions(opts)

    assert {:ok, %{session: %{resume_conversation_id: "4"}, conversations: [_, fork]}} =
             Daemon.get_session_detail(@sid, opts)

    assert %{id: "4", parent: %{conversation_id: "1", at: "2"}} = fork
    assert history("1", opts) == [{"2", "1", "Shared note"}]
    assert history("4", opts) == [{"2", "1", "Shared note"}, {"6", "4", "Fork-only note"}]

    assert_cold_and_unchanged(ctx, opts)
  end

  @tag release: "v0.6.0"
  test "boot preserves dismissed triage, persists the backfill once, and can continue old history",
       ctx do
    opts = boot(ctx.instance_opts)
    updated_at = ctx.legacy["updated_at"]

    assert [
             %{
               session_id: @sid,
               root_conversation_id: "1",
               resume_conversation_id: "4",
               archived: false,
               loaded: false,
               active: false,
               attention: "error",
               needs_attention: false,
               updated_at: ^updated_at,
               branches: [
                 %{
                   id: "4",
                   attention: "error",
                   activity_label: "bad_request",
                   needs_attention: false
                 },
                 %{id: "1", attention: "idle", activity_label: nil, needs_attention: false}
               ]
             } = summary
           ] = Daemon.list_sessions(opts)

    assert_cold_and_unchanged(ctx, opts)

    # Replace the whole supervision tree using the same store. An already
    # indexed catalog must not be rewritten on the next boot.
    catalog_bytes = File.read!(ctx.catalog_path)
    catalog_inode = File.stat!(ctx.catalog_path).inode
    stop_supervised!(Instance)
    opts = boot(ctx.instance_opts)
    assert [^summary] = Daemon.list_sessions(opts)
    assert File.read!(ctx.catalog_path) == catalog_bytes
    assert File.stat!(ctx.catalog_path).inode == catalog_inode
    assert_cold_and_unchanged(ctx, opts)

    assert {:ok, %{status: "done"}} =
             Daemon.execute_command(
               @sid,
               %{
                 version: 1,
                 request_id: "new-note",
                 conversation_id: "1",
                 command: "submit",
                 args: %{type: "write", content: "Written after upgrade"}
               },
               opts
             )

    assert [%{resume_conversation_id: "1"}] = Daemon.list_sessions(opts)
    assert [{"2", "1", "Shared note"}, {id, "1", "Written after upgrade"}] = history("1", opts)
    assert String.to_integer(id) > 8

    assert history("4", opts) == [
             {"2", "1", "Shared note"},
             {"6", "4", "Fork-only note"},
             {"8", "4", "Failed prompt"}
           ]

    assert Fake.requests(ctx.fake) == []
  end

  @tag release: "v0.6.0"
  test "opening an old session before background backfill also preserves its dismissal", ctx do
    # Start just the session dependencies, without running Boot's read-only
    # pass, to exercise attach-time indexing independently.
    start_supervised!({Registry, keys: :unique, name: H.Registry})
    start_supervised!({Registry, keys: :duplicate, name: H.PubSub}, id: :attach_pubsub)

    start_supervised!({H.Catalog, data_dir: ctx.instance_opts[:data_dir]})
    start_supervised!({H.WorkspaceLease, name: H.WorkspaceLease})

    start_supervised!(
      {DynamicSupervisor, strategy: :one_for_one, name: H.Session.RuntimeSupervisor}
    )

    assert {:ok, %{session: %{loaded: true, resume_conversation_id: "4", branches: [fork, _]}}} =
             Daemon.get_session_detail(@sid, ctx.instance_opts)

    assert %{id: "4", attention: "error", needs_attention: false} = fork
    assert Fake.requests(ctx.fake) == []
  end

  defp boot(instance_opts) do
    start_supervised!({Instance, instance_opts})
    await_backfill()
    Daemon.instance_options()
  end

  defp await_backfill do
    case :sys.get_state(H.Daemon.Boot).recovery_pid do
      pid when is_pid(pid) ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 3_000
        _ = :sys.get_state(H.Daemon.Boot)
        :ok

      nil ->
        :ok
    end
  end

  defp history(cid, opts) do
    assert {:ok, %{items: items}} = Daemon.scan_entries(@sid, cid, %{order: "asc"}, opts)

    Enum.map(items, fn %{id: id, conversation_id: cid, data: %{"content" => [%{"text" => text}]}} ->
      {id, cid, text}
    end)
  end

  defp assert_cold_and_unchanged(ctx, opts) do
    assert DynamicSupervisor.which_children(opts[:runtime_sup]) == []
    assert Fake.requests(ctx.fake) == []
    assert session_files(ctx.session_dir) == ctx.files
  end

  defp session_files(dir) do
    Map.new(Path.wildcard(Path.join(dir, "*")), &{&1, File.read!(&1)})
  end
end
