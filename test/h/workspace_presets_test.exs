defmodule H.WorkspacePresetsTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon, Workbench, WorkspaceLayout, WorkspacePresets}
  alias H.Provider.Fake

  setup do
    base = if File.dir?("/private/tmp"), do: "/private/tmp", else: System.tmp_dir!()
    id = System.unique_integer([:positive, :monotonic])
    root = Path.join(base, "h-ws-presets-#{id}")
    data_dir = Path.join(root, "data")
    cwd = Path.join(root, "work")
    File.mkdir_p!(data_dir)
    File.mkdir_p!(cwd)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root, data_dir: data_dir, cwd: cwd, id: id}
  end

  describe "built-in presets and memory-only mode" do
    test "always exposes the 4 built-in presets even when data_dir is nil" do
      assert {:ok, %{default_preset_id: "default", presets: presets}} =
               WorkspacePresets.list_presets(data_dir: nil)

      ids = Enum.map(presets, & &1["id"])
      assert ids == ["default", "focused-chat", "chat-and-files", "review-workbench"]
      assert Enum.all?(presets, &(&1["builtin"] == true))

      for preset <- presets do
        assert {:ok, validated} = WorkspaceLayout.validate(preset["layout"])
        assert validated == preset["layout"]
        assert {:ok, ^preset} = WorkspacePresets.get_preset(preset["id"], data_dir: nil)
      end

      assert WorkspacePresets.initial_layout(data_dir: nil) == WorkspaceLayout.default()

      assert {:error, :storage_unavailable} =
               WorkspacePresets.save_preset(
                 %{name: "Custom", layout: WorkspaceLayout.default()},
                 data_dir: nil
               )

      assert {:error, :storage_unavailable} =
               WorkspacePresets.delete_preset("custom", data_dir: nil)

      assert {:error, :storage_unavailable} =
               WorkspacePresets.set_default_preset("chat-and-files", data_dir: nil)
    end
  end

  describe "persistent user presets" do
    test "saves, updates, sets default, deletes, and refuses overwriting or deleting built-ins",
         %{data_dir: data_dir} do
      opts = [data_dir: data_dir]

      {:ok, custom_layout} =
        WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), %{
          "action" => "open_pane",
          "kind" => "sidebar",
          "position" => "left",
          "ratio" => 0.3
        })

      # Conflict on built-in preset IDs
      assert {:error, {:conflict, "cannot overwrite built-in preset"}} =
               WorkspacePresets.save_preset(
                 %{"id" => "default", "name" => "Hijack", "layout" => custom_layout},
                 opts
               )

      assert {:error, {:conflict, "cannot delete built-in preset"}} =
               WorkspacePresets.delete_preset("review-workbench", opts)

      # Save with slugified ID from name and set_default: true
      assert {:ok, %{preset: saved, default_preset_id: "deep-focus-grid"}} =
               WorkspacePresets.save_preset(
                 %{
                   "name" => "Deep Focus Grid",
                   "layout" => custom_layout,
                   "set_default" => true
                 },
                 opts
               )

      assert saved["id"] == "deep-focus-grid"
      assert saved["builtin"] == false
      assert saved["layout"]["preset_id"] == "deep-focus-grid"
      assert File.regular?(Path.join(data_dir, "workspace_presets.json"))

      assert {:ok, %{default_preset_id: "deep-focus-grid", presets: presets}} =
               WorkspacePresets.list_presets(opts)

      assert Enum.any?(presets, &(&1["id"] == "deep-focus-grid"))
      assert WorkspacePresets.initial_layout(opts)["preset_id"] == "deep-focus-grid"
      assert WorkspacePresets.initial_layout(opts)["root"]["ratio"] == 0.3

      # Switch default to built-in
      assert {:ok, %{default_preset_id: "review-workbench"}} =
               WorkspacePresets.set_default_preset("review-workbench", opts)

      assert WorkspacePresets.initial_layout(opts)["preset_id"] == "review-workbench"

      # Set default back to user preset, then delete -> falls back to default
      assert {:ok, %{default_preset_id: "deep-focus-grid"}} =
               WorkspacePresets.set_default_preset("deep-focus-grid", opts)

      assert {:ok, %{deleted_id: "deep-focus-grid", default_preset_id: "default"}} =
               WorkspacePresets.delete_preset("deep-focus-grid", opts)

      assert {:error, :not_found} = WorkspacePresets.get_preset("deep-focus-grid", opts)
      assert WorkspacePresets.initial_layout(opts) == WorkspaceLayout.default()
    end

    test "preserves multi-tab groups and inbox scope params when saving and loading user presets",
         %{data_dir: data_dir} do
      opts = [data_dir: data_dir]

      {:ok, ws1} =
        WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), %{
          "action" => "open_pane",
          "kind" => "conversations",
          "position" => "left",
          "ratio" => 0.25
        })

      {:ok, ws2} =
        WorkspaceLayout.apply_action(ws1, %{
          "action" => "open_pane",
          "kind" => "inbox",
          "position" => "tab",
          "relative_to" => "conversations",
          "params" => %{"scope" => "folder", "mode" => "active", "ephemeral" => "drop"}
        })

      assert {:ok, %{preset: saved}} =
               WorkspacePresets.save_preset(
                 %{"name" => "Tabbed Sidebar", "layout" => ws2},
                 opts
               )

      assert saved["layout"]["root"]["first"]["tabs"] == ["conversations", "inbox"]

      assert saved["layout"]["panes"]["inbox"]["params"] == %{
               "scope" => "folder",
               "mode" => "active"
             }

      assert {:ok, fetched} = WorkspacePresets.get_preset("tabbed-sidebar", opts)
      assert fetched["layout"] == saved["layout"]
    end

    test "fresh unpersisted workbench binds sessions using the configured default preset and session snapshots omit workspace docs",
         %{
           data_dir: data_dir,
           cwd: cwd,
           id: id
         } do
      registry = :"H.WsPreset.Registry.#{id}"
      pubsub = :"H.WsPreset.PubSub.#{id}"
      catalog = :"H.WsPreset.Catalog.#{id}"
      table = :"h_ws_preset_catalog_#{id}"
      lease = :"H.WsPreset.Lease.#{id}"
      workbench = :"H.WsPreset.Workbench.#{id}"
      runtime_sup = :"H.WsPreset.RuntimeSup.#{id}"
      fake = start_supervised!({Fake, script: []})

      start_supervised!({Registry, keys: :unique, name: registry})
      start_supervised!({Registry, keys: :duplicate, name: pubsub})
      start_supervised!({Catalog, data_dir: data_dir, name: catalog, table: table})
      start_supervised!({H.WorkspaceLease, name: lease})
      start_supervised!({Workbench, name: workbench, data_dir: data_dir, pubsub: pubsub})
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime_sup})

      opts = [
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
      ]

      assert {:ok, %{default_preset_id: "review-workbench"}} =
               Daemon.set_default_workspace_preset("review-workbench", opts)

      sid = "inherit-preset-#{id}"
      assert {:ok, _} = Daemon.create_session(%{"session_id" => sid, "cwd" => cwd}, opts)

      assert {:ok, {:snapshot, _seq, snap_bin}} =
               Daemon.subscribe_conversation(sid, "1", self(), nil, opts)

      snap = JSON.decode!(snap_bin)
      refute Map.has_key?(snap["docs"], "workspace")

      assert {:ok, wb} =
               Daemon.open_workbench(
                 %{"workbench_id" => "default", "session_id" => sid, "conversation_id" => "1"},
                 opts
               )

      assert wb["active_session_id"] == sid
      assert wb["active_conversation_id"] == "1"
      assert wb["layout"]["preset_id"] == "review-workbench"
      assert Enum.sort(Map.keys(wb["layout"]["panes"])) == ["chat", "files", "preview"]
    end
  end
end
