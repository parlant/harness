defmodule H.DocumentTest do
  use ExUnit.Case, async: true

  alias H.{Document, Storage}

  describe "apply_op/2 and apply_ops/2" do
    test "supports replace, r, set, append_text, and delete" do
      assert %{"b" => 2} == Document.apply_ops(%{"a" => 1}, [["replace", %{"b" => 2}]])
      assert %{"c" => 3} == Document.apply_ops(%{"a" => 1}, [["r", %{"c" => 3}]])

      doc0 = %{"run" => %{"turns" => 1}, "items" => ["x", "y"]}

      doc1 =
        Document.apply_ops(doc0, [
          ["set", ["run", "turns"], 2],
          ["set", ["generation", "message", "role"], "assistant"],
          ["set", ["items", 1], "z"]
        ])

      assert doc0["run"]["turns"] == 1
      assert doc0["generation"] == nil
      assert doc1["run"]["turns"] == 2
      assert doc1["generation"]["message"]["role"] == "assistant"
      assert doc1["items"] == ["x", "z"]

      doc2 =
        Document.apply_ops(doc1, [
          ["append_text", ["generation", "message", "text"], "Hello"],
          ["append_text", ["generation", "message", "text"], " world"]
        ])

      assert doc2["generation"]["message"]["text"] == "Hello world"

      doc3 =
        Document.apply_ops(doc2, [
          ["delete", ["generation", "message", "role"]],
          ["delete", ["items", 0]],
          ["delete", ["missing", "nested"]]
        ])

      refute Map.has_key?(doc3["generation"]["message"], "role")
      assert doc3["items"] == ["z"]
    end

    test "mutation helpers return {new_doc, delta_ops}" do
      {doc, ops1} = Document.set(%{}, ["a", "b"], 42)
      assert doc == %{"a" => %{"b" => 42}}
      assert ops1 == [["set", ["a", "b"], 42]]

      {doc2, ops2} = Document.append_text(doc, ["a", "text"], "hi")
      assert doc2["a"]["text"] == "hi"
      assert ops2 == [["append_text", ["a", "text"], "hi"]]

      {doc3, ops3} = Document.delete(doc2, ["a", "b"])
      assert doc3 == %{"a" => %{"text" => "hi"}}
      assert ops3 == [["delete", ["a", "b"]]]
    end
  end

  describe "configure_agent/2 and accumulate_usage/2" do
    test "updates only known agent fields and emits set ops" do
      agent = Document.initial("agent")

      {updated, ops} =
        Document.configure_agent(agent, %{
          model: "fake:coder",
          thinking: "high",
          ignored: "nope"
        })

      assert updated["model"] == "fake:coder"
      assert updated["thinking"] == "high"
      assert updated["tools"] == ["read", "write", "edit", "bash", "search_history", "workspace"]

      assert ops == [
               ["set", ["model"], "fake:coder"],
               ["set", ["thinking"], "high"]
             ]
    end

    test "accumulates usage counters and cost" do
      usage0 = Document.initial("usage")

      {usage1, ops1} =
        Document.accumulate_usage(usage0, %{
          input_tokens: 100,
          output_tokens: 40,
          cost: 0.0025
        })

      assert Map.take(usage1, ~w(input_tokens output_tokens total_tokens cost)) == %{
               "input_tokens" => 100,
               "output_tokens" => 40,
               "total_tokens" => 140,
               "cost" => 0.0025
             }

      assert usage1["unknown_price_count"] == 1
      assert usage1["coverage_incomplete"]

      assert ops1 == [["replace", usage1]]

      {usage2, _} =
        Document.accumulate_usage(usage1, %{
          "input_tokens" => 50,
          "output_tokens" => 10,
          "total_tokens" => 60,
          "cost" => 0.001
        })

      assert Map.take(usage2, ~w(input_tokens output_tokens total_tokens cost)) == %{
               "input_tokens" => 150,
               "output_tokens" => 50,
               "total_tokens" => 200,
               "cost" => 0.0035
             }

      assert usage2["unknown_price_count"] == 2
    end

    test "flags failed attempts separately without inventing billed tokens or dollars" do
      initial = Document.initial("usage")
      {flagged, ops} = Document.mark_unaccounted_attempt(initial)
      assert flagged["unaccounted_attempt_count"] == 1
      assert flagged["coverage_incomplete"]
      assert flagged["input_tokens"] == 0
      assert flagged["cost"] == 0.0
      assert ops == [["replace", flagged]]
      {again, _} = Document.mark_unaccounted_attempt(flagged)
      assert again["unaccounted_attempt_count"] == 2
    end

    test "preserves reported cache and pricing coverage without adding cache to input" do
      initial = Document.initial("usage")

      {priced, _} =
        Document.accumulate_usage(initial, %{
          input_tokens: 100,
          output_tokens: 5,
          cache_read_tokens: 80,
          cache_write_tokens: 10,
          input_includes_cached: true,
          usage_reported: %{cache_read: true, cache_write: true},
          pricing: %{status: :priced, currency: "USD", total: 0.02}
        })

      assert priced["input_tokens"] == 100
      assert priced["cache_read_tokens"] == 80
      assert priced["cache_write_tokens"] == 10
      assert priced["cache_read_known_count"] == 1
      assert priced["priced_count"] == 1
      assert priced["priced_cost"] == 0.02
      assert priced["reported_cost"] == 0.0
      refute priced["coverage_incomplete"]

      {reported, _} =
        Document.accumulate_usage(priced, %{
          input_tokens: 20,
          cache_read_tokens: 0,
          pricing: %{status: :reported, currency: "USD", total: 0.0}
        })

      assert reported["reported_count"] == 1
      assert reported["reported_cost"] == 0.0
      assert reported["cache_read_known_count"] == 2
      assert reported["cache_write_known_count"] == 1
      assert reported["input_tokens"] == 120
      assert reported["cost"] == 0.02
      assert reported["coverage_incomplete"]

      {flagged, _} = Document.mark_unaccounted_attempt(reported)

      {after_failure, _} =
        Document.accumulate_usage(flagged, %{
          input_tokens: 3,
          output_tokens: 2,
          usage_reported: %{input: true, output: true, cache_read: false},
          cache_read_tokens: 0,
          cache_write_tokens: 0,
          pricing: %{status: :priced, currency: "USD", total: 0.01}
        })

      assert after_failure["unaccounted_attempt_count"] == 1
      assert after_failure["cache_read_known_count"] == 2
      assert after_failure["cache_write_known_count"] == 1
      assert after_failure["coverage_incomplete"]

      {missing, _} = Document.accumulate_usage(after_failure, %{})
      assert missing["missing_usage_count"] == 1
      assert missing["coverage_incomplete"]
      assert missing["usage_count"] == 4

      {legacy, _} =
        Document.accumulate_usage(%{"input_tokens" => 10, "cost" => 1.0}, %{
          input_tokens: 10,
          pricing: %{status: :priced, currency: "USD", total: 0.1}
        })

      assert legacy["coverage_incomplete"]
      assert legacy["cost"] == 1.1
    end

    test "normalized omitted counters remain missing even when normalization fills zero" do
      {usage, _} =
        Document.accumulate_usage(Document.initial("usage"), %{
          input_tokens: 0,
          output_tokens: 0,
          cache_read_tokens: 0,
          cache_write_tokens: 0,
          usage_reported: %{input: false, output: false},
          pricing: %{status: :unknown}
        })

      assert usage["missing_usage_count"] == 1
      assert usage["cache_read_known_count"] == 0
      assert usage["cache_write_known_count"] == 0
      assert usage["coverage_incomplete"]
    end

    test "non-USD and invalid pricing never enter priced USD subtotals" do
      {usage, _} =
        Document.accumulate_usage(Document.initial("usage"), %{
          input_tokens: 5,
          output_tokens: 2,
          pricing: %{status: :priced, currency: "EUR", total: 0.2}
        })

      {usage, _} =
        Document.accumulate_usage(usage, %{
          input_tokens: 5,
          output_tokens: 2,
          pricing: %{status: :priced, currency: "USD", total: -0.2}
        })

      assert usage["priced_cost"] == 0.0
      assert usage["unknown_price_count"] == 2
      assert usage["coverage_incomplete"]
    end
  end

  describe "fork_docs/4" do
    test "uses as_of_seq for agent and resets live, inbox, and usage to initial" do
      {:ok, store} = Storage.open(H.Storage.Memory, session_id: "doc-test", cwd: "/tmp/work")

      agent_v1 = Map.put(Document.initial("agent"), "model", "model-v1")
      agent_v2 = Map.put(Document.initial("agent"), "model", "model-v2")
      dirty_live = %{"run" => %{"task_id" => "99", "turns" => 3}}
      dirty_inbox = [%{"text" => "queued"}]

      dirty_usage = %{
        "input_tokens" => 500,
        "output_tokens" => 100,
        "total_tokens" => 600,
        "cost" => 0.1
      }

      {:ok, %{seqs: [seq1]}, store} =
        Storage.commit(store, [
          [
            {:put_doc, {:conversation, 1, "agent"}, Document.wrap("agent", agent_v1)},
            {:append_entry, %{id: 2, conversation_id: 1, kind: "user", data: %{"text" => "hi"}}}
          ]
        ])

      {:ok, %{seqs: [_seq2]}, store} =
        Storage.commit(store, [
          [
            {:put_doc, {:conversation, 1, "agent"}, Document.wrap("agent", agent_v2)},
            {:put_doc, {:conversation, 1, "live"}, Document.wrap("live", dirty_live)},
            {:put_doc, {:conversation, 1, "inbox"}, Document.wrap("inbox", dirty_inbox)},
            {:put_doc, {:conversation, 1, "usage"}, Document.wrap("usage", dirty_usage)},
            {:append_entry,
             %{id: 3, conversation_id: 1, kind: "user", data: %{"text" => "later"}}}
          ]
        ])

      assert {:ok, forked, _store} = Document.fork_docs(store, 1, seq1)
      assert forked["agent"]["model"] == "model-v1"
      assert forked["live"] == %{}
      assert forked["inbox"] == []
      assert forked["usage"] == Document.initial("usage")
    end
  end
end
