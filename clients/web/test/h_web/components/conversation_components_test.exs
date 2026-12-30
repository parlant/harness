defmodule HWeb.ConversationComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias HWeb.ConversationComponents

  @images (for media_type <- ["image/jpeg", "image/png", "image/webp"] do
             %{
               "type" => "image",
               "encoding" => "base64",
               "media_type" => media_type,
               "data" => Base.encode64("attachment: #{media_type}")
             }
           end)

  @rejected [
    %{
      "type" => "image",
      "encoding" => "base64",
      "media_type" => "image/svg+xml",
      "data" => "PHN2Zz4="
    },
    %{
      "type" => "image",
      "encoding" => "base64",
      "media_type" => "text/html",
      "data" => "PGgxPg=="
    },
    %{"type" => "image", "encoding" => "base64", "media_type" => "image/gif", "data" => "R0lG"},
    %{
      "type" => "image",
      "encoding" => "base64",
      "media_type" => "image/png;foo=bar",
      "data" => "AAAA"
    },
    %{
      "type" => "image",
      "encoding" => "url",
      "media_type" => "image/png",
      "data" => "https://example.org/image.png"
    },
    %{"type" => "image", "encoding" => "base64", "media_type" => "image/png", "data" => nil},
    %{"type" => "image", "encoding" => "base64", "media_type" => "image/webp", "data" => 123},
    %{"type" => "text", "encoding" => "base64", "media_type" => "image/png", "data" => "AAAA"},
    %{"type" => "image", "encoding" => "base64", "data" => "AAAA"}
  ]

  describe "entry_body/1" do
    test "renders base64 JPEG, PNG, and WebP attachments with their own MIME types" do
      for kind <- ["user", "assistant"] do
        html =
          render_component(&ConversationComponents.entry_body/1,
            entry: %{"kind" => kind, "data" => %{"content" => @images ++ @rejected}}
          )

        document = LazyHTML.from_fragment(html)
        images = LazyHTML.query(document, "img.feedback-image")

        assert LazyHTML.attribute(images, "src") ==
                 Enum.map(@images, fn image ->
                   "data:#{image["media_type"]};base64,#{image["data"]}"
                 end)

        assert LazyHTML.attribute(images, "alt") == List.duplicate("Attached screenshot", 3)
        assert LazyHTML.attribute(images, "loading") == List.duplicate("lazy", 3)
      end
    end

    test "renders legacy PNG attachments without an encoding field" do
      image = Enum.at(@images, 1) |> Map.delete("encoding")
      entry = %{"kind" => "assistant", "data" => %{"content" => [image]}}

      html = render_component(&ConversationComponents.entry_body/1, entry: entry)

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("img")
             |> LazyHTML.attribute("src") ==
               ["data:image/png;base64," <> image["data"]]

      assert ConversationComponents.message?(entry)
    end

    test "does not render unsupported or malformed attachments" do
      html =
        render_component(&ConversationComponents.entry_body/1,
          entry: %{"kind" => "user", "data" => %{"content" => @rejected}}
        )

      assert LazyHTML.from_fragment(html) |> LazyHTML.query("img") |> LazyHTML.to_tree() == []
    end
  end

  describe "entry_card/1" do
    test "renders user card with below-card toolbar, plain copy text, step id, and Edit instead of Fork" do
      entry = %{
        "id" => 12,
        "kind" => "user",
        "data" => %{"content" => "Hello **plain** prompt\nline 2"}
      }

      html =
        render_component(&ConversationComponents.entry_card/1,
          id: "entries-12",
          entry: entry,
          can_fork?: true
        )

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "article#entries-12.entry-card.entry-user") |> LazyHTML.to_tree() !=
               []

      assert LazyHTML.query(doc, ".entry-header") |> LazyHTML.to_tree() == []

      assert LazyHTML.query(doc, ".entry-user .entry-body .entry-text") |> LazyHTML.text() ==
               "Hello **plain** prompt\nline 2"

      copy_btn = LazyHTML.query(doc, ".entry-user footer.entry-toolbar button[data-copy-btn]")
      assert LazyHTML.attribute(copy_btn, "data-copy-text") == ["Hello **plain** prompt\nline 2"]
      assert LazyHTML.attribute(copy_btn, "aria-label") == ["Copy message"]

      edit_btn =
        LazyHTML.query(
          doc,
          ".entry-user footer.entry-toolbar button[phx-click='edit_entry'][phx-value-entry_id='12']"
        )

      assert LazyHTML.text(edit_btn) |> String.trim() == "Edit"
      assert LazyHTML.query(doc, "button[phx-click='fork_entry']") |> LazyHTML.to_tree() == []

      assert LazyHTML.query(doc, ".entry-user footer.entry-toolbar .entry-step-id")
             |> LazyHTML.text() == "#12"
    end

    test "renders assistant card with Markdown body, raw Markdown copy text, and status badges" do
      raw_md = "Here is **bold** text:\n\n```elixir\nIO.puts(:ok)\n```"

      aborted_entry = %{
        "id" => 15,
        "kind" => "assistant",
        "data" => %{"content" => [%{"type" => "text", "text" => raw_md}], "aborted" => true}
      }

      html =
        render_component(&ConversationComponents.entry_card/1,
          id: "entries-15",
          entry: aborted_entry,
          can_fork?: true
        )

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "article#entries-15.entry-card.entry-assistant.has-status")
             |> LazyHTML.to_tree() != []

      assert LazyHTML.query(doc, ".entry-assistant .entry-body .markdown strong")
             |> LazyHTML.text() ==
               "bold"

      copy_btn =
        LazyHTML.query(doc, ".entry-assistant footer.entry-toolbar button[data-copy-btn]")

      assert LazyHTML.attribute(copy_btn, "data-copy-text") == [raw_md]

      assert LazyHTML.query(doc, "footer.entry-toolbar .entry-status.is-warn") |> LazyHTML.text() =~
               "Aborted"

      assert LazyHTML.query(doc, "footer.entry-toolbar .entry-step-id") |> LazyHTML.text() ==
               "#15"

      failed_entry = %{
        "id" => 16,
        "kind" => "assistant",
        "data" => %{"content" => "Partial", "is_error" => true}
      }

      failed_doc =
        render_component(&ConversationComponents.entry_card/1,
          id: "entries-16",
          entry: failed_entry,
          can_fork?: false
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(failed_doc, "footer.entry-toolbar .entry-status.is-danger")
             |> LazyHTML.text() =~ "Failed"

      assert LazyHTML.query(failed_doc, "button[phx-click='fork_entry']") |> LazyHTML.to_tree() ==
               []
    end

    test "omits copy button when message has only an image and no text" do
      entry = %{
        "id" => 20,
        "kind" => "user",
        "data" => %{"content" => [Enum.at(@images, 1)]}
      }

      doc =
        render_component(&ConversationComponents.entry_card/1,
          id: "entries-20",
          entry: entry,
          can_fork?: true
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, "img.feedback-image") |> LazyHTML.to_tree() != []
      assert LazyHTML.query(doc, "button[data-copy-btn]") |> LazyHTML.to_tree() == []
    end
  end

  describe "subagent_card/1" do
    test "copies the full prompt even when the preview is truncated" do
      prompt = "Review the notes.\n  " <> String.duplicate("Long prompt. ", 20)

      doc =
        render_component(&ConversationComponents.subagent_card/1,
          id: "entry-subagent-call-15-0",
          card: %{
            title: "Check tests",
            prompt: prompt,
            status: "done",
            child_id: nil,
            entry_id: "25"
          },
          child: %{title: "Different title", attention: "running"},
          can_fork?: true
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, ".subagent-card-title") |> LazyHTML.text() == "Check tests"

      assert LazyHTML.query(doc, ".subagent-card-head .badge") |> LazyHTML.text() == "running"
      assert LazyHTML.query(doc, ".subagent-model-profile") |> LazyHTML.to_tree() == []

      preview = LazyHTML.query(doc, ".subagent-card-preview") |> LazyHTML.text()
      assert String.length(preview) == 160
      assert String.ends_with?(preview, "…")

      assert LazyHTML.query(doc, "footer [data-copy-btn]") |> LazyHTML.attribute("data-copy-text") ==
               [prompt]

      assert LazyHTML.query(doc, "footer .fork-btn") |> LazyHTML.attribute("phx-value-entry_id") ==
               ["25"]

      assert LazyHTML.query(doc, ".subagent-card a, details[open]") |> LazyHTML.to_tree() == []
    end

    test "shows the selected provider, model and thinking level when available" do
      doc =
        render_component(&ConversationComponents.subagent_card/1,
          id: "model-subagent",
          card: %{
            title: "Audit",
            prompt: "Check the UI",
            status: "running",
            child_id: nil,
            entry_id: "15",
            model: "openai/example-model",
            thinking: "high"
          },
          model_groups: %{
            "openai" => [
              %{id: "openai/example-model", name: "Example Model", provider_name: "OpenAI"}
            ]
          }
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, ".subagent-model-profile") |> LazyHTML.text() |> String.trim() ==
               "OpenAI · Example Model · High"

      assert LazyHTML.query(doc, ".subagent-card-head .badge") |> LazyHTML.text() == "running"
    end

    test "falls back to known provider prefixes when the model catalogue is unavailable" do
      doc =
        render_component(&ConversationComponents.subagent_card/1,
          id: "known-model-subagent",
          card: %{
            title: "Audit",
            prompt: "Check the UI",
            status: "done",
            child_id: nil,
            entry_id: "15",
            model: "openai_codex:gpt-5.4",
            thinking: "high"
          }
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, ".subagent-model-profile") |> LazyHTML.text() |> String.trim() ==
               "OpenAI Codex · openai_codex:gpt-5.4 · High"
    end

    test "falls back to the model identifier without guessing a provider" do
      doc =
        render_component(&ConversationComponents.subagent_card/1,
          id: "unknown-model-subagent",
          card: %{
            title: "Audit",
            prompt: "Check the UI",
            status: "done",
            child_id: nil,
            entry_id: "15",
            model: "custom/model",
            thinking: "xhigh"
          }
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, ".subagent-model-profile") |> LazyHTML.text() |> String.trim() ==
               "custom/model · Extra high"
    end
  end

  describe "live_region/1" do
    test "renders streaming assistant text with below-card live status instead of top header" do
      html =
        render_component(&ConversationComponents.live_region/1,
          live: %{"generation" => %{"message" => %{"content" => "Working on **answer**"}}},
          inbox: []
        )

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "article#live-generation.entry-card.entry-assistant.entry-live")
             |> LazyHTML.to_tree() != []

      assert LazyHTML.query(doc, "#live-generation strong") |> LazyHTML.text() == "answer"

      assert LazyHTML.query(doc, "#live-generation footer.entry-live-status") |> LazyHTML.text() =~
               "Streaming…"

      refute html =~ "assistant (live)"
    end
  end

  describe "compaction_marker/1" do
    test "starts collapsed and shows the full summary and fork action inside the disclosure" do
      doc =
        render_component(&ConversationComponents.compaction_marker/1,
          id: "entry-42",
          entry: %{
            "id" => "42",
            "kind" => "compaction",
            "data" => %{"summary" => "Saved **context**"}
          },
          can_fork?: true
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, "#entry-42-details > summary span") |> LazyHTML.text() ==
               "Compacted"

      assert LazyHTML.query(doc, "details[open]") |> LazyHTML.to_tree() == []

      assert LazyHTML.query(doc, "details .compaction-body strong") |> LazyHTML.text() ==
               "context"

      assert LazyHTML.query(doc, "details .fork-btn") |> LazyHTML.attribute("phx-value-entry_id") ==
               ["42"]

      assert LazyHTML.query(doc, ".edit-btn") |> LazyHTML.to_tree() == []
    end

    test "handles legacy or absent summaries and respects fork eligibility" do
      for data <- [%{"text" => "Legacy summary"}, %{}, %{"summary" => %{}}] do
        doc =
          render_component(&ConversationComponents.compaction_marker/1,
            id: "entry-42",
            entry: %{"id" => "42", "kind" => "compaction", "data" => data}
          )
          |> LazyHTML.from_fragment()

        expected = data["text"] || "No compaction summary available."
        assert LazyHTML.query(doc, ".compaction-body") |> LazyHTML.text() =~ expected
        assert LazyHTML.query(doc, ".fork-btn") |> LazyHTML.to_tree() == []
      end
    end
  end

  test "active slots without an abort target do not add an empty layout gap" do
    for status <- ["running", "waiting", "pending", "retrying"] do
      doc =
        render_component(&ConversationComponents.live_region/1,
          live: %{"tools" => %{"call-1" => %{"name" => "bash", "status" => status}}},
          inbox: []
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.query(doc, "#live-activity") |> LazyHTML.to_tree() != []
      assert LazyHTML.query(doc, "#live-active-tools") |> LazyHTML.to_tree() == []
    end
  end

  test "active slots with abort targets still render controls" do
    doc =
      render_component(&ConversationComponents.live_region/1,
        live: %{
          "tools" => %{"call-1" => %{"name" => "bash", "status" => "running", "task_id" => "t1"}}
        },
        inbox: []
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(doc, "#live-active-tools #abort-task-t1")
           |> LazyHTML.attribute("phx-value-task-id") == ["t1"]
  end

  describe "message?/1" do
    test "keeps assistant messages containing only a supported image visible" do
      for image <- @images do
        assert ConversationComponents.message?(%{
                 "kind" => "assistant",
                 "data" => %{"content" => [image]}
               })
      end
    end

    test "does not treat rejected images as assistant message content" do
      refute ConversationComponents.message?(%{
               "kind" => "assistant",
               "data" => %{"content" => @rejected}
             })
    end

    test "surfaces historical content-filtered empty assistant entries with provider notice" do
      entry = %{
        "kind" => "assistant",
        "data" => %{
          "content" => [],
          "tool_calls" => [],
          "finish_reason" => "content_filter",
          "provider_meta" => %{
            "finish_reason_raw" => "PROHIBITED_CONTENT",
            "finish_message" => "The model output could not be generated."
          }
        }
      }

      assert ConversationComponents.message?(entry)
      html = render_component(&ConversationComponents.entry_body/1, entry: entry)

      assert html =~
               "Output blocked by provider content filter (PROHIBITED_CONTENT): The model output could not be generated."
    end
  end
end
