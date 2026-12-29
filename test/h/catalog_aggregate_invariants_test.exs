defmodule H.CatalogAggregateInvariantsTest do
  use ExUnit.Case, async: true

  alias H.Catalog
  alias H.Catalog.Wire

  setup do
    id = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "h-aggregate-invariants-#{id}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    server = :"h_aggregate_invariants_server_#{id}"
    table = :"h_aggregate_invariants_table_#{id}"
    start_supervised!({Catalog, data_dir: dir, name: server, table: table})
    {:ok, _} = Catalog.put_session(server, %{session_id: "invariants", cwd: dir})
    %{server: server, table: table, dir: dir}
  end

  test "archived tip is reopened by new runtime work, but not by an idle report", ctx do
    root = row(1, "idle")
    fork = row(2, "error")
    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{branches: [fork, root]})
    {:ok, _} = Catalog.set_branch_triage(ctx.server, "invariants", 2, %{archived: true})
    assert %{attention: "idle", active: false, needs_attention: true} = wire(ctx)

    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{branches: [fork, root]})
    assert %{archived: true, needs_attention: false} = branch(ctx, 2)

    working = %{fork | attention: "running", activity_label: "new work"}

    {:ok, _} =
      Catalog.report_runtime(ctx.server, "invariants", %{
        branches: [working, root],
        active: true,
        attention: "running"
      })

    assert %{archived: false, attention: "running", needs_attention: false} = branch(ctx, 2)
    assert %{active: true, attention: "running", activity_label: "new work"} = wire(ctx)
  end

  test "runtime active is session work ownership, not a count of visible tip statuses", ctx do
    root = row(1, "idle")
    fork = row(2, "idle")
    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{branches: [fork, root]})
    {:ok, _} = Catalog.set_branch_triage(ctx.server, "invariants", 1, %{archived: true})
    {:ok, _} = Catalog.set_branch_triage(ctx.server, "invariants", 2, %{archived: true})

    # The coordinator can own work not represented by a visible tip. Never
    # make a live session invisible to the boot recovery pass.
    {:ok, _} =
      Catalog.report_runtime(ctx.server, "invariants", %{
        branches: [fork, root],
        active: true,
        attention: "running"
      })

    assert %{active: true, attention: "idle", needs_attention: false} = wire(ctx)
    assert {:ok, %{active: true}} = Catalog.get_session("invariants", ctx.table)

    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{active: false})
    assert %{active: false, attention: "idle"} = wire(ctx)
  end

  test "wake deadline survives tip ranking and catalog edits", ctx do
    root = row(1, "running")
    retry = row(2, "retrying")
    deadline = System.system_time(:millisecond) + 60_000

    {:ok, _} =
      Catalog.report_runtime(ctx.server, "invariants", %{
        branches: [retry, root],
        attention: "running",
        active: true,
        next_wake_at: deadline
      })

    assert %{attention: "running", next_wake_at: ^deadline, active: true} = wire(ctx)
    {:ok, _} = Catalog.set_branch_triage(ctx.server, "invariants", 1, %{title: "Main"})
    assert %{next_wake_at: ^deadline} = wire(ctx)

    # No visible retry does not prove that the coordinator has no sleeping
    # task. Only the runtime can clear its persisted deadline.
    {:ok, _} =
      Catalog.report_runtime(ctx.server, "invariants", %{
        branches: [row(2, "idle"), root],
        next_wake_at: deadline
      })

    assert %{next_wake_at: ^deadline} = wire(ctx)
    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{next_wake_at: nil})
    assert %{next_wake_at: nil} = wire(ctx)
  end

  test "empty, initial and root-only index retain legacy triage and naming", ctx do
    assert {:ok, %{branches: []}} = Catalog.get_session("invariants", ctx.table)
    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{attention: "error"})
    {:ok, _} = Catalog.set_triage(ctx.server, "invariants", %{needs_attention: false})
    {:ok, _} = Catalog.set_branch_triage(ctx.server, "invariants", 1, %{title: "Main"})
    {:ok, _} = Catalog.report_runtime(ctx.server, "invariants", %{branches: []})

    assert %{attention: "error", needs_attention: false} = wire(ctx)
    assert %{title: "Main", needs_attention: false} = branch(ctx, 1)

    {:ok, _} =
      Catalog.report_runtime(ctx.server, "invariants", %{
        branches: [row(2, "idle"), row(1, "error")]
      })

    assert %{title: "Main", needs_attention: false} = branch(ctx, 1)
  end

  defp row(id, attention) do
    %{id: id, attention: attention, activity_label: nil, needs_attention: false}
  end

  defp branch(ctx, id) do
    {:ok, entry} = Catalog.get_session("invariants", ctx.table)
    Enum.find(entry.branches, &(&1.id == id))
  end

  defp wire(ctx) do
    {:ok, entry} = Catalog.get_session("invariants", ctx.table)
    Wire.wire_session(entry, loaded_ids: MapSet.new(), cwd_cache: %{{"host", ctx.dir} => true})
  end
end
