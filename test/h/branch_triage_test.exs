defmodule H.BranchTriageTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon}

  setup do
    id = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "h-branch-triage-#{id}")
    table = :"h_branch_triage_#{id}"
    catalog = :"H.BranchTriage.Catalog.#{id}"
    pubsub = :"H.BranchTriage.PubSub.#{id}"
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Catalog, data_dir: dir, name: catalog, table: table, pubsub: pubsub})
    on_exit(fn -> File.rm_rf(dir) end)

    %{
      dir: dir,
      catalog: catalog,
      table: table,
      pubsub: pubsub,
      opts: [catalog: catalog, catalog_table: table, pubsub: pubsub]
    }
  end

  test "name, archive, and read affect only selected branch and survive runtime reports and restart",
       ctx do
    %{catalog: catalog, table: table, opts: opts} = ctx
    {:ok, _} = Catalog.put_session(catalog, %{session_id: "branches", cwd: ctx.dir})

    {:ok, _} =
      Catalog.report_runtime(catalog, "branches", %{branches: rows(), needs_attention: true})

    Registry.register(ctx.pubsub, :catalog, nil)

    assert {:ok, %{session: session}} =
             Daemon.triage_branch(
               "branches",
               "3",
               %{"title" => "  Feature  ", "needs_attention" => false},
               opts
             )

    assert [
             %{id: "3", title: "Feature", needs_attention: false},
             %{id: "1", needs_attention: true}
           ] = session.branches

    assert_receive {:catalog_frame, _, _}

    assert {:ok, %{session: archived}} =
             Daemon.triage_branch("branches", "3", %{"archived" => true}, opts)

    assert archived.resume_conversation_id == "1"
    assert hd(archived.branches).attention == "archived"
    assert hd(archived.branches).archived
    assert archived.branches |> List.last() |> Map.fetch!(:needs_attention)

    assert {:ok, _} = Catalog.report_runtime(catalog, "branches", %{branches: rows()})

    assert {:ok, %{session: %{branches: [%{title: "Feature", archived: true}, _]}}} =
             Daemon.triage_branch("branches", "3", %{"title" => "Feature"}, opts)

    # Mark as read does not archive the sibling; explicit attention reopens an archive.
    assert {:ok, %{session: %{branches: [_, %{needs_attention: false}]}}} =
             Daemon.triage_branch("branches", "1", %{"needs_attention" => false}, opts)

    assert {:ok, %{session: %{branches: [%{archived: false, needs_attention: true}, _]}}} =
             Daemon.triage_branch("branches", "3", %{"needs_attention" => true}, opts)

    assert {:ok, _} = Catalog.set_branch_triage(catalog, "branches", 1, %{archived: true})
    assert {:ok, _} = Catalog.set_branch_triage(catalog, "branches", 3, %{archived: true})
    assert {:ok, _} = Catalog.set_archived(catalog, "branches", true)

    assert {:error, {:conflict, "session is archived"}} =
             Daemon.triage_branch("branches", "3", %{title: "No"}, opts)

    assert {:ok, %{session: restored}} =
             Daemon.triage_branch("branches", "3", %{archived: false}, opts)

    assert restored.archived == false
    assert Enum.find(restored.branches, &(&1.id == "3")).archived == false
    assert Enum.find(restored.branches, &(&1.id == "1")).archived == true
    assert [] == Registry.lookup(ctx.pubsub, {:session, "branches"})

    assert {:ok, _} = Catalog.set_archived(catalog, "branches", false)

    stop_supervised!(Catalog)
    new_table = :"#{table}_reload"
    new_catalog = :"#{catalog}.Reload"

    start_supervised!(
      {Catalog, data_dir: ctx.dir, name: new_catalog, table: new_table, pubsub: nil}
    )

    assert {:ok, %{branches: [%{title: "Feature", archived: false, needs_attention: false}, _]}} =
             Catalog.get_session("branches", new_table)
  end

  test "validates branch ID, fields and busy archive without changing catalog", ctx do
    {:ok, _} = Catalog.put_session(ctx.catalog, %{session_id: "branches", cwd: ctx.dir})
    assert {:error, {:bad_request, _}} = Daemon.triage_branch("branches", "bad", %{}, ctx.opts)
    assert {:error, :not_found} = Daemon.triage_branch("branches", "2", %{title: "x"}, ctx.opts)
    assert {:error, {:bad_request, _}} = Daemon.triage_branch("branches", "1", %{}, ctx.opts)

    assert {:error, {:bad_request, _}} =
             Daemon.triage_branch("branches", "1", %{title: <<0>>}, ctx.opts)

    assert {:ok, _} = Catalog.report_runtime(ctx.catalog, "branches", %{branches: rows()})

    assert {:ok, _} =
             Catalog.report_runtime(ctx.catalog, "branches", %{
               branches: [
                 %{id: 3, attention: "running", activity_label: nil, needs_attention: false},
                 List.last(rows())
               ]
             })

    assert {:error, {:conflict, "branch is busy"}} =
             Daemon.triage_branch("branches", "3", %{archived: true}, ctx.opts)

    assert {:ok, %{session: %{branches: [%{archived: false}, _]}}} =
             Daemon.triage_branch("branches", "3", %{needs_attention: false}, ctx.opts)
  end

  test "root-only branch can be named before forking", ctx do
    {:ok, _} = Catalog.put_session(ctx.catalog, %{session_id: "root", cwd: ctx.dir})

    assert {:ok, %{session: %{branches: [%{id: "1", title: "Main"}]}}} =
             Daemon.triage_branch("root", "1", %{title: "Main"}, ctx.opts)

    assert {:ok, _} = Catalog.report_runtime(ctx.catalog, "root", %{branches: []})
    assert {:ok, %{branches: [%{title: "Main"}]}} = Catalog.get_session("root", ctx.table)
    assert {:ok, _} = Catalog.report_runtime(ctx.catalog, "root", %{branches: rows()})
    assert {:ok, %{branches: [_, %{title: "Main"}]}} = Catalog.get_session("root", ctx.table)
  end

  defp rows do
    [
      %{id: 3, attention: "idle", activity_label: nil, needs_attention: false},
      %{id: 1, attention: "error", activity_label: nil, needs_attention: true}
    ]
  end
end
