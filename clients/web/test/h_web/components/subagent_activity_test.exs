defmodule HWeb.SubagentActivityTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias HWeb.ConversationComponents

  setup do
    start_supervised!({Phoenix.PubSub, name: HWeb.PubSub})
    start_supervised!(HWeb.Endpoint)
    :ok
  end

  describe "subagent activity disclosure" do
    test "renders compact status indicators and keeps actions inside the closed disclosure" do
      for {status, icon} <- [
            {"pending", "loader-circle"},
            {"running", "loader-circle"},
            {"retrying", "loader-circle"},
            {"sleeping", "loader-circle"},
            {"waiting", "clock"},
            {"done", "check"},
            {"idle", "check"},
            {"failed", "triangle-alert"},
            {"error", "triangle-alert"},
            {"aborted", "circle-stop"},
            {"interrupted", "circle-stop"}
          ] do
        doc =
          render_component(&ConversationComponents.subagent_card/1,
            id: "subagent",
            card: %{
              title: "Audit web",
              prompt: "Check the UI",
              status: status,
              child_id: "child",
              entry_id: "15"
            },
            can_fork?: true,
            active_task_id:
              if(status in ["pending", "running", "retrying", "sleeping", "waiting"], do: "task")
          )
          |> LazyHTML.from_fragment()

        assert LazyHTML.query(doc, "#subagent > details > summary .lucide-#{icon}")
               |> LazyHTML.to_tree() != []

        assert LazyHTML.query(doc, "summary .subagent-activity-status") |> LazyHTML.text() ==
                 status

        assert LazyHTML.query(doc, "details[open], summary button, summary a")
               |> LazyHTML.to_tree() == []

        assert LazyHTML.query(doc, "details article a") |> LazyHTML.attribute("href") == [
                 "/sessions/child"
               ]

        assert LazyHTML.query(doc, "details article .fork-btn")
               |> LazyHTML.attribute("phx-value-entry_id") == ["15"]

        assert LazyHTML.query(doc, "details") |> LazyHTML.attribute("phx-mounted") != []

        aborts =
          LazyHTML.query(doc, "details article [phx-click=abort_task]")
          |> LazyHTML.attribute("phx-value-task-id")

        assert aborts ==
                 if(status in ["pending", "running", "retrying", "sleeping", "waiting"],
                   do: ["task"],
                   else: []
                 )
      end
    end

    test "failed calls retain their failure even if the child is running" do
      doc =
        render_component(&ConversationComponents.subagent_card/1,
          id: "failed-subagent",
          card: %{title: nil, prompt: nil, status: "failed", child_id: "child", entry_id: "15"},
          child: %{title: "Child", attention: "running"}
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, "summary .subagent-activity-status") |> LazyHTML.text() ==
               "failed"

      assert LazyHTML.query(doc, "summary .activity-spinner") |> LazyHTML.to_tree() == []
    end
  end

  describe "live_region/1" do
    test "consolidates three waits into one card without duplicate controls and keeps other tools" do
      tools =
        for n <- 1..3,
            into: %{},
            do:
              {"sub#{n}",
               %{
                 "name" => "subagent",
                 "status" => "waiting",
                 "task_id" => "task#{n}",
                 "child_session_id" => "child#{n}"
               }}

      tools =
        Map.put(tools, "read", %{
          "name" => "read",
          "status" => "running",
          "task_id" => "read-task"
        })

      doc =
        render_component(&ConversationComponents.live_region/1,
          live: %{
            "tools" => tools,
            "subagent_waits" => %{
              "sub2" => %{"conversation_id" => "branch", "detail" => "Retrying provider"}
            }
          },
          inbox: [],
          children: %{"child1" => %{title: "Audit core"}}
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, ".subagent-wait-banner") |> LazyHTML.attribute("id") == [
               "subagent-waits"
             ]

      assert LazyHTML.query(doc, "#subagent-waits > strong") |> LazyHTML.text() ==
               "Waiting on 3 subagents"

      assert LazyHTML.query(doc, "#subagent-waits a") |> LazyHTML.attribute("href") == [
               "/sessions/child1",
               "/sessions/child2/conversations/branch",
               "/sessions/child3"
             ]

      assert LazyHTML.query(doc, "#subagent-wait-sub1 a") |> LazyHTML.text() |> String.trim() ==
               "Audit core"

      assert LazyHTML.query(doc, "#subagent-wait-sub2 p") |> LazyHTML.text() ==
               "Retrying provider"

      assert LazyHTML.query(doc, "#subagent-waits button")
             |> LazyHTML.attribute("phx-value-task-id") == ["task1", "task2", "task3"]

      assert LazyHTML.query(doc, ".active-tool-row") |> LazyHTML.attribute("id") == [
               "active-tool-read"
             ]
    end

    test "a wait without a child keeps its abort control; empty waits have no banner" do
      doc =
        render_component(&ConversationComponents.live_region/1,
          live: %{
            "tools" => %{
              "sub" => %{"name" => "subagent", "status" => "waiting", "task_id" => "task"}
            }
          },
          inbox: []
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, "#subagent-waits") |> LazyHTML.to_tree() == []

      assert LazyHTML.query(doc, "#live-active-tools button")
             |> LazyHTML.attribute("phx-value-task-id") == ["task"]
    end
  end
end
