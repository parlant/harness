defmodule H.Session.ContextSummaryTest do
  use ExUnit.Case, async: true

  alias H.Session.ContextSummary

  describe "build/2" do
    test "summarizes current ask, latest reply, and recent tool activity into one bounded markdown paragraph" do
      entries = [
        %{
          id: 1,
          kind: "user",
          data: %{"content" => "Investigate slow session load"},
          created_at: 100
        },
        %{
          id: 2,
          kind: "assistant",
          data: %{
            "content" => [%{"type" => "text", "text" => "Checking storage and catalog timings."}],
            "tool_calls" => [%{"id" => "c1", "name" => "read", "arguments" => "{}"}]
          },
          created_at: 200
        },
        %{
          id: 3,
          kind: "tool_result",
          data: %{"name" => "read", "content" => "ok"},
          created_at: 300
        },
        %{
          id: 4,
          kind: "assistant",
          data: %{
            "content" => [],
            "tool_calls" => [%{"id" => "c2", "name" => "bash", "arguments" => "{}"}]
          },
          created_at: 400
        }
      ]

      summary = ContextSummary.build(entries)
      assert summary["markdown"] =~ "**Current ask:** Investigate slow session load"
      assert summary["markdown"] =~ "**Latest reply:** Checking storage and catalog timings."
      assert summary["markdown"] =~ "**Recent work:** 1 tool step since last message"
      assert summary["markdown"] =~ "`bash`"
      assert summary["last_user"]["entry_id"] == "1"
      assert summary["last_assistant"]["entry_id"] == "2"
    end

    test "resets tool_calls_since_message when a new assistant prose reply arrives" do
      first =
        ContextSummary.build([
          %{id: 1, kind: "user", data: %{"content" => "Run tests"}},
          %{
            id: 2,
            kind: "assistant",
            data: %{"content" => [], "tool_calls" => [%{"id" => "c1", "name" => "bash"}]}
          }
        ])

      assert first["tool_calls_since_message"] == 1

      next =
        ContextSummary.build(
          [%{id: 3, kind: "assistant", data: %{"content" => "All tests pass."}}],
          first
        )

      assert next["tool_calls_since_message"] == 0
      assert next["markdown"] =~ "**Latest reply:** All tests pass."
      refute next["markdown"] =~ "since last message"
    end
  end

  describe "visible_message?/1" do
    test "distinguishes prose user/assistant messages from tool-only assistant steps and tool results" do
      assert ContextSummary.visible_message?(%{kind: "user", data: %{"content" => "hi"}})
      assert ContextSummary.visible_message?(%{kind: "assistant", data: %{"content" => "hello"}})

      refute ContextSummary.visible_message?(%{
               kind: "assistant",
               data: %{"content" => [], "tool_calls" => [%{"name" => "bash"}]}
             })

      refute ContextSummary.visible_message?(%{
               kind: "tool_result",
               data: %{"name" => "bash", "content" => "out"}
             })
    end
  end
end
