defmodule H.CodeMode.ResultTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Result

  test "all live child adapters project exact public submission identifiers without inner IDs" do
    for function <- ~w(agents.wait agents.start agents.await) do
      result =
        Result.from_output(function, %{
          content: [%{"type" => "text", "text" => "public answer"}],
          details: %{
            "session_id" => "child",
            "conversation_id" => 1,
            "request_id" => "request",
            "status" => "settled",
            "private" => "hidden"
          }
        })

      assert result["value"]["session_id"] == "child"
      assert result["value"]["conversation_id"] == "1"
      assert result["value"]["request_id"] == "request"
      assert result["value"]["answer"] == "public answer"
      refute Map.has_key?(result, "task_id")
      refute inspect(result) =~ "hidden"
    end
  end

  test "live results have public content but no durable call identity" do
    result =
      Result.from_output("fs.read", %{
        content: [text("1: hello")],
        details: %{path: "notes", secret: self()},
        is_error: false,
        diagnostic: nil
      })

    assert result["value"]["content"] == "1: hello"
    assert result["function"] == "fs.read"
    refute Map.has_key?(result, "task_id")
    refute Map.has_key?(result, "entry_id")
    refute Map.has_key?(result, "label")
    refute JSON.encode!(result) =~ "secret"
  end

  test "history keeps structured matches, stringifies IDs and ignores private details" do
    entry =
      entry(%{
        "query" => "needle",
        "count" => 1,
        "matches" => [
          %{
            "id" => 9_007_199_254_740_993,
            "kind" => "message",
            "snippet" => "needle",
            "private_reasoning" => "NEVER_COPY",
            "data" => %{secret: "NEVER_COPY"}
          }
        ],
        "secret" => "NEVER_COPY",
        "private" => self()
      })

    result = Result.from_entry(task("history.search"), entry)

    assert result["value"] == %{
             "query" => "needle",
             "count" => 1,
             "matches" => [
               %{"id" => "9007199254740993", "kind" => "message", "snippet" => "needle"}
             ]
           }

    assert result["task_id"] == "9007199254740994"
    assert result["entry_id"] == "9007199254740995"
    assert result["function"] == "history.search"
    assert result["label"] == "result label"
    refute result["is_error"]
    refute result["truncated"]
    assert result["diagnostic"] == nil
    refute JSON.encode!(result) =~ "NEVER_COPY"
    assert JSON.decode!(JSON.encode!(result)) == result

    assert Enum.sort(Map.keys(result)) ==
             ~w(content diagnostic entry_id function is_error label task_id truncated value)
  end

  test "read retains formatted text rather than pretending it is raw file contents" do
    details = %{
      path: "notes.txt",
      start_line: 2,
      lines_read: 1,
      has_more: true,
      truncated_by_bytes: false,
      cwd: "/private",
      secret: "NEVER_COPY"
    }

    entry = entry(details, [text("2: hello\n\n[Truncated. Showing lines 2-2.]")])
    result = Result.from_entry(task("fs.read"), entry)

    assert result["value"] == %{
             "content" => "2: hello\n\n[Truncated. Showing lines 2-2.]",
             "metadata" => %{
               "path" => "notes.txt",
               "start_line" => 2,
               "lines_read" => 1,
               "has_more" => true,
               "truncated_by_bytes" => false
             }
           }

    assert result["truncated"]
    refute JSON.encode!(result) =~ "NEVER_COPY"
    refute JSON.encode!(result) =~ "/private"
  end

  test "bash projects actual execution metadata including errors and output references" do
    details = %{
      exit_code: 3,
      truncated: true,
      skipped_bytes: 4096,
      full_output_path: "/tmp/output",
      sanitized: true,
      reason: "timeout",
      command: "NEVER_COPY",
      environment: %{token: "NEVER_COPY"}
    }

    source = entry(details, [text("partial output"), text("Command exited with status 3")])
    source = put_in(source.data["is_error"], true)
    source = put_in(source.data["diagnostic"], "exit_code")
    result = Result.from_entry(task("exec.bash"), source)

    assert result["value"] == %{
             "exit_code" => 3,
             "truncated" => true,
             "skipped_bytes" => 4096,
             "full_output_path" => "/tmp/output",
             "sanitized" => true,
             "reason" => "timeout",
             "content" => "partial output\nCommand exited with status 3"
           }

    assert result["is_error"]
    assert result["diagnostic"] == "exit_code"
    assert result["truncated"]
    refute JSON.encode!(result) =~ "NEVER_COPY"
  end

  test "subagent exposes status and session/request pointers plus public answer only" do
    source =
      entry(
        %{
          "status" => "done",
          "child_session_id" => "child-1",
          "request_id" => "req-2",
          "child_conversation_id" => 3,
          "answer_entry_id" => 4,
          "cwd" => "/private",
          "model" => "private-model",
          "read_only" => true,
          "reasoning" => "NEVER_COPY"
        },
        [text("Public answer"), %{"type" => "thinking", "text" => "NEVER_COPY"}]
      )

    result = Result.from_entry(task("agents.wait"), source)

    assert result["value"] == %{
             "status" => "done",
             "child_session_id" => "child-1",
             "request_id" => "req-2",
             "answer" => "Public answer"
           }

    assert result["content"] == [text("Public answer")]
    assert result["truncated"]
    refute JSON.encode!(result) =~ "NEVER_COPY"
    refute JSON.encode!(result) =~ "private"
  end

  test "write and edit allowlist only their structured counts/path and edit index" do
    source =
      entry(%{
        path: "a.txt",
        bytes: 42,
        edits_applied: 2,
        index: 1,
        reason: "NEVER_COPY",
        secret: "NEVER_COPY",
        old_text: "NEVER_COPY"
      })

    assert Result.from_entry(task("fs.write"), source)["value"] == %{
             "path" => "a.txt",
             "bytes" => 42
           }

    assert Result.from_entry(task("fs.edit"), source)["value"] ==
             %{"path" => "a.txt", "edits_applied" => 2, "index" => 1}
  end

  test "signals omit arbitrary payload details and unknown functions have no structured value" do
    source =
      entry(%{
        topic: "ready",
        signal_id: 9_007_199_254_740_993,
        request_id: "wake",
        timed_out: false,
        payload: %{private: "NEVER_COPY"}
      })

    result = Result.from_entry(task("signals.wait"), source)

    assert result["value"] == %{
             "topic" => "ready",
             "signal_id" => "9007199254740993",
             "request_id" => "wake",
             "timed_out" => false
           }

    refute JSON.encode!(result) =~ "NEVER_COPY"
    assert Result.from_entry(task("unknown"), source)["value"] == nil
  end

  test "image bytes and nested source URLs never enter reducer content" do
    bytes = String.duplicate("IMAGE_SECRET_BYTES", 100_000)

    image = %{
      "type" => "image",
      "mime_type" => "image/png",
      "data" => bytes,
      "source" => %{"url" => "NEVER_COPY"}
    }

    source = entry(%{path: "picture.png", mime_type: "image/png", bytes: 100}, [image])
    result = Result.from_entry(task("fs.read"), source)
    assert result["truncated"]
    assert result["entry_id"] == "9007199254740995"

    assert result["value"]["metadata"] == %{
             "path" => "picture.png",
             "mime_type" => "image/png",
             "bytes" => 100
           }

    assert [%{"type" => "text", "text" => notice}] = result["content"]
    assert notice =~ "Image bytes are not available"
    assert byte_size(JSON.encode!(result)) < 1024
    refute JSON.encode!(result) =~ "IMAGE_SECRET_BYTES"
    refute JSON.encode!(result) =~ "NEVER_COPY"
    assert hd(source.data["content"])["data"] == bytes
  end

  test "oversized text or details replace value and content but preserve identity and errors" do
    for {function, details, content} <- [
          {"fs.read", %{}, [text(String.duplicate("é", 20_000))]},
          {"history.search", %{"query" => String.duplicate("x", 33_000)}, []},
          {"history.search", %{"matches" => [%{"snippet" => String.duplicate("x", 33_000)}]}, []},
          {"fs.read", %{"path" => String.duplicate("x", 33_000)}, []},
          {"exec.bash", %{}, [text(String.duplicate(<<0>>, 6000))]},
          {"unknown", %{}, List.duplicate(text("small"), 257)},
          {"history.search", %{"matches" => List.duplicate(%{"id" => 1}, 101)}, []}
        ] do
      source = entry(details, content)
      source = put_in(source.data["is_error"], true)
      source = put_in(source.data["diagnostic"], "interrupted")
      result = Result.from_entry(task(function), source)
      assert result["truncated"]
      assert result["value"] == nil
      assert result["is_error"]
      assert result["diagnostic"] == "interrupted"
      assert result["task_id"] == "9007199254740994"
      assert result["entry_id"] == "9007199254740995"
      assert result["function"] == function
      assert result["label"] == "result label"
      assert [%{"type" => "text", "text" => notice}] = result["content"]
      assert notice =~ "truncated"
      assert byte_size(JSON.encode!(result)) <= 32_768
    end
  end

  test "compact JSON size includes the full envelope, duplicated text and escapes at exact boundary" do
    child = task("unknown")
    overhead = Result.from_entry(child, entry(%{}, [text("")])) |> JSON.encode!() |> byte_size()
    source = entry(%{}, [text(String.duplicate("x", 32_768 - overhead))])
    result = Result.from_entry(child, source)
    refute result["truncated"]
    assert byte_size(JSON.encode!(result)) == 32_768

    source =
      update_in(source.data["content"], fn [block] ->
        [Map.update!(block, "text", &(&1 <> "x"))]
      end)

    assert Result.from_entry(child, source)["truncated"]

    # Each read string appears in both content and value.content.
    result = Result.from_entry(task("fs.read"), entry(%{}, [text(String.duplicate("x", 17_000))]))
    assert result["truncated"]
    assert result["value"] == nil
  end

  test "malformed allowed fields cannot smuggle runtime objects, nested secrets or unsafe numbers" do
    for value <- [
          self(),
          make_ref(),
          fn -> :secret end,
          %URI{path: "NEVER_COPY"},
          %{secret: "NEVER_COPY"},
          ["NEVER_COPY"],
          <<255>>,
          :private
        ] do
      source = entry(%{path: value, bytes: value})
      result = Result.from_entry(task("fs.write"), source)
      assert result["value"] == %{"path" => nil, "bytes" => nil}
      assert JSON.decode!(JSON.encode!(result)) == result
      refute JSON.encode!(result) =~ "NEVER_COPY"
    end

    assert Result.from_entry(task("fs.write"), entry(%{bytes: 9_007_199_254_740_992}))["value"] ==
             %{"bytes" => nil}

    source =
      entry(%{}, [
        %{"type" => "reasoning", "text" => "NEVER_COPY"},
        %{"type" => "text", "text" => "public", "private" => "NEVER_COPY"}
      ])

    assert Result.from_entry(task("fs.read"), source)["content"] == [text("public")]

    for content <- [[text("a") | :bad_tail], self(), [%URI{}]] do
      result = Result.from_entry(task("fs.read"), entry(%{}, content))
      assert result["truncated"]
      assert result["value"] == nil
    end
  end

  test "supports atom/string boundary maps and rejects malformed envelope metadata safely" do
    child = %{"id" => "task-string", "checkpoint" => %{function: "fs.read", label: "label"}}

    source = %{
      "id" => "entry-string",
      "data" => %{
        content: [%{type: "text", text: "hello"}],
        details: %{path: "a"},
        is_error: false
      }
    }

    result = Result.from_entry(child, source)
    assert result["task_id"] == "task-string"
    assert result["entry_id"] == "entry-string"
    assert result["value"] == %{"content" => "hello", "metadata" => %{"path" => "a"}}

    child = %{
      id: self(),
      checkpoint: %{"function" => fn -> nil end, "label" => String.duplicate("x", 50000)}
    }

    source = %{id: "entry-ref", data: %{"diagnostic" => %{secret: "NEVER_COPY"}, "content" => []}}
    result = Result.from_entry(child, source)
    assert result["task_id"] == nil
    assert result["entry_id"] == "entry-ref"
    assert result["label"] == nil
    assert result["function"] == nil
    assert result["diagnostic"] == nil
    assert byte_size(JSON.encode!(result)) <= 32_768
  end

  defp task(function),
    do: %{
      id: 9_007_199_254_740_994,
      checkpoint: %{"function" => function, "label" => "result label"}
    }

  defp entry(details, content \\ [text("public output")]) do
    %H.Entry{
      id: 9_007_199_254_740_995,
      conversation_id: 1,
      kind: "code_result",
      data: %{
        "content" => content,
        "details" => details,
        "is_error" => false,
        "diagnostic" => nil,
        "reasoning" => "NEVER_COPY",
        "private" => "NEVER_COPY"
      }
    }
  end

  defp text(text), do: %{"type" => "text", "text" => text}
end
