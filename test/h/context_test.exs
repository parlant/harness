defmodule H.ContextTest do
  use ExUnit.Case, async: true

  alias H.Context
  alias ReqLLM.Message.{ContentPart, ReasoningDetails}

  describe "build_request/3" do
    test "places leading system baseline first and omits aborted assistant entries" do
      agent = %{
        model: "anthropic:claude-sonnet-4-5",
        thinking: :high,
        system_prompt: "You are H.",
        instructions: "Be concise.",
        tools: ["read"]
      }

      entries = [
        %{id: 1, kind: "user", data: %{text: "Hello"}},
        %{id: 2, kind: "assistant", data: %{aborted: true, text: "Partial crashed output"}},
        %{
          id: 3,
          kind: "assistant",
          data: %{
            "aborted" => false,
            "content" => [%{"type" => "text", "text" => "Hi there!"}]
          }
        }
      ]

      tool_specs = [
        %{
          name: "read",
          description: "Read file",
          parameters_schema: %{"type" => "object", "properties" => %{}}
        },
        %{
          name: "write",
          description: "Write file",
          parameters_schema: %{"type" => "object", "properties" => %{}}
        }
      ]

      req = Context.build_request(entries, agent, tool_specs)

      assert req.model == "anthropic:claude-sonnet-4-5"
      assert req.thinking == :high
      assert Enum.map(req.tools, & &1.name) == ["read"]

      assert [
               %{role: "system", content: [%{type: "text", text: "You are H.\n\nBe concise."}]},
               %{role: "user", content: [%{type: "text", text: "Hello"}]},
               %{role: "assistant", content: [%{type: "text", text: "Hi there!"}], tool_calls: []}
             ] = req.messages
    end

    test "applies compaction head cut with kept_from_id and reset head cut with handoff" do
      agent = %{model: "openai:gpt-4o", system_prompt: "Sys"}

      compacted_entries = [
        %{id: 1, kind: "user", data: %{text: "Old 1"}},
        %{id: 2, kind: "assistant", data: %{text: "Old 2"}},
        %{id: 3, kind: "user", data: %{text: "Kept 3"}},
        %{id: 4, kind: "compaction", data: %{summary: "Summary of 1-2", kept_from_id: 3}},
        %{id: 5, kind: "assistant", data: %{text: "After compaction"}}
      ]

      compacted_req = Context.build_request(compacted_entries, agent)

      assert [
               %{role: "system"},
               %{role: "user", content: [%{type: "text", text: "Summary of 1-2"}]},
               %{role: "user", content: [%{type: "text", text: "Kept 3"}]},
               %{role: "assistant", content: [%{type: "text", text: "After compaction"}]}
             ] = compacted_req.messages

      reset_entries =
        compacted_entries ++
          [
            %{id: 6, kind: "reset", data: %{handoff: "Fresh start note"}},
            %{id: 7, kind: "user", data: %{text: "New task"}}
          ]

      reset_req = Context.build_request(reset_entries, agent)

      assert [
               %{role: "system"},
               %{role: "user", content: [%{type: "text", text: "Fresh start note"}]},
               %{role: "user", content: [%{type: "text", text: "New task"}]}
             ] = reset_req.messages
    end

    test "keeps pi custom messages and branch summaries as historical user context" do
      entries = [
        %{kind: "system", data: %{"content" => "Custom context", "custom_type" => "test"}},
        %{
          kind: "system",
          data: %{"text" => "Earlier branch", "source_data" => %{"type" => "branch_summary"}}
        },
        %{
          kind: "system",
          data: %{"archive_fragment" => 1, "text" => "Historical JSON fragment"}
        },
        %{kind: "system", data: %{"text" => "Native instruction"}}
      ]

      assert %{
               messages: [
                 %{role: "user", content: [%{text: "Custom context"}]},
                 %{role: "user", content: [%{text: "Earlier branch"}]},
                 %{role: "system", content: [%{text: "Native instruction"}]}
               ]
             } = Context.build_request(entries, %{})
    end

    test "injects synthetic interrupted tool_result when fork leaves tool_calls unpaired" do
      agent = %{model: "anthropic:claude-sonnet-4-5"}

      entries = [
        %{id: 1, kind: "user", data: %{text: "Check files"}},
        %{
          id: 2,
          kind: "assistant",
          data: %{
            content: [%{type: "text", text: "Checking..."}],
            tool_calls: [
              %{id: "call_1", name: "read", arguments: %{"path" => "a.ex"}},
              %{id: "call_2", name: "bash", arguments: %{"command" => "ls"}}
            ]
          }
        },
        %{
          id: 3,
          kind: "tool_result",
          data: %{tool_call_id: "call_1", name: "read", content: "ok", is_error: false}
        },
        %{id: 4, kind: "user", data: %{text: "Actually do something else"}}
      ]

      req = Context.build_request(entries, agent)

      assert [
               %{role: "user"},
               %{role: "assistant", tool_calls: [%{id: "call_1"}, %{id: "call_2"}]},
               %{role: "tool", tool_call_id: "call_1", name: "read", is_error: false},
               %{
                 role: "tool",
                 tool_call_id: "call_2",
                 name: "bash",
                 is_error: true,
                 content: [%{type: "text", text: "Tool call interrupted by conversation fork."}]
               },
               %{role: "user", content: [%{type: "text", text: "Actually do something else"}]}
             ] = req.messages
    end

    test "restores only matching Gemini tool-call signatures from committed provider history" do
      history = [
        %{
          "functionCall" => %{
            "id" => "call_1",
            "name" => "read",
            "args" => %{"path" => "a.ex"}
          },
          "thoughtSignature" => "real-sig-1"
        },
        %{"text" => ""}
      ]

      assistant = %{
        id: 2,
        kind: "assistant",
        data: %{
          "content" => [],
          "tool_calls" => [
            %{"id" => "call_1", "name" => "read", "arguments" => %{"path" => "a.ex"}}
          ],
          "provider_meta" => %{
            "model" => "gemini-4-carbon",
            "google_tool_history" => history
          }
        }
      }

      entries = [
        %{id: 1, kind: "user", data: %{text: "Read a.ex"}},
        assistant,
        %{
          id: 3,
          kind: "tool_result",
          data: %{tool_call_id: "call_1", name: "read", content: "ok"}
        }
      ]

      request = Context.build_request(entries, %{model: "google:gemini-4-carbon"})
      {context, []} = Context.to_req_llm(request)

      [%{role: :assistant, tool_calls: [call]}] =
        Enum.filter(context.messages, &(&1.role == :assistant))

      assert ReqLLM.ToolCall.metadata(call)[:thought_signature] == "real-sig-1"

      {:ok, model} = H.Provider.ReqLLM.Catalog.resolve_model("google:gemini-4-carbon")

      wire_request =
        Req.new(method: :post, url: "https://example.com/offline")
        |> Map.put(:options, %{
          operation: :chat,
          model: model.id,
          model_struct: model,
          context: context,
          stream: true
        })
        |> ReqLLM.Providers.Google.encode_body()

      assert %{contents: [%{role: "user"}, %{parts: [part]}, %{role: "user"}]} =
               wire_request.options[:json]

      assert part.thoughtSignature == "real-sig-1"
      assert part.functionCall == %{name: "read", args: %{"path" => "a.ex"}}

      refute Map.has_key?(
               hd(Enum.filter(context.messages, &(&1.role == :assistant))).metadata,
               "google_tool_history"
             )

      mismatches = [
        Map.put(assistant.data, "tool_calls", [
          %{"id" => "call_1", "name" => "read", "arguments" => %{"path" => "b.ex"}}
        ]),
        Map.put(
          assistant.data,
          "provider_meta",
          Map.put(assistant.data["provider_meta"], "model", "gemini-3-pro")
        ),
        Map.put(
          assistant.data,
          "provider_meta",
          Map.put(assistant.data["provider_meta"], "google_tool_history", [
            Map.put(hd(history), "thoughtSignature", "not a signature!")
          ])
        )
      ]

      for data <- mismatches do
        request =
          Context.build_request([Map.put(assistant, :data, data)], %{
            model: "google:gemini-4-carbon"
          })

        {context, []} = Context.to_req_llm(request)

        [%{role: :assistant, tool_calls: [call]}] =
          Enum.filter(context.messages, &(&1.role == :assistant))

        assert ReqLLM.ToolCall.metadata(call)[:thought_signature] == nil
      end

      request = Context.build_request(entries, %{model: "openai:gpt-5.4"})
      {context, []} = Context.to_req_llm(request)

      [%{role: :assistant, tool_calls: [call]}] =
        Enum.filter(context.messages, &(&1.role == :assistant))

      assert ReqLLM.ToolCall.metadata(call)[:thought_signature] == nil
    end

    test "does not restore a signed write call when saved arguments were redacted" do
      entries = [
        %{
          id: 1,
          kind: "assistant",
          data: %{
            "tool_calls" => [
              %{"id" => "call_1", "name" => "write", "arguments" => %{"content" => "real text"}}
            ],
            "provider_meta" => %{
              "model" => "gemini-4-carbon",
              "google_tool_history" => [
                %{
                  "functionCall" => %{
                    "id" => "call_1",
                    "name" => "write",
                    "args" => %{"content" => "[REDACTED]"}
                  },
                  "thoughtSignature" => "real-sig-1"
                }
              ]
            }
          }
        }
      ]

      request = Context.build_request(entries, %{model: "google:gemini-4-carbon"})
      {context, []} = Context.to_req_llm(request)

      [%{role: :assistant, tool_calls: [call]}] =
        Enum.filter(context.messages, &(&1.role == :assistant))

      assert ReqLLM.ToolCall.metadata(call)[:thought_signature] == nil
    end

    test "injects synthetic tool_result at end of entries when forked right after tool call" do
      agent = %{model: "anthropic:claude-sonnet-4-5"}

      entries = [
        %{id: 1, kind: "user", data: %{text: "Run tool"}},
        %{
          id: 2,
          kind: "assistant",
          data: %{
            content: [],
            tool_calls: [%{id: "call_99", name: "edit", arguments: %{"path" => "x.ex"}}]
          }
        }
      ]

      req = Context.build_request(entries, agent)

      assert [
               %{role: "user"},
               %{role: "assistant", tool_calls: [%{id: "call_99"}]},
               %{
                 role: "tool",
                 tool_call_id: "call_99",
                 name: "edit",
                 is_error: true,
                 content: [%{type: "text", text: "Tool call interrupted by conversation fork."}]
               }
             ] = req.messages
    end

    test "preserves thinking signatures, provider_meta, image blocks, and tool_calls" do
      agent = %{model: "anthropic:claude-sonnet-4-5"}

      entries = [
        %{
          id: 1,
          kind: "user",
          data: %{
            content: [
              %{type: "text", text: "Look at this"},
              %{type: "image", data: <<1, 2, 3>>, media_type: "image/png"}
            ]
          }
        },
        %{
          id: 2,
          kind: "assistant",
          data: %{
            content: [
              %{
                type: "thinking",
                text: "Let me inspect",
                signature: "sig-xyz",
                provider_meta: %{provider: :anthropic, format: "anthropic-v1"}
              },
              %{type: "text", text: "I see an image."}
            ],
            tool_calls: [%{id: "tc_1", name: "tag", arguments: %{"label" => "chart"}}]
          }
        },
        %{
          id: 3,
          kind: "tool_result",
          data: %{tool_call_id: "tc_1", name: "tag", content: "tagged"}
        }
      ]

      req = Context.build_request(entries, agent)

      assert [
               %{
                 role: "user",
                 content: [
                   %{type: "text", text: "Look at this"},
                   %{type: "image", data: <<1, 2, 3>>, media_type: "image/png"}
                 ]
               },
               %{
                 role: "assistant",
                 content: [
                   %{
                     type: "thinking",
                     text: "Let me inspect",
                     signature: "sig-xyz",
                     provider_meta: %{provider: :anthropic, format: "anthropic-v1"}
                   },
                   %{type: "text", text: "I see an image."}
                 ],
                 tool_calls: [%{id: "tc_1", name: "tag", arguments: %{"label" => "chart"}}]
               },
               %{role: "tool", tool_call_id: "tc_1", name: "tag"}
             ] = req.messages
    end

    test "projects included user_shell entries and omits excluded ones" do
      agent = %{model: "anthropic:claude-sonnet-4-5"}

      entries = [
        %{id: 1, kind: "user", data: %{text: "Start"}},
        %{
          id: 2,
          kind: "user_shell",
          data: %{
            "command" => "echo SECRET_EXCLUDED",
            "output" => "SECRET_OUTPUT",
            "exit_code" => 0,
            "cancelled" => false,
            "truncated" => false,
            "full_output_path" => "/tmp/secret-excluded.log",
            "include_in_context" => false
          }
        },
        %{
          id: 3,
          kind: "user_shell",
          data: %{
            "command" => "git status",
            "output" => "clean\n",
            "exit_code" => 0,
            "cancelled" => false,
            "truncated" => false,
            "include_in_context" => true
          }
        },
        %{
          id: 4,
          kind: "user_shell",
          data: %{
            "command" => "make test",
            "output" => "failed line",
            "exit_code" => 2,
            "cancelled" => false,
            "truncated" => true,
            "skipped_bytes" => 512,
            "full_output_path" => "/tmp/make.log",
            "include_in_context" => true
          }
        },
        %{
          id: 5,
          kind: "user_shell",
          data: %{
            "command" => "sleep 30",
            "output" => "",
            "exit_code" => nil,
            "cancelled" => true,
            "truncated" => false,
            "include_in_context" => true
          }
        },
        %{
          id: 6,
          kind: "user_shell",
          data: %{
            "command" => "deploy",
            "output" => "partial",
            "exit_code" => nil,
            "cancelled" => false,
            "diagnostic" => "interrupted",
            "include_in_context" => true
          }
        },
        %{
          id: 7,
          kind: "user_shell",
          data: %{
            "command" => "missing_flag",
            "output" => "SHOULD_NOT_LEAK"
          }
        }
      ]

      req = Context.build_request(entries, agent)

      assert [
               %{role: "user", content: [%{type: "text", text: "Start"}]},
               %{
                 role: "user",
                 content: [%{type: "text", text: "Ran `git status`\n```\nclean\n\n```"}]
               },
               %{
                 role: "user",
                 content: [
                   %{
                     type: "text",
                     text:
                       "Ran `make test`\n```\nfailed line\n```\n\nCommand exited with code 2\n\n[Output truncated: 512 bytes omitted. Full output: /tmp/make.log]"
                   }
                 ]
               },
               %{
                 role: "user",
                 content: [
                   %{type: "text", text: "Ran `sleep 30`\n(no output)\n\n(command cancelled)"}
                 ]
               },
               %{
                 role: "user",
                 content: [
                   %{
                     type: "text",
                     text: "Ran `deploy`\n```\npartial\n```\n\n(command interrupted)"
                   }
                 ]
               }
             ] = req.messages

      rendered =
        req.messages
        |> Enum.flat_map(& &1.content)
        |> Enum.map(& &1.text)
        |> Enum.join("\n")

      refute rendered =~ "SECRET_EXCLUDED"
      refute rendered =~ "SECRET_OUTPUT"
      refute rendered =~ "secret-excluded.log"
      refute rendered =~ "missing_flag"
      refute rendered =~ "SHOULD_NOT_LEAK"
    end

    test "omits historical empty or content-filtered assistant entries without visible output or tool calls" do
      entries = [
        %{id: 1, kind: "user", data: %{text: "First prompt"}},
        %{
          id: 2,
          kind: "assistant",
          data: %{
            "content" => [],
            "tool_calls" => [],
            "finish_reason" => "content_filter",
            "provider_meta" => %{"finish_reason_raw" => "PROHIBITED_CONTENT"}
          }
        },
        %{
          id: 3,
          kind: "assistant",
          data: %{
            "content" => [%{"type" => "thinking", "text" => "only internal thinking"}],
            "tool_calls" => [],
            "finish_reason" => "stop"
          }
        },
        %{id: 4, kind: "user", data: %{text: "Follow-up prompt"}}
      ]

      req = Context.build_request(entries, %{model: "google:gemini-4-carbon"})

      assert [
               %{role: "user", content: [%{type: "text", text: "First prompt"}]},
               %{role: "user", content: [%{type: "text", text: "Follow-up prompt"}]}
             ] = req.messages

      assert Enum.all?(Enum.slice(entries, 1, 2), &Context.aborted_assistant?/1)
    end
  end

  describe "to_req_llm/1" do
    test "encodes pi compound IDs as distinct bounded call IDs and keeps outputs paired" do
      prefix = "call_" <> String.duplicate("a", 39)
      first = prefix <> "|fc_" <> String.duplicate("b", 43)
      second = prefix <> "|fc_" <> String.duplicate("c", 43)
      assert byte_size(first) == 91

      historical = [
        %{
          kind: "assistant",
          data: %{
            "role" => "assistant",
            "api" => "openai-codex-responses",
            "tool_calls" => [
              %{"id" => first, "name" => "read", "arguments" => %{"path" => "one"}},
              %{"id" => second, "name" => "read", "arguments" => %{"path" => "two"}}
            ]
          }
        },
        %{
          kind: "system",
          data: %{"text" => "pi: model_change", "source_data" => %{"type" => "model_change"}}
        },
        %{
          kind: "system",
          data: %{"role" => "system", "content" => "Previous harness instructions"}
        },
        %{kind: "tool_result", data: %{"tool_call_id" => first, "content" => "first result"}},
        %{kind: "tool_result", data: %{"tool_call_id" => first, "content" => "duplicate result"}},
        %{kind: "tool_result", data: %{"tool_call_id" => "orphan", "content" => "orphan result"}},
        %{
          kind: "assistant",
          data: %{
            "role" => "assistant",
            "api" => "openai-codex-responses",
            "finish_reason" => "error"
          }
        },
        %{kind: "user", data: %{text: "Continue"}}
      ]

      request = Context.build_request(historical, %{})
      assert [%{tool_calls: [%{id: ^first}, %{id: ^second}]} | _] = request.messages
      {ctx, []} = Context.to_req_llm(request)
      assert {^ctx, []} = Context.to_req_llm(request)

      assert [
               %{"type" => "function_call", "call_id" => a, "arguments" => ~s({"path":"one"})},
               %{"type" => "function_call", "call_id" => b, "arguments" => ~s({"path":"two"})},
               %{"type" => "function_call_output", "call_id" => a, "output" => "first result"},
               %{
                 "type" => "function_call_output",
                 "call_id" => b,
                 "output" => "Tool call interrupted by conversation fork."
               },
               %{"role" => "user"}
             ] =
               ReqLLM.Providers.OpenAI.ResponsesAPI.encode_input_items(
                 ctx,
                 "gpt-6.1-sol",
                 :openai_codex,
                 true
               )

      refute a == b
      assert Enum.all?([a, b], &Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, &1))

      assert %{
               messages: [
                 %{role: "assistant", tool_calls: [%{id: ^a}, %{id: ^b}]},
                 %{role: "tool", tool_call_id: ^a},
                 %{role: "tool", tool_call_id: ^b},
                 %{role: "user"}
               ]
             } = ReqLLM.Provider.Defaults.encode_context_to_openai_format(ctx, "gpt-4o")

      # A legal ID already in the request wins, even if it equals a generated alias.
      native_call = %{role: "assistant", content: [], tool_calls: [%{id: a, name: "read"}]}
      native_result = %{role: "tool", tool_call_id: a, content: [%{type: "text", text: "native"}]}

      {with_native, []} =
        Context.to_req_llm(%{
          request
          | messages: request.messages ++ [native_call, native_result]
        })

      assert [
               %{tool_calls: [%{id: distinct}, %{id: ^b}]},
               %{tool_call_id: distinct},
               %{tool_call_id: ^b},
               %{role: :user},
               %{tool_calls: [%{id: ^a}]},
               %{tool_call_id: ^a}
             ] = with_native.messages

      refute distinct in [a, b]
    end

    test "decodes explicitly base64-encoded transcript images only at the provider boundary" do
      bytes = <<255, 216, 255, 224, 255, 217>>

      block = %{
        "type" => "image",
        "media_type" => "image/jpeg",
        "encoding" => "base64",
        "data" => Base.encode64(bytes)
      }

      request = Context.build_request([%{kind: "user", data: %{"content" => [block]}}], %{})
      assert [_] = JSON.decode!(JSON.encode!(request))["messages"]

      assert {%{
                messages: [
                  %{content: [%ContentPart{type: :image, media_type: "image/jpeg", data: ^bytes}]}
                ]
              }, []} = Context.to_req_llm(request)
    end

    test "switching Gemini tool history to Codex retains image read output, MIME, and call pairing" do
      jpeg = <<255, 216, 255, 224, 0, 1, 255, 217>>
      gif = <<"GIF89a", 0, 1, 2>>

      entries = [
        %{id: 1, kind: "user", data: %{"text" => "Inspect the screenshots"}},
        %{
          id: 2,
          kind: "assistant",
          data: %{
            "content" => [],
            "tool_calls" => [
              %{"id" => "call_jpeg", "name" => "read", "arguments" => %{"path" => "frame.jpg"}},
              %{"id" => "call_gif", "name" => "read", "arguments" => %{"path" => "frame.gif"}}
            ],
            "provider_meta" => %{
              "model" => "gemini-4-carbon",
              "google_tool_history" => [
                %{
                  "functionCall" => %{
                    "id" => "call_jpeg",
                    "name" => "read",
                    "args" => %{"path" => "frame.jpg"}
                  },
                  "thoughtSignature" => "gemini-only-signature"
                }
              ]
            }
          }
        },
        %{
          id: 3,
          kind: "tool_result",
          data: %{
            "tool_call_id" => "call_jpeg",
            "name" => "read",
            "content" => [
              %{"type" => "image", "mime_type" => "image/jpeg", "data" => Base.encode64(jpeg)}
            ]
          }
        },
        %{
          id: 4,
          kind: "tool_result",
          data: %{
            "tool_call_id" => "call_gif",
            "name" => "read",
            "content" => [
              %{"type" => "image", "mime_type" => "image/gif", "data" => Base.encode64(gif)}
            ]
          }
        }
      ]

      request = Context.build_request(entries, %{model: "openai_codex:gpt-6-sol"})
      assert Enum.map(request.messages, & &1.role) == ["user", "assistant", "tool", "tool"]
      {context, []} = Context.to_req_llm(request)

      [%{role: :assistant, tool_calls: [jpeg_call, gif_call]}] =
        Enum.filter(context.messages, &(&1.role == :assistant))

      assert ReqLLM.ToolCall.metadata(jpeg_call)[:thought_signature] == nil
      assert ReqLLM.ToolCall.metadata(gif_call)[:thought_signature] == nil

      assert [
               %{"role" => "user"},
               %{"type" => "function_call", "call_id" => "call_jpeg", "name" => "read"},
               %{"type" => "function_call", "call_id" => "call_gif", "name" => "read"},
               %{
                 "type" => "function_call_output",
                 "call_id" => "call_jpeg",
                 "output" => [%{"type" => "input_image", "image_url" => jpeg_url}]
               },
               %{
                 "type" => "function_call_output",
                 "call_id" => "call_gif",
                 "output" => [%{"type" => "input_image", "image_url" => gif_url}]
               }
             ] =
               ReqLLM.Providers.OpenAI.ResponsesAPI.encode_input_items(
                 context,
                 "gpt-6-sol",
                 :openai_codex,
                 false
               )

      assert jpeg_url == "data:image/jpeg;base64,#{Base.encode64(jpeg)}"
      assert gif_url == "data:image/gif;base64,#{Base.encode64(gif)}"

      lite_model =
        H.Provider.CodexModels.list()
        |> Enum.find(&(&1.id == "gpt-6.2-sol"))

      lite_input =
        ReqLLM.Providers.OpenAI.ResponsesAPI.encode_input_items(
          context,
          "gpt-6.2-sol",
          :openai_codex,
          false
        )

      lite_body =
        ReqLLM.Providers.OpenAICodex.ResponsesLite.apply_body(
          %{"input" => lite_input},
          lite_model
        )

      assert Enum.any?(lite_body["input"], fn
               %{"type" => "function_call_output", "call_id" => "call_jpeg", "output" => output} ->
                 output == [%{"type" => "input_image", "image_url" => jpeg_url}]

               _ ->
                 false
             end)
    end

    test "prefers explicit media_type over legacy mime_type on read image results" do
      block = %{
        "type" => "image",
        "media_type" => "image/webp",
        "mime_type" => "image/png",
        "encoding" => "base64",
        "data" => Base.encode64(<<"RIFF", 0, 0, 0, 0, "WEBP", 1>>)
      }

      request =
        Context.build_request(
          [%{kind: "user", data: %{"content" => [block]}}],
          %{model: "openai_codex:gpt-6-sol"}
        )

      assert {%{messages: [%{content: [%ContentPart{type: :image, media_type: "image/webp"}]}]},
              []} = Context.to_req_llm(request)
    end

    test "decodes legacy hi attachments without changing raw image bytes" do
      for {media_type, bytes} <- [
            {"image/png", <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255>>},
            {"image/jpeg", <<255, 216, 255, 224, 255, 217>>},
            {"image/gif", <<"GIF89a", 0, 255>>},
            {"image/webp", <<"RIFF", 0, 0, 0, 0, "WEBP", 255>>}
          ],
          data <- [Base.encode64(bytes), bytes] do
        block = %{"type" => "image", "media_type" => media_type, "data" => data}
        request = Context.build_request([%{kind: "user", data: %{"content" => [block]}}], %{})

        assert {%{messages: [%{content: [part]}]} = context, []} = Context.to_req_llm(request)
        assert %ContentPart{type: :image, media_type: ^media_type, data: ^bytes} = part

        assert [%{"role" => "user", "content" => [wire_part]}] =
                 ReqLLM.Providers.OpenAI.ResponsesAPI.encode_input_items(
                   context,
                   "gpt-6.1-sol",
                   :openai_codex,
                   false
                 )

        assert wire_part == %{
                 "type" => "input_image",
                 "image_url" => "data:#{media_type};base64,#{Base.encode64(bytes)}"
               }
      end
    end

    test "does not reinterpret arbitrary base64-looking raw data as a legacy image" do
      block = %{type: "image", media_type: "image/png", data: "aGVsbG8="}
      request = Context.build_request([%{kind: "user", data: %{content: [block]}}], %{})

      assert {%{messages: [%{content: [%ContentPart{data: "aGVsbG8="}]}]}, []} =
               Context.to_req_llm(request)
    end

    test "rehydrates committed Codex reasoning details for a subsequent turn" do
      entries = [
        %{id: 1, kind: "user", data: %{text: "Start"}},
        %{
          id: 2,
          kind: "assistant",
          data: %{
            "content" => [%{"type" => "text", "text" => "First answer"}],
            "reasoning_details" => [
              %{
                "provider" => "openai_codex",
                "signature" => "opaque-item",
                "encrypted?" => true,
                "format" => "openai-responses-v1",
                "index" => 0,
                "provider_data" => %{"id" => "rs_demo"}
              }
            ]
          }
        },
        %{id: 3, kind: "user", data: %{text: "Continue"}}
      ]

      request = Context.build_request(entries, %{model: "openai_codex:gpt-6.1-sol"})
      {context, []} = Context.to_req_llm(request)

      assert [
               _,
               %{
                 reasoning_details: [%ReasoningDetails{provider: :openai_codex, encrypted?: true}]
               },
               _
             ] = context.messages

      input =
        ReqLLM.Providers.OpenAI.ResponsesAPI.encode_input_items(
          context,
          "gpt-6.1-sol",
          :openai_codex,
          true
        )

      assert Enum.any?(
               input,
               &match?(
                 %{
                   "type" => "reasoning",
                   "id" => "rs_demo",
                   "encrypted_content" => "opaque-item"
                 },
                 &1
               )
             )
    end

    test "carries per-call cwd guidance into provider tool schemas without requiring it" do
      alias H.Session.Server.State
      alias H.Tools.{Bash, Edit, Read, Write}

      specs = [Bash, Edit, Read, Write] |> State.resolve_tools() |> State.build_tool_specs()
      request = Context.build_request([], %{}, specs, cwd: "/repo")
      {_context, tools} = Context.to_req_llm(request)
      assert Enum.map(tools, & &1.name) == ~w(bash edit read write)

      for tool <- tools do
        openai = ReqLLM.Tool.to_schema(tool, :openai)
        anthropic = ReqLLM.Tool.to_schema(tool, :anthropic)
        google = ReqLLM.Tool.to_schema(tool, :google)

        for schema <- [
              openai["function"]["parameters"],
              anthropic["input_schema"],
              google["parametersJsonSchema"] || google["parameters"]
            ] do
          refute "cwd" in schema["required"]
          assert %{"type" => "string", "description" => guidance} = schema["properties"]["cwd"]
          assert guidance =~ "independent subproject or Git worktree"
          assert guidance =~ "on each call"
          assert guidance =~ "Use a shared root"
        end

        case tool.name do
          "bash" ->
            assert tool.description =~ "before the command starts"
            assert tool.description =~ "git -C"

            assert get_in(openai, [
                     "function",
                     "parameters",
                     "properties",
                     "command",
                     "description"
                   ]) =~
                     "cwd `/repo/apps/api`"

          name when name in ["write", "edit"] ->
            assert tool.description =~ "the file path does not choose the lease"

          "read" ->
            refute tool.description =~ "lease"
        end
      end
    end

    test "converts request map to ReqLLM.Context and non-executing ReqLLM.Tool structs" do
      agent = %{
        model: "anthropic:claude-sonnet-4-5",
        system_prompt: "System baseline"
      }

      entries = [
        %{
          id: 1,
          kind: "user",
          data: %{
            content: [
              %{type: "text", text: "Analyze"},
              %{type: "image", data: <<9, 8, 7>>, media_type: "image/jpeg"}
            ]
          }
        },
        %{
          id: 2,
          kind: "assistant",
          data: %{
            content: [
              %{
                type: "thinking",
                text: "Reasoning step",
                signature: "sig-123",
                provider: "anthropic"
              },
              %{type: "text", text: "Calling tool"}
            ],
            tool_calls: [%{id: "call_a", name: "read", arguments: %{"path" => "mix.exs"}}]
          }
        }
      ]

      tool_specs = [
        %{
          name: "read",
          description: "Read a file",
          parameters_schema: %{
            "type" => "object",
            "properties" => %{"path" => %{"type" => "string"}},
            "required" => ["path"]
          }
        }
      ]

      request = Context.build_request(entries, agent, tool_specs)
      {%ReqLLM.Context{} = ctx, [tool]} = Context.to_req_llm(request)

      assert :ok == elem(ReqLLM.Context.validate(ctx), 0)

      assert %ReqLLM.Tool{name: "read", description: "Read a file"} = tool
      assert {:error, :managed_by_harness} = ReqLLM.Tool.execute(tool, %{"path" => "mix.exs"})

      assert [sys_msg, user_msg, assistant_msg, tool_msg] = ctx.messages
      assert sys_msg.role == :system
      assert [%ContentPart{type: :text, text: "System baseline"}] = sys_msg.content

      assert user_msg.role == :user

      assert [
               %ContentPart{type: :text, text: "Analyze"},
               %ContentPart{type: :image, data: <<9, 8, 7>>, media_type: "image/jpeg"}
             ] = user_msg.content

      assert assistant_msg.role == :assistant

      assert [
               %ContentPart{type: :thinking, text: "Reasoning step"},
               %ContentPart{type: :text, text: "Calling tool"}
             ] = assistant_msg.content

      assert [
               %ReasoningDetails{
                 text: "Reasoning step",
                 signature: "sig-123",
                 provider: :anthropic
               }
             ] = assistant_msg.reasoning_details

      assert [%ReqLLM.ToolCall{id: "call_a", function: %{name: "read"}}] =
               assistant_msg.tool_calls

      assert tool_msg.role == :tool
      assert tool_msg.tool_call_id == "call_a"
      assert tool_msg.name == "read"
      assert tool_msg.metadata[:is_error] == true
    end
  end
end
