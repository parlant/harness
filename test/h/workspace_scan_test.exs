Code.require_file("../../fixtures/workspace_scan_gate.exs", __DIR__)

defmodule H.WorkspaceScanTest do
  use ExUnit.Case, async: false

  alias H.{Catalog, Daemon}
  alias H.Daemon.WorkspaceScan
  alias H.Test.WorkspaceScanGate

  setup do
    root = Path.join(System.tmp_dir!(), "h-workspace-scan-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf!(root) end)

    table = :workspace_scan_test_catalog
    start_supervised!({Catalog, data_dir: root, name: __MODULE__.Catalog, table: table})
    scanner = start_supervised!({WorkspaceScan, name: __MODULE__.Pool, max_workers: 2})
    start_supervised!({Scandir.Reaper, []})
    opts = [default_cwd: workspace, catalog_table: table, workspace_scan: scanner]
    %{root: workspace, opts: opts, scanner: scanner}
  end

  describe "stream_workspace/3" do
    test "streams all directory batches, then marker updates, without including regular files",
         ctx do
      dirs = for i <- 1..180, do: "project-#{i}"
      Enum.each(dirs, &File.mkdir!(Path.join(ctx.root, &1)))
      File.write!(Path.join(ctx.root, "README.md"), "skip me")
      File.mkdir!(Path.join(ctx.root, ".hidden"))
      selected = Path.join(ctx.root, "project-1")
      File.mkdir!(Path.join(selected, ".git"))
      File.ln_s!(selected, Path.join(ctx.root, "directory-link"))

      for {id, path, active} <- [
            {"direct", selected, true},
            {"nested", selected <> "/sub", false}
          ] do
        assert {:ok, _} =
                 Catalog.put_session(__MODULE__.Catalog, %{
                   session_id: id,
                   cwd: path,
                   active: active
                 })
      end

      frames = collect(%{}, ctx.opts)
      assert [%{type: "opened", path: path} | rest] = frames
      assert path == ctx.root
      assert List.last(rest) == %{type: "done", partial: false}
      batches = for %{type: "directories", directories: batch} <- rest, do: batch
      assert length(batches) >= 3
      assert Enum.all?(batches, &(length(&1) <= 64))

      first = Enum.find(List.flatten(batches), &(&1.name == "project-1"))
      assert first.markers == []
      assert first.direct_session_count == 1
      assert first.subtree_session_count == 2
      assert first.active_session_count == 1

      rows = Map.new(List.flatten(batches), &{&1.name, &1})
      assert Enum.sort(Map.keys(rows)) == Enum.sort(["directory-link" | dirs])
      assert rows["project-1"].markers == [".git"]
      assert rows["directory-link"].type == "symlink"
    end

    test "does not publish a pending directory; sibling work proceeds; disconnect keeps the slot until actual completion",
         ctx do
      if :erlang.system_info(:dirty_io_schedulers) >= 3 do
        parent = self()
        gated = Path.join(ctx.root, "gated")
        other = Path.join(ctx.root, "other")
        File.mkdir_p!(Path.join(gated, "inside"))
        File.mkdir_p!(Path.join(other, "sibling"))
        File.write!(Path.join(ctx.root, "unrelated"), "responsive")

        opts =
          Keyword.put(
            ctx.opts,
            :workspace_scanner,
            WorkspaceScanGate.scanner(parent, gated, :open)
          )

        consumer = start_consumer(gated, opts)
        assert_receive {:scan_gate, :open, worker}
        refute_receive {^consumer, %{type: "opened"}}
        assert {:ok, "responsive"} = File.read(Path.join(ctx.root, "unrelated"))

        assert [%{type: "opened"}, %{directories: [%{name: "sibling"}]}, %{type: "done"}] =
                 collect(%{"path" => other}, opts)

        send(worker, :release_scan)
        assert_receive {^consumer, %{type: "opened", path: ^gated}}
        assert_receive {^consumer, %{directories: [%{name: "inside"}]}}
        assert_receive {:scan_closed, ^worker}
        assert_receive {^consumer, %{type: "done", partial: false}}
      else
        flunk("this fixture requires at least three dirty I/O schedulers")
      end
    end

    test "does not release abandoned work until its blocked operation actually returns", ctx do
      parent = self()
      gated = Path.join(ctx.root, "gated")
      File.mkdir!(gated)

      pool =
        start_supervised!(
          Supervisor.child_spec({WorkspaceScan, name: __MODULE__.One, max_workers: 1}, id: :one)
        )

      opts =
        Keyword.merge(ctx.opts,
          workspace_scan: pool,
          workspace_scanner: WorkspaceScanGate.scanner(parent, gated, :open)
        )

      consumer = start_consumer(gated, opts)
      assert_receive {:scan_gate, :open, worker}
      worker_mon = Process.monitor(worker)
      Process.exit(consumer, :kill)
      assert [%{type: "error", code: "busy"}] = collect(%{}, opts)
      assert Process.alive?(worker)
      send(worker, :release_scan)
      assert_receive {:scan_closed, ^worker}
      assert_receive {:DOWN, ^worker_mon, :process, ^worker, :normal}
      refute_receive {^consumer, %{type: "opened"}}
    end

    test "publishes a first batch while a subsequent directory read is blocked", ctx do
      Enum.each(1..80, &File.mkdir!(Path.join(ctx.root, "project-#{&1}")))

      opts =
        Keyword.put(
          ctx.opts,
          :workspace_scanner,
          WorkspaceScanGate.scanner(self(), ctx.root, :next)
        )

      consumer = start_consumer(ctx.root, opts)

      assert_receive {^consumer, %{type: "opened"}}
      assert_receive {^consumer, %{type: "directories", directories: dirs}}
      assert length(dirs) in 1..64
      assert_receive {:scan_gate, :next, worker}
      refute_receive {^consumer, %{type: "done"}}
      send(worker, :release_scan)
      assert_receive {^consumer, %{type: "directories", directories: rest}}
      assert length(dirs) + length(rest) == 80
      assert_receive {^consumer, %{type: "done", partial: false}}
    end

    test "distinguishes missing paths and access denial", ctx do
      assert [%{type: "error", code: "not_found"}] = collect(%{"path" => "missing"}, ctx.opts)

      opts = Keyword.put(ctx.opts, :workspace_scanner, %{open: fn _ -> {:error, :eacces} end})
      assert [%{type: "error", code: "eacces"}] = collect(%{}, opts)
    end
  end

  defp collect(query, opts) do
    ref = make_ref()

    assert :ok =
             Daemon.stream_workspace(
               query,
               fn frame ->
                 send(self(), {ref, frame})
                 :ok
               end,
               opts
             )

    collect_frames(ref, [])
  end

  defp collect_frames(ref, frames) do
    receive do
      {^ref, frame} -> collect_frames(ref, [frame | frames])
    after
      0 -> Enum.reverse(frames)
    end
  end

  defp start_consumer(path, opts) do
    parent = self()

    spawn(fn ->
      Daemon.stream_workspace(
        %{"path" => path},
        fn frame ->
          send(parent, {self(), frame})
          :ok
        end,
        opts
      )
    end)
  end
end
