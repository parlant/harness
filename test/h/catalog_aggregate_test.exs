defmodule H.CatalogAggregateTest do
  use ExUnit.Case, async: true

  alias H.Catalog
  alias H.Catalog.Wire

  test "tip precedence, independent attention, catalog edits, no-op reports and restart" do
    id = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "h-aggregate-#{id}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    server = :"h_aggregate_server_#{id}"
    table = :"h_aggregate_table_#{id}"
    pubsub = :"h_aggregate_pubsub_#{id}"
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: dir, name: server, table: table, pubsub: pubsub})
    Registry.register(pubsub, :catalog, nil)

    {:ok, _} = Catalog.put_session(server, %{session_id: "aggregate", cwd: dir})
    assert_receive {:catalog_frame, _, _}
    root = %{id: 1, attention: "error", activity_label: "root failed"}
    fork = %{id: 2, attention: "running", activity_label: "working"}

    {:ok, _} =
      Catalog.report_runtime(server, "aggregate", %{
        branches: [fork, root],
        attention: "running",
        active: true
      })

    assert_receive {:catalog_frame, _, _}

    assert %{attention: "running", active: true, needs_attention: true, activity_label: "working"} =
             wire(table)

    {:ok, _} = Catalog.set_branch_triage(server, "aggregate", 1, %{archived: true})
    assert_receive {:catalog_frame, _, _}
    assert %{attention: "running", needs_attention: false} = wire(table)

    # A session-only error must not leak into indexed multi-branch summaries.
    {:ok, _} =
      Catalog.report_runtime(server, "aggregate", %{
        attention: "error",
        active: false,
        needs_attention: true
      })

    assert %{attention: "running", needs_attention: false, active: true} = wire(table)
    refute_receive {:catalog_frame, _, _}, 50

    seq = Catalog.snapshot(server).seq

    {:ok, _} =
      Catalog.report_runtime(server, "aggregate", %{
        attention: "error",
        active: false,
        needs_attention: true
      })

    assert Catalog.snapshot(server).seq == seq
    refute_receive {:catalog_frame, _, _}, 50

    {:ok, _} =
      Catalog.report_runtime(server, "aggregate", %{
        branches: [%{fork | attention: "retrying"}, root],
        attention: "retrying"
      })

    assert %{attention: "retrying", active: true, needs_attention: false} = wire(table)
    assert_receive {:catalog_frame, _, _}

    {:ok, _} =
      Catalog.report_runtime(server, "aggregate", %{
        branches: [%{fork | attention: "idle", activity_label: nil}, root],
        attention: "idle",
        active: false
      })

    assert %{attention: "idle", active: false, needs_attention: true, activity_label: nil} =
             wire(table)

    assert_receive {:catalog_frame, _, _}

    {:ok, _} = Catalog.set_branch_triage(server, "aggregate", 2, %{needs_attention: false})
    assert %{attention: "idle", active: false, needs_attention: false} = wire(table)
    assert_receive {:catalog_frame, _, _}

    {:ok, _} = Catalog.set_branch_triage(server, "aggregate", 1, %{needs_attention: true})
    assert %{attention: "error", active: false, needs_attention: true} = wire(table)
    assert_receive {:catalog_frame, _, _}

    {:ok, _} = Catalog.report_runtime(server, "aggregate", %{branches: [fork, root]})
    assert %{attention: "running", active: true, needs_attention: true} = wire(table)
    assert_receive {:catalog_frame, _, _}

    stop_supervised!(Catalog)
    restarted = :"h_aggregate_restarted_#{id}"
    reloaded = :"h_aggregate_reloaded_#{id}"
    start_supervised!({Catalog, data_dir: dir, name: restarted, table: reloaded, pubsub: pubsub})
    assert %{attention: "running", active: true, needs_attention: true} = wire(reloaded)
    {:ok, _} = Catalog.set_triage(restarted, "aggregate", %{needs_attention: false})
    assert %{needs_attention: false} = wire(reloaded)
    {:ok, _} = Catalog.set_archived(restarted, "aggregate", true)
    assert %{attention: "archived", active: false, needs_attention: false} = wire(reloaded)
  end

  test "root-only and legacy rows retain session triage until branch tips are indexed" do
    id = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "h-aggregate-legacy-#{id}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    server = :"h_aggregate_legacy_server_#{id}"
    table = :"h_aggregate_legacy_table_#{id}"
    start_supervised!({Catalog, data_dir: dir, name: server, table: table})
    {:ok, _} = Catalog.put_session(server, %{session_id: "root", cwd: dir})
    {:ok, _} = Catalog.report_runtime(server, "root", %{attention: "error", active: false})
    assert %{attention: "error", needs_attention: true} = wire(table, "root")
    {:ok, _} = Catalog.set_triage(server, "root", %{needs_attention: false})
    {:ok, _} = Catalog.report_runtime(server, "root", %{branches: []})
    assert %{attention: "error", needs_attention: false} = wire(table, "root")
  end

  defp wire(table, sid \\ "aggregate") do
    {:ok, entry} = Catalog.get_session(sid, table)
    Wire.wire_session(entry, loaded_ids: MapSet.new(), cwd_cache: %{{"host", entry.cwd} => true})
  end
end
