defmodule H.WorkspaceLayoutTest do
  use ExUnit.Case, async: true

  alias H.WorkspaceLayout

  describe "default/0, focused_chat/0, from_doc/1, and validate/1" do
    test "default/0 returns a valid 4-pane modular layout with chat left and stacked sidebar panes right" do
      layout = WorkspaceLayout.default()

      assert layout["version"] == 1
      assert layout["preset_id"] == "default"
      assert layout["active_pane_id"] == "chat"
      assert layout["floating"] == []
      assert Enum.sort(Map.keys(layout["panes"])) == ["chat", "conversations", "inbox", "sidebar"]
      assert layout["panes"]["chat"]["kind"] == "chat"
      assert layout["panes"]["chat"]["closable"] == true
      assert layout["panes"]["sidebar"]["title"] == "Session details"
      assert layout["panes"]["conversations"]["title"] == "Conversations"
      assert layout["panes"]["inbox"]["title"] == "Sessions"
      assert layout["panes"]["inbox"]["params"] == %{"scope" => "folder", "mode" => "all"}

      assert layout["root"] == %{
               "type" => "split",
               "id" => "split-root",
               "direction" => "row",
               "ratio" => 0.72,
               "first" => %{
                 "type" => "pane",
                 "id" => "leaf-chat",
                 "pane_id" => "chat",
                 "tabs" => ["chat"]
               },
               "second" => %{
                 "type" => "split",
                 "id" => "split-sidebar-top",
                 "direction" => "col",
                 "ratio" => 0.36,
                 "first" => %{
                   "type" => "pane",
                   "id" => "leaf-sidebar",
                   "pane_id" => "sidebar",
                   "tabs" => ["sidebar"]
                 },
                 "second" => %{
                   "type" => "split",
                   "id" => "split-sidebar-bottom",
                   "direction" => "col",
                   "ratio" => 0.45,
                   "first" => %{
                     "type" => "pane",
                     "id" => "leaf-conversations",
                     "pane_id" => "conversations",
                     "tabs" => ["conversations"]
                   },
                   "second" => %{
                     "type" => "pane",
                     "id" => "leaf-inbox",
                     "pane_id" => "inbox",
                     "tabs" => ["inbox"]
                   }
                 }
               }
             }

      assert {:ok, ^layout} = WorkspaceLayout.validate(layout)
    end

    test "focused_chat/0 returns a valid single-pane tiled chat layout" do
      layout = WorkspaceLayout.focused_chat()

      assert layout["version"] == 1
      assert layout["preset_id"] == "focused-chat"
      assert layout["active_pane_id"] == "chat"
      assert layout["floating"] == []

      assert layout["root"] == %{
               "type" => "pane",
               "id" => "leaf-chat",
               "pane_id" => "chat",
               "tabs" => ["chat"]
             }

      assert Map.keys(layout["panes"]) == ["chat"]
      assert layout["panes"]["chat"]["kind"] == "chat"
      assert layout["panes"]["chat"]["closable"] == true
      assert {:ok, ^layout} = WorkspaceLayout.validate(layout)
    end

    test "empty_workbench/0 returns a valid session-independent workspaces + inbox layout" do
      layout = WorkspaceLayout.empty_workbench()

      assert layout["version"] == 1
      assert layout["preset_id"] == "empty-workbench"
      assert layout["active_pane_id"] == "workspaces"
      assert Enum.sort(Map.keys(layout["panes"])) == ["inbox", "workspaces"]
      assert layout["panes"]["inbox"]["params"] == %{"scope" => "all", "mode" => "all"}
      assert {:ok, ^layout} = WorkspaceLayout.validate(layout)
    end

    test "from_doc/1 unwraps storage wrappers and falls back to default/0 on nil or malformed input" do
      {:ok, with_sidebar} =
        WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), %{
          "action" => "open_pane",
          "kind" => "sidebar"
        })

      assert with_sidebar["panes"]["sidebar"]["title"] == "Session details"
      assert WorkspaceLayout.from_doc(nil) == WorkspaceLayout.default()
      assert WorkspaceLayout.from_doc(%{"value" => with_sidebar}) == with_sidebar
      assert WorkspaceLayout.from_doc(%{value: with_sidebar}) == with_sidebar
      assert WorkspaceLayout.from_doc(with_sidebar) == with_sidebar

      assert WorkspaceLayout.from_doc(%{"version" => 999, "panes" => %{}}) ==
               WorkspaceLayout.default()

      assert WorkspaceLayout.from_doc("corrupt") == WorkspaceLayout.default()
    end

    test "validate/1 rejects invalid structures without creating atoms from external input" do
      unknown_kind = "unknown_kind_#{System.unique_integer([:positive])}"
      unknown_key = "unknown_key_#{System.unique_integer([:positive])}"

      assert {:error, _} = WorkspaceLayout.validate("not-a-map")
      assert {:error, _} = WorkspaceLayout.validate(%{unknown_key => 1})

      # Zero chat panes (sidebar-only) and zero open panes altogether are valid
      assert {:ok, sidebar_only} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "sidebar",
                 "panes" => %{
                   "sidebar" => %{
                     "id" => "sidebar",
                     "kind" => "sidebar",
                     "title" => "Session details",
                     "closable" => true,
                     "params" => %{}
                   }
                 },
                 "root" => %{"type" => "pane", "id" => "leaf-sidebar", "pane_id" => "sidebar"},
                 "floating" => []
               })

      assert sidebar_only["active_pane_id"] == "sidebar"

      assert {:ok, empty} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => nil,
                 "panes" => %{},
                 "root" => nil,
                 "floating" => []
               })

      assert empty["panes"] == %{}
      assert empty["active_pane_id"] == nil

      # Empty panes with non-nil active_pane_id is rejected
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{},
                 "root" => nil,
                 "floating" => []
               })

      assert msg =~ "active_pane_id"

      # Unknown pane kind
      assert {:error, _} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{
                   "chat" => %{"id" => "chat", "kind" => unknown_kind, "params" => %{}}
                 },
                 "root" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"},
                 "floating" => []
               })

      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_kind) end
      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_key) end

      # Pane in both root and floating
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{
                   "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}}
                 },
                 "root" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"},
                 "floating" => [
                   %{"pane_id" => "chat", "x" => 10, "y" => 10, "w" => 320, "h" => 240, "z" => 1}
                 ]
               })

      assert msg =~ "both root and floating"

      # Oversized params (> 4096 bytes)
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{
                   "chat" => %{
                     "id" => "chat",
                     "kind" => "chat",
                     "params" => %{"blob" => String.duplicate("a", 4100)}
                   }
                 },
                 "root" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"},
                 "floating" => []
               })

      assert msg =~ "4096"

      # Clamps ratio into 0.15..0.85
      {:ok, clamped} =
        WorkspaceLayout.validate(%{
          "version" => 1,
          "active_pane_id" => "chat",
          "panes" => %{
            "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}},
            "sidebar" => %{"id" => "sidebar", "kind" => "sidebar", "params" => %{}}
          },
          "root" => %{
            "type" => "split",
            "id" => "split-1",
            "direction" => "row",
            "ratio" => 0.99,
            "first" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"},
            "second" => %{"type" => "pane", "id" => "leaf-sidebar", "pane_id" => "sidebar"}
          },
          "floating" => []
        })

      assert clamped["root"]["ratio"] == 0.85
    end

    test "validate/1 enforces max split depth (6) and max pane count (16)" do
      deep_tree =
        Enum.reduce(1..7, %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"}, fn i,
                                                                                            acc ->
          %{
            "type" => "split",
            "id" => "split-#{i}",
            "direction" => "row",
            "ratio" => 0.5,
            "first" => acc,
            "second" => %{"type" => "pane", "id" => "leaf-p#{i}", "pane_id" => "p#{i}"}
          }
        end)

      panes =
        Map.new(1..7, fn i ->
          {"p#{i}", %{"id" => "p#{i}", "kind" => "file_preview", "params" => %{}}}
        end)
        |> Map.put("chat", %{"id" => "chat", "kind" => "chat", "params" => %{}})

      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => panes,
                 "root" => deep_tree,
                 "floating" => []
               })

      assert msg =~ "split depth"

      too_many_panes =
        Map.new(1..16, fn i ->
          {"p#{i}", %{"id" => "p#{i}", "kind" => "file_preview", "params" => %{}}}
        end)
        |> Map.put("chat", %{"id" => "chat", "kind" => "chat", "params" => %{}})

      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => too_many_panes,
                 "root" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"},
                 "floating" => []
               })

      assert msg =~ "16"
    end
  end

  describe "apply_action/2 tiling, floating, collapsing, and guards" do
    test "open_pane assigns deterministic IDs, nests 2D splits, and updates existing panes" do
      ws0 = WorkspaceLayout.focused_chat()

      # Open file_browser to the left of chat
      assert {:ok, ws1} =
               WorkspaceLayout.apply_action(ws0, %{
                 action: "open_pane",
                 kind: "file_browser",
                 position: "left",
                 ratio: 0.25,
                 params: %{"tab" => "files"}
               })

      assert ws1["active_pane_id"] == "files"
      assert ws1["root"]["direction"] == "row"
      assert ws1["root"]["ratio"] == 0.25
      assert ws1["root"]["first"]["pane_id"] == "files"
      assert ws1["root"]["second"]["pane_id"] == "chat"

      # Open file_preview below chat using relative_to
      assert {:ok, ws2} =
               WorkspaceLayout.apply_action(ws1, %{
                 "action" => "open_pane",
                 "kind" => "file_preview",
                 "position" => "bottom",
                 "relative_to" => "chat",
                 "ratio" => 0.6,
                 "params" => %{"path" => "README.md", "source" => "working", "readonly" => true}
               })

      assert ws2["active_pane_id"] == "preview"
      assert ws2["panes"]["preview"]["title"] == "README.md"
      assert ws2["root"]["second"]["type"] == "split"
      assert ws2["root"]["second"]["direction"] == "col"
      assert ws2["root"]["second"]["first"]["pane_id"] == "chat"
      assert ws2["root"]["second"]["second"]["pane_id"] == "preview"

      # Open second file_preview with new_pane: true
      assert {:ok, ws3} =
               WorkspaceLayout.apply_action(ws2, %{
                 "action" => "open_pane",
                 "kind" => "file_preview",
                 "new_pane" => true,
                 "params" => %{"path" => "mix.exs"}
               })

      new_preview_id = ws3["active_pane_id"]
      assert String.starts_with?(new_preview_id, "preview:")
      assert ws3["panes"][new_preview_id]["params"]["path"] == "mix.exs"

      # Open artifact and extension panes with deterministic IDs
      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "open_pane",
                 "kind" => "artifact",
                 "target" => "float",
                 "params" => %{"artifact_id" => "chart-1", "view" => "render"}
               })

      assert Map.has_key?(ws4["panes"], "artifact:chart-1")
      assert Enum.any?(ws4["floating"], &(&1["pane_id"] == "artifact:chart-1"))

      assert {:ok, ws5} =
               WorkspaceLayout.apply_action(ws4, %{
                 "action" => "open_pane",
                 "kind" => "extension",
                 "target" => "float",
                 "params" => %{"ext_id" => "demo.ext", "pane_slug" => "metrics"}
               })

      assert Map.has_key?(ws5["panes"], "ext:demo.ext:metrics")
      assert ws5["active_pane_id"] == "ext:demo.ext:metrics"

      # Re-opening existing pane updates params and focuses without duplicating
      assert {:ok, ws6} =
               WorkspaceLayout.apply_action(ws5, %{
                 "action" => "open_pane",
                 "kind" => "file_preview",
                 "params" => %{"path" => "lib/h.ex"},
                 "title" => "H Module"
               })

      assert ws6["active_pane_id"] == "preview"
      assert ws6["panes"]["preview"]["params"]["path"] == "lib/h.ex"
      assert ws6["panes"]["preview"]["title"] == "H Module"
      assert map_size(ws6["panes"]) == map_size(ws5["panes"])
    end

    test "close_pane collapses parent splits cleanly and allows closing all chat panes down to empty" do
      ws0 = WorkspaceLayout.focused_chat()

      assert {:ok, empty_ws} =
               WorkspaceLayout.apply_action(ws0, %{"action" => "close_pane", "pane_id" => "chat"})

      assert empty_ws["panes"] == %{}
      assert empty_ws["root"] == nil
      assert empty_ws["active_pane_id"] == nil

      # Opening a pane onto an empty layout restores tiled root and sets active_pane_id
      assert {:ok, reopened_ws} =
               WorkspaceLayout.apply_action(empty_ws, %{
                 "action" => "open_pane",
                 "kind" => "workspaces"
               })

      assert reopened_ws["active_pane_id"] == "workspaces"
      assert reopened_ws["root"]["pane_id"] == "workspaces"

      {:ok, ws1} =
        WorkspaceLayout.apply_action(ws0, %{
          "action" => "open_pane",
          "kind" => "sidebar",
          "position" => "right"
        })

      {:ok, ws2} =
        WorkspaceLayout.apply_action(ws1, %{
          "action" => "open_pane",
          "kind" => "file_preview",
          "relative_to" => "sidebar",
          "position" => "bottom"
        })

      # Close preview -> sidebar collapses back to leaf
      assert {:ok, ws3} =
               WorkspaceLayout.apply_action(ws2, %{
                 "action" => "close_pane",
                 "pane_id" => "preview"
               })

      refute Map.has_key?(ws3["panes"], "preview")

      assert ws3["root"]["second"] == %{
               "type" => "pane",
               "id" => "leaf-sidebar",
               "pane_id" => "sidebar",
               "tabs" => ["sidebar"]
             }

      assert ws3["active_pane_id"] == "chat"

      # Close sidebar -> collapses back to single chat leaf
      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "close_pane",
                 "pane_id" => "sidebar"
               })

      assert ws4["root"] == %{
               "type" => "pane",
               "id" => "leaf-chat",
               "pane_id" => "chat",
               "tabs" => ["chat"]
             }
    end

    test "move_pane, swap_panes, resize_split, float_pane, dock_pane, focus_pane, update_pane_params, reset" do
      ws0 = WorkspaceLayout.focused_chat()

      # Cannot float the very last tiled pane
      assert {:error, "at least one pane must remain tiled"} =
               WorkspaceLayout.apply_action(ws0, %{"action" => "float_pane", "pane_id" => "chat"})

      {:ok, ws1} =
        WorkspaceLayout.apply_action(ws0, %{
          "action" => "open_pane",
          "kind" => "sidebar",
          "position" => "right"
        })

      split_id = ws1["root"]["id"]

      # resize_split clamps ratio
      assert {:ok, ws2} =
               WorkspaceLayout.apply_action(ws1, %{
                 "action" => "resize_split",
                 "split_id" => split_id,
                 "ratio" => 0.1
               })

      assert ws2["root"]["ratio"] == 0.15

      # swap_panes
      assert {:ok, ws3} =
               WorkspaceLayout.apply_action(ws2, %{
                 "action" => "swap_panes",
                 "pane_id" => "chat",
                 "target_pane_id" => "sidebar"
               })

      assert ws3["root"]["first"]["pane_id"] == "sidebar"
      assert ws3["root"]["second"]["pane_id"] == "chat"

      # float_pane pops sidebar out into floating with geometry
      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "float_pane",
                 "pane_id" => "sidebar",
                 "x" => 120,
                 "y" => 90,
                 "w" => 420,
                 "h" => 360
               })

      assert ws4["root"] == %{
               "type" => "pane",
               "id" => "leaf-chat",
               "pane_id" => "chat",
               "tabs" => ["chat"]
             }

      assert [
               %{
                 "pane_id" => "sidebar",
                 "x" => 120,
                 "y" => 90,
                 "w" => 420,
                 "h" => 360,
                 "z" => 1
               }
             ] = ws4["floating"]

      # Update floating geometry and bump z on focus
      {:ok, ws5} =
        WorkspaceLayout.apply_action(ws4, %{
          "action" => "open_pane",
          "kind" => "file_preview",
          "target" => "float",
          "params" => %{"path" => "README.md"}
        })

      assert ws5["active_pane_id"] == "preview"

      assert {:ok, ws6} =
               WorkspaceLayout.apply_action(ws5, %{
                 "action" => "focus_pane",
                 "pane_id" => "sidebar"
               })

      sidebar_z = Enum.find(ws6["floating"], &(&1["pane_id"] == "sidebar"))["z"]
      preview_z = Enum.find(ws6["floating"], &(&1["pane_id"] == "preview"))["z"]
      assert sidebar_z > preview_z
      assert ws6["active_pane_id"] == "sidebar"

      # dock_pane docks floating sidebar onto top of chat
      assert {:ok, ws7} =
               WorkspaceLayout.apply_action(ws6, %{
                 "action" => "dock_pane",
                 "pane_id" => "sidebar",
                 "target_pane_id" => "chat",
                 "side" => "top",
                 "ratio" => 0.35
               })

      assert ws7["root"]["direction"] == "col"
      assert ws7["root"]["ratio"] == 0.35
      assert ws7["root"]["first"]["pane_id"] == "sidebar"
      assert ws7["root"]["second"]["pane_id"] == "chat"

      # move_pane moves floating preview onto right of chat
      assert {:ok, ws8} =
               WorkspaceLayout.apply_action(ws7, %{
                 "action" => "move_pane",
                 "pane_id" => "preview",
                 "target_pane_id" => "chat",
                 "side" => "right"
               })

      assert ws8["floating"] == []
      assert ws8["root"]["second"]["direction"] == "row"
      assert ws8["root"]["second"]["first"]["pane_id"] == "chat"
      assert ws8["root"]["second"]["second"]["pane_id"] == "preview"

      # update_pane_params merges params and updates title
      assert {:ok, ws9} =
               WorkspaceLayout.apply_action(ws8, %{
                 "action" => "update_pane_params",
                 "pane_id" => "preview",
                 "params" => %{"readonly" => false},
                 "title" => "Editing README"
               })

      assert ws9["panes"]["preview"]["params"] == %{"path" => "README.md", "readonly" => false}
      assert ws9["panes"]["preview"]["title"] == "Editing README"

      # reset returns default
      assert {:ok, reset_ws} = WorkspaceLayout.apply_action(ws9, %{"action" => "reset"})
      assert reset_ws == WorkspaceLayout.default()
    end
  end

  describe "to_preset_template/1 and apply_preset/2" do
    test "strips session-specific artifact_id and commit SHAs while preserving generic params and structure" do
      {:ok, ws} =
        WorkspaceLayout.focused_chat()
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "file_browser",
          "position" => "left",
          "params" => %{"tab" => "changes", "commit" => "deadbeef1234"}
        })
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "file_preview",
          "position" => "right",
          "params" => %{"path" => "lib/h.ex", "source" => "deadbeef1234", "readonly" => true}
        })
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "artifact",
          "target" => "float",
          "params" => %{"artifact_id" => "art-42", "view" => "source"}
        })
        |> WorkspaceLayout.apply_action(%{
          "action" => "open_pane",
          "kind" => "extension",
          "target" => "float",
          "params" => %{"ext_id" => "acme.ext", "pane_slug" => "board", "filter" => "open"}
        })

      assert {:ok, template} = WorkspaceLayout.to_preset_template(ws)
      assert template["preset_id"] == nil
      assert template["panes"]["files"]["params"] == %{"tab" => "changes"}
      assert template["panes"]["preview"]["params"] == %{"path" => "lib/h.ex", "readonly" => true}
      assert template["panes"]["artifact:art-42"]["params"] == %{"view" => "source"}

      assert template["panes"]["ext:acme.ext:board"]["params"] == %{
               "ext_id" => "acme.ext",
               "pane_slug" => "board",
               "filter" => "open"
             }

      # Applying preset onto a session with an existing preview preserves current session params
      {:ok, current} =
        WorkspaceLayout.apply_action(WorkspaceLayout.focused_chat(), %{
          "action" => "open_pane",
          "kind" => "file_preview",
          "params" => %{"path" => "current.ex", "source" => "working"}
        })

      preset = %{"id" => "custom-review", "layout" => template}
      assert {:ok, applied} = WorkspaceLayout.apply_preset(current, preset)
      assert applied["preset_id"] == "custom-review"
      assert applied["panes"]["preview"]["params"]["source"] == "working"
      assert applied["panes"]["preview"]["params"]["path"] == "lib/h.ex"
    end
  end

  describe "multi-tab leaf groups and modular sidebar pane kinds" do
    test "validates legacy single-pane leaves without tabs and enforces multi-tab invariants" do
      legacy = %{
        "version" => 1,
        "active_pane_id" => "chat",
        "panes" => %{
          "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}},
          "files" => %{"id" => "files", "kind" => "file_browser", "params" => %{}}
        },
        "root" => %{
          "type" => "split",
          "id" => "split-1",
          "direction" => "row",
          "ratio" => 0.3,
          "first" => %{"type" => "pane", "id" => "leaf-files", "pane_id" => "files"},
          "second" => %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat", "tabs" => nil}
        },
        "floating" => []
      }

      assert {:ok, normalized} = WorkspaceLayout.validate(legacy)
      assert normalized["root"]["first"]["tabs"] == ["files"]
      assert normalized["root"]["second"]["tabs"] == ["chat"]

      # Omitting pane_id when tabs is present defaults pane_id to hd(tabs)
      assert {:ok, inferred} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "files",
                 "panes" => %{
                   "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}},
                   "files" => %{"id" => "files", "kind" => "file_browser", "params" => %{}}
                 },
                 "root" => %{
                   "type" => "pane",
                   "id" => "leaf-group",
                   "tabs" => ["chat", "files"]
                 },
                 "floating" => []
               })

      assert inferred["root"]["pane_id"] == "chat"
      assert inferred["root"]["tabs"] == ["chat", "files"]

      # pane_id not in tabs fails validation
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{
                   "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}},
                   "files" => %{"id" => "files", "kind" => "file_browser", "params" => %{}}
                 },
                 "root" => %{
                   "type" => "pane",
                   "id" => "leaf-group",
                   "pane_id" => "files",
                   "tabs" => ["chat"]
                 },
                 "floating" => []
               })

      assert msg =~ "must be one of its tabs"

      # Duplicate pane in same leaf tabs fails validation
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{"chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}}},
                 "root" => %{
                   "type" => "pane",
                   "id" => "leaf-chat",
                   "pane_id" => "chat",
                   "tabs" => ["chat", "chat"]
                 },
                 "floating" => []
               })

      assert msg =~ "duplicate pane chat"

      # Duplicate pane across tabs in different leaves fails validation
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{
                   "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}},
                   "files" => %{"id" => "files", "kind" => "file_browser", "params" => %{}}
                 },
                 "root" => %{
                   "type" => "split",
                   "id" => "split-1",
                   "direction" => "row",
                   "ratio" => 0.5,
                   "first" => %{
                     "type" => "pane",
                     "id" => "leaf-1",
                     "pane_id" => "chat",
                     "tabs" => ["chat", "files"]
                   },
                   "second" => %{
                     "type" => "pane",
                     "id" => "leaf-2",
                     "pane_id" => "files",
                     "tabs" => ["files"]
                   }
                 },
                 "floating" => []
               })

      assert msg =~ "duplicate pane files"

      # Inactive tab appearing in floating fails validation
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{
                   "chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}},
                   "files" => %{"id" => "files", "kind" => "file_browser", "params" => %{}}
                 },
                 "root" => %{
                   "type" => "pane",
                   "id" => "leaf-1",
                   "pane_id" => "chat",
                   "tabs" => ["chat", "files"]
                 },
                 "floating" => [
                   %{"pane_id" => "files", "x" => 10, "y" => 10, "w" => 320, "h" => 240, "z" => 1}
                 ]
               })

      assert msg =~ "both root and floating"

      # Empty tabs list fails validation
      assert {:error, _} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "chat",
                 "panes" => %{"chat" => %{"id" => "chat", "kind" => "chat", "params" => %{}}},
                 "root" => %{
                   "type" => "pane",
                   "id" => "leaf-chat",
                   "pane_id" => "chat",
                   "tabs" => []
                 },
                 "floating" => []
               })
    end

    test "supports open_pane position tab, tab_pane, activate_tab, focus_pane, close_pane, move_pane detach, float_pane, and swap_panes" do
      ws0 = WorkspaceLayout.focused_chat()

      # Open files as a tab inside the chat leaf
      assert {:ok, ws1} =
               WorkspaceLayout.apply_action(ws0, %{
                 "action" => "open_pane",
                 "kind" => "file_browser",
                 "position" => "tab"
               })

      assert ws1["active_pane_id"] == "files"
      assert ws1["root"]["type"] == "pane"
      assert ws1["root"]["pane_id"] == "files"
      assert ws1["root"]["tabs"] == ["chat", "files"]

      # Open preview in a separate right split, then combine it as a tab via tab_pane
      assert {:ok, ws2} =
               WorkspaceLayout.apply_action(ws1, %{
                 "action" => "open_pane",
                 "kind" => "file_preview",
                 "position" => "right",
                 "relative_to" => "chat",
                 "params" => %{"path" => "README.md"}
               })

      assert ws2["root"]["type"] == "split"
      assert ws2["root"]["first"]["tabs"] == ["chat", "files"]
      assert ws2["root"]["second"]["tabs"] == ["preview"]

      # tab_pane combines preview into chat/files leaf at index 1 -> collapses split cleanly
      assert {:ok, ws3} =
               WorkspaceLayout.apply_action(ws2, %{
                 "action" => "tab_pane",
                 "pane_id" => "preview",
                 "target_pane_id" => "chat",
                 "index" => 1
               })

      assert ws3["root"]["type"] == "pane"
      assert ws3["root"]["pane_id"] == "preview"
      assert ws3["root"]["tabs"] == ["chat", "preview", "files"]
      assert ws3["active_pane_id"] == "preview"

      # Reorder tab within the same leaf via tab_pane with index and without index
      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "tab_pane",
                 "pane_id" => "files",
                 "target_pane_id" => "chat",
                 "index" => 0
               })

      assert ws4["root"]["tabs"] == ["files", "chat", "preview"]
      assert ws4["root"]["pane_id"] == "files"
      assert ws4["active_pane_id"] == "files"

      assert {:ok, ws4b} =
               WorkspaceLayout.apply_action(ws4, %{
                 "action" => "tab_pane",
                 "pane_id" => "files",
                 "target_pane_id" => "chat",
                 "focus" => false
               })

      assert ws4b["root"]["tabs"] == ["chat", "files", "preview"]
      assert ws4b["root"]["pane_id"] == "files"
      assert ws4b["active_pane_id"] == "files"

      # activate_tab with focus: false switches visible tab without changing active_pane_id
      assert {:ok, ws5} =
               WorkspaceLayout.apply_action(ws4b, %{
                 "action" => "activate_tab",
                 "pane_id" => "preview",
                 "focus" => false
               })

      assert ws5["root"]["pane_id"] == "preview"
      assert ws5["active_pane_id"] == "files"

      # focus_pane activates a hidden tab in its leaf
      assert {:ok, ws6} =
               WorkspaceLayout.apply_action(ws5, %{
                 "action" => "focus_pane",
                 "pane_id" => "chat"
               })

      assert ws6["root"]["pane_id"] == "chat"
      assert ws6["active_pane_id"] == "chat"

      # Re-opening an already-open hidden tab with focus: true activates its tab
      assert {:ok, ws6b} =
               WorkspaceLayout.apply_action(ws6, %{
                 "action" => "open_pane",
                 "kind" => "file_preview",
                 "params" => %{"readonly" => true}
               })

      assert ws6b["root"]["pane_id"] == "preview"
      assert ws6b["active_pane_id"] == "preview"

      # Floating a tab out of a single multi-tab leaf succeeds while remaining tabs stay tiled
      assert {:ok, ws7} =
               WorkspaceLayout.apply_action(ws6b, %{
                 "action" => "float_pane",
                 "pane_id" => "preview",
                 "x" => 40,
                 "y" => 50
               })

      assert ws7["root"]["type"] == "pane"
      assert ws7["root"]["tabs"] == ["chat", "files"]
      assert ws7["root"]["pane_id"] == "files"
      assert Enum.any?(ws7["floating"], &(&1["pane_id"] == "preview"))

      # tab_pane docks a floating pane as a tab into the target leaf
      assert {:ok, ws8} =
               WorkspaceLayout.apply_action(ws7, %{
                 "action" => "tab_pane",
                 "pane_id" => "preview",
                 "target_pane_id" => "chat"
               })

      assert ws8["floating"] == []
      assert ws8["root"]["tabs"] == ["chat", "files", "preview"]
      assert ws8["root"]["pane_id"] == "preview"

      # Detaching a tab via move_pane onto a side of its own group (targeting sibling or itself)
      assert {:ok, ws9} =
               WorkspaceLayout.apply_action(ws8, %{
                 "action" => "move_pane",
                 "pane_id" => "preview",
                 "target_pane_id" => "preview",
                 "side" => "right"
               })

      assert ws9["root"]["type"] == "split"
      assert ws9["root"]["first"]["tabs"] == ["chat", "files"]
      assert ws9["root"]["second"]["tabs"] == ["preview"]

      # swap_panes within the same leaf and across leaves
      assert {:ok, ws10} =
               WorkspaceLayout.apply_action(ws9, %{
                 "action" => "swap_panes",
                 "pane_id" => "files",
                 "target_pane_id" => "chat"
               })

      assert ws10["root"]["first"]["tabs"] == ["files", "chat"]
      assert ws10["root"]["first"]["pane_id"] == "files"

      assert {:ok, ws11} =
               WorkspaceLayout.apply_action(ws10, %{
                 "action" => "swap_panes",
                 "pane_id" => "files",
                 "target_pane_id" => "preview"
               })

      assert ws11["root"]["first"]["tabs"] == ["preview", "chat"]
      assert ws11["root"]["first"]["pane_id"] == "preview"
      assert ws11["root"]["second"]["tabs"] == ["files"]
      assert ws11["root"]["second"]["pane_id"] == "files"

      # Closing one tab in a multi-tab leaf keeps the leaf alive and activates sibling tab
      assert {:ok, ws12} =
               WorkspaceLayout.apply_action(ws11, %{
                 "action" => "close_pane",
                 "pane_id" => "preview"
               })

      assert ws12["root"]["type"] == "split"
      assert ws12["root"]["first"]["tabs"] == ["chat"]
      assert ws12["root"]["first"]["pane_id"] == "chat"

      # Closing the last tab of a leaf collapses its parent split
      assert {:ok, ws13} =
               WorkspaceLayout.apply_action(ws12, %{
                 "action" => "close_pane",
                 "pane_id" => "files"
               })

      assert ws13["root"]["type"] == "pane"
      assert ws13["root"]["tabs"] == ["chat"]
    end

    test "supports conversations and inbox pane kinds with default IDs, titles, and template params" do
      ws0 = WorkspaceLayout.focused_chat()

      assert {:ok, ws1} =
               WorkspaceLayout.apply_action(ws0, %{
                 "action" => "open_pane",
                 "kind" => "conversations",
                 "position" => "left",
                 "params" => %{"ephemeral" => "drop-me"}
               })

      assert ws1["panes"]["conversations"]["kind"] == "conversations"
      assert ws1["panes"]["conversations"]["title"] == "Conversations"

      assert {:ok, ws2} =
               WorkspaceLayout.apply_action(ws1, %{
                 "action" => "open_pane",
                 "kind" => "conversations",
                 "new_pane" => true,
                 "position" => "tab",
                 "relative_to" => "conversations"
               })

      assert ws2["panes"]["conversations:2"]["kind"] == "conversations"
      assert ws2["panes"]["conversations:2"]["title"] == "Conversations"
      assert ws2["root"]["first"]["tabs"] == ["conversations", "conversations:2"]

      assert {:ok, ws3} =
               WorkspaceLayout.apply_action(ws2, %{
                 "action" => "open_pane",
                 "kind" => "inbox",
                 "position" => "tab",
                 "relative_to" => "conversations",
                 "params" => %{
                   "scope" => "folder",
                   "mode" => "attention",
                   "subsessions" => true,
                   "cursor" => "session-123"
                 }
               })

      assert ws3["panes"]["inbox"]["kind"] == "inbox"
      assert ws3["panes"]["inbox"]["title"] == "Sessions"

      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "open_pane",
                 "kind" => "inbox",
                 "new_pane" => true,
                 "position" => "tab",
                 "relative_to" => "inbox",
                 "params" => %{"scope" => "all"}
               })

      assert ws4["panes"]["inbox:2"]["kind"] == "inbox"
      assert ws4["panes"]["inbox:2"]["title"] == "Sessions"

      assert {:ok, template} = WorkspaceLayout.to_preset_template(ws4)
      assert template["panes"]["conversations"]["params"] == %{}

      assert template["panes"]["inbox"]["params"] == %{
               "scope" => "folder",
               "mode" => "attention",
               "subsessions" => true
             }

      assert template["panes"]["inbox:2"]["params"] == %{"scope" => "all"}
    end

    test "supports workspaces pane kind and multi-session/branch chat pane IDs and closable normalization" do
      ws0 = WorkspaceLayout.focused_chat()

      # Open workspaces pane (default ID "workspaces", title "Workspaces")
      assert {:ok, ws1} =
               WorkspaceLayout.apply_action(ws0, %{
                 "action" => "open_pane",
                 "kind" => "workspaces",
                 "position" => "left",
                 "ratio" => 0.3,
                 "params" => %{"env_id" => "host", "path" => "/tmp/work", "ephemeral" => true}
               })

      assert ws1["panes"]["workspaces"]["kind"] == "workspaces"
      assert ws1["panes"]["workspaces"]["title"] == "Workspaces"

      # Second workspaces pane with new_pane: true gets "workspaces:2"
      assert {:ok, ws2} =
               WorkspaceLayout.apply_action(ws1, %{
                 "action" => "open_pane",
                 "kind" => "workspaces",
                 "new_pane" => true,
                 "position" => "tab",
                 "relative_to" => "workspaces"
               })

      assert Map.has_key?(ws2["panes"], "workspaces:2")

      # Multi-session chat pane for another session gets deterministic "chat:<sid>"
      assert {:ok, ws3} =
               WorkspaceLayout.apply_action(ws2, %{
                 "action" => "open_pane",
                 "kind" => "chat",
                 "position" => "tab",
                 "relative_to" => "chat",
                 "params" => %{"session_id" => "sess-other", "conversation_id" => "1"}
               })

      assert ws3["active_pane_id"] == "chat:sess-other"
      assert ws3["panes"]["chat"]["closable"] == true
      assert ws3["panes"]["chat:sess-other"]["closable"] == true

      # Opening the same session again focuses without duplicating
      assert {:ok, ws3b} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "open_pane",
                 "kind" => "chat",
                 "params" => %{"session_id" => "sess-other", "conversation_id" => "1"}
               })

      assert map_size(ws3b["panes"]) == map_size(ws3["panes"])

      # Opening a non-1 branch gets deterministic "chat:<sid>:<cid>"
      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3b, %{
                 "action" => "open_pane",
                 "kind" => "chat",
                 "position" => "right",
                 "relative_to" => "chat",
                 "params" => %{"session_id" => "sess-other", "conversation_id" => "2"}
               })

      assert ws4["active_pane_id"] == "chat:sess-other:2"
      assert ws4["panes"]["chat:sess-other:2"]["closable"] == true

      # Overlong session ID hashes safely into a valid pane ID
      long_sid = String.duplicate("a", 70)

      assert {:ok, ws5} =
               WorkspaceLayout.apply_action(ws4, %{
                 "action" => "open_pane",
                 "kind" => "chat",
                 "position" => "tab",
                 "relative_to" => "chat",
                 "params" => %{"session_id" => long_sid}
               })

      hashed_id = ws5["active_pane_id"]
      assert String.starts_with?(hashed_id, "chat:")
      assert WorkspaceLayout.valid_pane_id?(hashed_id)
      assert byte_size(hashed_id) == 17

      # Every chat pane (including "chat") can be closed independently
      assert {:ok, ws5b} =
               WorkspaceLayout.apply_action(ws5, %{"action" => "close_pane", "pane_id" => "chat"})

      refute Map.has_key?(ws5b["panes"], "chat")
      assert Map.has_key?(ws5b["panes"], "chat:sess-other")

      assert {:ok, ws6} =
               WorkspaceLayout.apply_action(ws5, %{
                 "action" => "close_pane",
                 "pane_id" => "chat:sess-other:2"
               })

      refute Map.has_key?(ws6["panes"], "chat:sess-other:2")

      # Preset template preserves workspaces env_id/path and strips chat params
      assert {:ok, template} = WorkspaceLayout.to_preset_template(ws6)

      assert template["panes"]["workspaces"]["params"] == %{
               "env_id" => "host",
               "path" => "/tmp/work"
             }

      assert template["panes"]["chat:sess-other"]["params"] == %{}
    end

    test "supports settings, agent_settings, tool_inspection, session_tree, and slash_help pane kinds, preset templates, and floating reactivation" do
      ws0 = WorkspaceLayout.focused_chat()

      ws1 =
        apply_action!(ws0, %{
          "action" => "open_pane",
          "kind" => "settings",
          "position" => "tab",
          "params" => %{"tab" => "keys", "provider" => "openai", "ephemeral" => "drop"}
        })

      assert ws1["active_pane_id"] == "settings"
      assert ws1["panes"]["settings"]["kind"] == "settings"
      assert ws1["panes"]["settings"]["title"] == "Settings"

      ws2 =
        apply_action!(ws1, %{
          "action" => "open_pane",
          "kind" => "settings",
          "new_pane" => true,
          "position" => "tab"
        })

      assert Map.has_key?(ws2["panes"], "settings:2")

      ws3 =
        ws2
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "agent_settings",
          "position" => "tab",
          "params" => %{"transient" => true}
        })
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "agent_settings",
          "new_pane" => true,
          "position" => "tab"
        })
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "tool_inspection",
          "position" => "right",
          "params" => %{"call_id" => "c1"}
        })
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "session_tree",
          "position" => "tab",
          "params" => %{"filter" => "all"}
        })
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "slash_help",
          "position" => "tab",
          "params" => %{"extra" => 1}
        })

      assert ws3["panes"]["agent-options"]["title"] == "Agent settings"
      assert Map.has_key?(ws3["panes"], "agent-options:2")
      assert ws3["panes"]["tool-inspection"]["title"] == "Tool call"
      assert ws3["panes"]["session-tree"]["title"] == "Session tree"
      assert ws3["panes"]["slash-help"]["title"] == "Slash commands"

      assert {:ok, template} = WorkspaceLayout.to_preset_template(ws3)

      assert template["panes"]["settings"]["params"] == %{
               "tab" => "keys",
               "provider" => "openai"
             }

      assert template["panes"]["agent-options"]["params"] == %{}
      assert template["panes"]["tool-inspection"]["params"] == %{}
      assert template["panes"]["session-tree"]["params"] == %{}
      assert template["panes"]["slash-help"]["params"] == %{}

      # Floating settings and switching away then calling open_pane without target
      # preserves floating placement and bumps z-index to top.
      ws_floated =
        ws1
        |> apply_action!(%{
          "action" => "open_pane",
          "kind" => "agent_settings",
          "position" => "tab"
        })
        |> apply_action!(%{"action" => "float_pane", "pane_id" => "settings"})
        |> apply_action!(%{"action" => "float_pane", "pane_id" => "agent-options"})
        |> apply_action!(%{"action" => "focus_pane", "pane_id" => "chat"})

      [settings_before] = Enum.filter(ws_floated["floating"], &(&1["pane_id"] == "settings"))
      [agent_before] = Enum.filter(ws_floated["floating"], &(&1["pane_id"] == "agent-options"))
      assert agent_before["z"] > settings_before["z"]

      ws_reactivated =
        apply_action!(ws_floated, %{
          "action" => "open_pane",
          "kind" => "settings",
          "position" => "tab"
        })

      assert ws_reactivated["active_pane_id"] == "settings"
      [settings_after] = Enum.filter(ws_reactivated["floating"], &(&1["pane_id"] == "settings"))
      assert settings_after["z"] > agent_before["z"]
    end
  end

  defp apply_action!(layout, action) do
    {:ok, next} = WorkspaceLayout.apply_action(layout, action)
    next
  end
end
