defmodule HWeb.CodeModeTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias HWeb.{Activity, CodeMode, ConversationComponents, Transcript}

  @node %{
    "id" => "step-1",
    "label" => "<script>read</script>",
    "function" => "read",
    "status" => "done",
    "outcome" => "<b>success</b>",
    "entry_id" => "12"
  }
  @execution %{
    "version" => 1,
    "parent_task_id" => "parent-1",
    "status" => "done",
    "nodes" => [@node],
    "edges" => []
  }

  test "inner results stay in activity and resolve through the ordinary inspector" do
    entry = %{
      "id" => "12",
      "kind" => "code_result",
      "data" => %{"name" => "read", "tool_call_id" => "child-1", "content" => "Evidence"}
    }

    refute ConversationComponents.message?(entry)

    assert {:ok, [], transcript} =
             Transcript.apply_snapshot(Transcript.new(), %{"seq" => 1, "entries" => [entry]})

    assert %{count: 1, tools: [%{name: "read", result_entry: "12"}]} =
             Activity.summary(transcript.tail_activity)

    inspection = Activity.inspect_tool(%{"result_entry" => "12"}, %{}, &%{"12" => entry}[&1])
    assert inspection.result == entry["data"]

    assert render_component(&ConversationComponents.tool_inspection/1, inspection: inspection) =~
             "Evidence"
  end

  test "execution table escapes text and offers artifact inspection without a synthetic call" do
    doc = render_execution(@execution)
    assert LazyHTML.query(doc, "caption") |> LazyHTML.text() =~ "parent-1"
    assert LazyHTML.query(doc, "thead th[scope=col]") |> LazyHTML.to_tree() |> length() == 5
    assert LazyHTML.query(doc, "tbody th") |> LazyHTML.text() =~ @node["label"]
    assert LazyHTML.query(doc, "tbody") |> LazyHTML.text() =~ @node["outcome"]
    assert LazyHTML.query(doc, "script, b") |> LazyHTML.to_tree() == []
    button = LazyHTML.query(doc, "button[phx-click=inspect_tool]")
    assert LazyHTML.attribute(button, "phx-value-result_entry") == ["12"]
    assert LazyHTML.attribute(button, "phx-value-call_entry") == []
  end

  test "table handles nullable evidence, empty plans, and the 64 node boundary" do
    node = %{@node | "entry_id" => nil, "outcome" => nil, "status" => "interrupted"}
    doc = render_execution(%{@execution | "nodes" => List.duplicate(node, 64)})
    assert LazyHTML.query(doc, "tbody tr") |> LazyHTML.to_tree() |> length() == 64
    assert LazyHTML.query(doc, "tbody button") |> LazyHTML.to_tree() == []
    assert LazyHTML.query(doc, "tbody") |> LazyHTML.text() =~ "interrupted"
    assert LazyHTML.text(render_execution(%{@execution | "nodes" => []})) =~ "No execution steps"
  end

  test "unrelated tools, unsupported versions and malformed or oversized evidence are ignored" do
    assert CodeMode.execution("read", %{"details" => %{"execution" => @execution}}) == nil

    for execution <- [
          nil,
          %{},
          %{@execution | "version" => 2},
          %{@execution | "nodes" => List.duplicate(@node, 65)},
          %{@execution | "nodes" => [%{@node | "label" => %{}}]}
        ] do
      assert LazyHTML.query(render_execution(execution), "table") |> LazyHTML.to_tree() == []
    end
  end

  test "active child slots retain their labels in activity" do
    live = %{
      "tools" => %{
        "child-1" => %{
          "name" => "read",
          "label" => "Read config",
          "code_parent_id" => "parent-1",
          "status" => "running"
        }
      }
    }

    summary = Activity.live_summary(nil, live, %{}, false)

    html =
      render_component(&ConversationComponents.activity_line/1, id: "activity", activity: summary)

    assert html =~ "read · Read config"
    assert html =~ ~s(phx-value-live_id="child-1")
  end

  defp render_execution(execution) do
    render_component(&ConversationComponents.tool_inspection/1,
      inspection: %{
        name: "code",
        arguments: nil,
        output: nil,
        live?: false,
        result: %{"content" => "Finished", "details" => %{"execution" => execution}}
      }
    )
    |> LazyHTML.from_fragment()
  end
end
