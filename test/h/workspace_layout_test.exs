defmodule H.WorkspaceLayoutTest do
  use ExUnit.Case, async: true

  alias H.WorkspaceLayout

  describe "default/0, from_doc/1, and validate/1" do
    test "default/0 returns a valid single-pane tiled chat layout" do
      layout = WorkspaceLayout.default()

      assert layout["version"] == 1
      assert layout["preset_id"] == "default-chat"
      assert layout["active_pane_id"] == "chat"
      assert layout["floating"] == []
      assert layout["root"] == %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"}
      assert layout["panes"]["chat"]["kind"] == "chat"
      assert layout["panes"]["chat"]["closable"] == false
      assert {:ok, ^layout} = WorkspaceLayout.validate(layout)
    end

    test "from_doc/1 unwraps storage wrappers and falls back to default/0 on nil or malformed input" do
      {:ok, with_sidebar} =
        WorkspaceLayout.apply_action(WorkspaceLayout.default(), %{
          "action" => "open_pane",
          "kind" => "sidebar"
        })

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

      # Missing chat pane
      assert {:error, msg} =
               WorkspaceLayout.validate(%{
                 "version" => 1,
                 "active_pane_id" => "sidebar",
                 "panes" => %{
                   "sidebar" => %{
                     "id" => "sidebar",
                     "kind" => "sidebar",
                     "title" => "Details",
                     "closable" => true,
                     "params" => %{}
                   }
                 },
                 "root" => %{"type" => "pane", "id" => "leaf-sidebar", "pane_id" => "sidebar"},
                 "floating" => []
               })

      assert msg =~ "chat"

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
      ws0 = WorkspaceLayout.default()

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

    test "close_pane collapses parent splits cleanly and refuses closing the primary chat pane" do
      ws0 = WorkspaceLayout.default()

      assert {:error, "cannot close primary chat pane"} =
               WorkspaceLayout.apply_action(ws0, %{"action" => "close_pane", "pane_id" => "chat"})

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
               "pane_id" => "sidebar"
             }

      assert ws3["active_pane_id"] == "chat"

      # Close sidebar -> collapses back to single chat leaf
      assert {:ok, ws4} =
               WorkspaceLayout.apply_action(ws3, %{
                 "action" => "close_pane",
                 "pane_id" => "sidebar"
               })

      assert ws4["root"] == %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"}
    end

    test "move_pane, swap_panes, resize_split, float_pane, dock_pane, focus_pane, update_pane_params, reset" do
      ws0 = WorkspaceLayout.default()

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

      assert ws4["root"] == %{"type" => "pane", "id" => "leaf-chat", "pane_id" => "chat"}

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
        WorkspaceLayout.default()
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
        WorkspaceLayout.apply_action(WorkspaceLayout.default(), %{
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

  defp apply_action!(layout, action) do
    {:ok, next} = WorkspaceLayout.apply_action(layout, action)
    next
  end
end
