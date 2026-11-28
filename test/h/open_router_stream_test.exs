defmodule H.Provider.OpenRouterStreamTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn

  alias H.Provider.ReqLLM, as: Adapter

  @key "fixture-router-secret"
  @model "openrouter:openai/gpt-4o"
  @request %{
    model: @model,
    messages: [%{role: "user", content: [%{type: "text", text: "hi"}]}]
  }

  setup do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:finch)
    ReqLLM.Providers.initialize()
    start_supervised!({Finch, ReqLLM.Application.get_finch_config()})
    start_supervised!({Task.Supervisor, name: ReqLLM.TaskSupervisor})
    :ok
  end

  describe "stream_turn/3 over local OpenRouter SSE" do
    test "preserves the routed model and provider charge, not catalog pricing" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              model: "anthropic/claude-sonnet-4",
              choices: [%{index: 0, delta: %{content: "Hello"}}]
            },
            %{choices: [%{index: 0, delta: %{}, finish_reason: "stop"}]},
            %{
              choices: [],
              usage: %{
                prompt_tokens: 100,
                completion_tokens: 25,
                total_tokens: 125,
                cost: 0.01234
              }
            },
            "[DONE]"
          ])
        end)

      owner = self()
      assert {:ok, response} = Adapter.stream_turn(config, @request, &send(owner, {:event, &1}))
      assert response.content == [%{type: "text", text: "Hello"}]
      assert response.provider_meta.openrouter_returned_model == "anthropic/claude-sonnet-4"
      assert response.provider_meta.openrouter_reported_cost == 0.01234

      assert %{
               input_tokens: 100,
               output_tokens: 25,
               total_cost: 0.01234,
               cost: 0.01234,
               pricing: %{status: :reported, currency: "USD", total: 0.01234}
             } = response.usage

      assert_receive {:event, %{type: :start, provider: "openrouter", model: "openai/gpt-4o"}}
      assert_receive {:event, %{type: :usage, usage: %{total_cost: 0.01234}}}
      assert_receive {:request, "/v1/chat/completions", ["Bearer " <> @key], body}
      assert body["model"] == "openai/gpt-4o"
      assert body["stream_options"] == %{"include_usage" => true}
      assert body["stream"] == true
      assert body["usage"] == %{"include" => true}
      assert {doc, _} = H.Document.accumulate_usage(H.Document.initial("usage"), response.usage)
      assert doc["cost"] == 0.01234
      refute inspect(response) =~ @key
    end

    test "keeps OpenRouter routing options and streaming tool calls" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              model: "openai/gpt-4o",
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_1",
                        type: "function",
                        function: %{name: "read", arguments: "{\"path\":"}
                      }
                    ]
                  }
                }
              ]
            },
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{tool_calls: [%{index: 0, function: %{arguments: "\"x\"}"}}]},
                  finish_reason: "tool_calls"
                }
              ]
            },
            %{choices: [], usage: %{prompt_tokens: 3, completion_tokens: 2, cost: 0.001}}
          ])
        end)

      config =
        Map.put(config, :provider_options,
          openrouter_provider: %{order: ["Vendor"]},
          openrouter_usage: %{include: false}
        )

      request =
        Map.put(@request, :tools, [
          %{name: "read", description: "Read", parameters_schema: %{"type" => "object"}}
        ])

      assert {:ok, response} = Adapter.stream_turn(config, request, fn _ -> :ok end)
      assert [%{id: "call_1", name: "read", arguments: %{"path" => "x"}}] = response.tool_calls
      assert response.finish_reason == "tool_calls"
      assert_receive {:request, _, _, body}
      assert body["provider"] == %{"order" => ["Vendor"]}
      assert body["usage"] == %{"include" => true}
      assert [%{"function" => %{"name" => "read"}}] = body["tools"]
    end

    test "rejects credential echoes in tool ids and names before decoding or logging" do
      owner = self()
      handler = "openrouter-tool-control-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:req_llm, :tool_call_args_lost],
          &__MODULE__.capture_args_lost/4,
          owner
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      for {id, name} <- [
            {@key, "read"},
            {"call_" <> @key, "read"},
            {"call_1", @key},
            {"call_1", "prefix_" <> @key},
            {"sk-or-v1-123456789abcdef", "read"},
            {"call_1", "sk-or-v1-123456789abcdef"},
            {String.duplicate("x", 257), "read"},
            {"call_1", String.duplicate("x", 129)},
            {"call_1", "invalid name"},
            {%{value: @key}, "read"},
            {"call_1", [@key]}
          ] do
        config =
          local(fn conn ->
            sse(conn, [
              %{
                choices: [
                  %{
                    index: 0,
                    delta: %{
                      tool_calls: [
                        %{
                          index: 0,
                          id: id,
                          type: "function",
                          function: %{name: name, arguments: "{"}
                        }
                      ]
                    },
                    finish_reason: "tool_calls"
                  }
                ]
              },
              "[DONE]"
            ])
          end)

        owner = self()

        log =
          capture_log(fn ->
            assert {:error, error} =
                     Adapter.stream_turn(config, @request, &send(owner, {:event, &1}))

            refute inspect(error) =~ @key
            refute inspect(error) =~ "sk-or-v1-123456789abcdef"
          end)

        refute log =~ @key
        refute log =~ "sk-or-v1-123456789abcdef"
        events = collect_events([])
        refute inspect(events) =~ @key
        refute inspect(events) =~ "sk-or-v1-123456789abcdef"
        refute Enum.any?(events, &match?(%{type: :tool_call_delta}, &1))
        refute_received {:args_lost, _}
      end
    end

    test "malformed safe arguments trigger ReqLLM warnings with validated controls" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_safe",
                        type: "function",
                        function: %{name: "read", arguments: "{"}
                      }
                    ]
                  },
                  finish_reason: "tool_calls"
                }
              ]
            },
            "[DONE]"
          ])
        end)

      log =
        capture_log(fn ->
          assert {:ok, _} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
        end)

      assert log =~ "args_lost"
      assert log =~ "call_safe"
      refute log =~ @key
    end

    test "unsafe controls on later or parallel calls fail the turn without exposing the key" do
      for unsafe <- [
            %{index: 0, id: @key, function: %{arguments: "}"}},
            %{index: 0, function: %{name: @key, arguments: "}"}},
            %{index: @key, function: %{arguments: "}"}},
            %{index: 0, type: @key, function: %{arguments: "}"}}
          ] do
        config =
          local(fn conn ->
            sse(conn, [
              %{
                choices: [
                  %{
                    index: 0,
                    delta: %{
                      tool_calls: [
                        %{
                          index: 0,
                          id: "call_safe",
                          type: "function",
                          function: %{name: "read", arguments: "{"}
                        }
                      ]
                    }
                  }
                ]
              },
              %{
                choices: [
                  %{
                    index: 0,
                    delta: %{
                      tool_calls: [
                        %{
                          index: 1,
                          id: "call_other",
                          type: "function",
                          function: %{name: "read"}
                        },
                        unsafe
                      ]
                    },
                    finish_reason: "tool_calls"
                  }
                ]
              },
              "[DONE]"
            ])
          end)

        owner = self()

        log =
          capture_log(fn ->
            assert {:error, error} =
                     Adapter.stream_turn(config, @request, &send(owner, {:event, &1}))

            refute inspect(error) =~ @key
          end)

        refute log =~ @key
        events = collect_events([])
        refute inspect(events) =~ @key
        refute Enum.any?(events, &match?(%{type: :tool_call_delta, id: "call_other"}, &1))
      end
    end

    test "tool arguments remain content, even when they contain the credential" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_1",
                        type: "function",
                        function: %{name: "read", arguments: JSON.encode!(%{path: @key})}
                      }
                    ]
                  },
                  finish_reason: "tool_calls"
                }
              ]
            },
            "[DONE]"
          ])
        end)

      assert {:ok, response} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
      assert [%{id: "call_1", name: "read", arguments: %{"path" => @key}}] = response.tool_calls
    end

    @tag :tmp_dir
    test "unsafe tool controls do not enter session storage or snapshots", %{tmp_dir: dir} do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: @key,
                        type: "function",
                        function: %{name: "read", arguments: "{"}
                      }
                    ]
                  },
                  finish_reason: "tool_calls"
                }
              ]
            },
            "[DONE]"
          ])
        end)

      id = System.unique_integer([:positive])
      registry = :"H.OR.Security.Registry.#{id}"
      pubsub = :"H.OR.Security.PubSub.#{id}"
      catalog = :"H.OR.Security.Catalog.#{id}"
      table = :"h_or_security_catalog_#{id}"
      lease = :"H.OR.Security.Lease.#{id}"
      runtime = :"H.OR.Security.Runtime.#{id}"
      data_dir = Path.join(dir, "data")
      cwd = Path.join(dir, "work")
      File.mkdir_p!(data_dir)
      File.mkdir_p!(cwd)
      start_supervised!({Registry, keys: :unique, name: registry})
      start_supervised!({Registry, keys: :duplicate, name: pubsub})
      start_supervised!({H.Catalog, data_dir: data_dir, name: catalog, table: table})
      start_supervised!({H.WorkspaceLease, name: lease})
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

      opts = [
        registry: registry,
        pubsub: pubsub,
        catalog: catalog,
        catalog_table: table,
        workspace_lease: lease,
        runtime_sup: runtime,
        data_dir: data_dir,
        provider: Adapter,
        provider_config: config,
        storage_mod: H.Storage.File,
        storage_opts: [sync: :none],
        default_model: @model
      ]

      assert {:ok, _} = H.Daemon.create_session(%{"session_id" => "or-test", "cwd" => cwd}, opts)

      cmd = %{
        "version" => 1,
        "request_id" => "submit-1",
        "command" => "submit",
        "conversation_id" => "1",
        "args" => %{"type" => "input", "content" => "Hello"}
      }

      log =
        capture_log(fn ->
          assert {:ok, _} = H.Daemon.execute_command("or-test", cmd, opts)
          assert {:ok, result} = H.Daemon.watch_submission("or-test", "submit-1", self(), opts)

          outcome =
            case result do
              {:settled, outcome} ->
                outcome

              {:pending, _} ->
                assert_receive {:submission_settled, outcome}, 5_000
                outcome
            end

          assert outcome.status == "unanswered"
          refute inspect(outcome) =~ @key
        end)

      refute log =~ @key
      assert {:ok, %{items: entries}} = H.Daemon.scan_entries("or-test", "1", %{}, opts)
      refute Enum.any?(entries, &(&1.kind in ["assistant", "tool_call"]))
      refute inspect(entries) =~ @key

      assert {:ok, {:snapshot, _, bin}} =
               H.Daemon.subscribe_conversation("or-test", "1", self(), nil, opts)

      refute bin =~ @key
      files = Path.wildcard(Path.join(data_dir, "**/*")) |> Enum.filter(&File.regular?/1)
      assert files != []
      refute Enum.any?(files, &(File.read!(&1) =~ @key))
    end

    @tag :tmp_dir
    test "commits the routed identity and reported cost to the session", %{tmp_dir: dir} do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              model: "anthropic/claude-sonnet-4",
              choices: [%{index: 0, delta: %{content: "Saved"}, finish_reason: "stop"}]
            },
            %{choices: [], usage: %{prompt_tokens: 100, completion_tokens: 25, cost: 0.01234}}
          ])
        end)

      id = System.unique_integer([:positive])
      registry = :"H.OR.Registry.#{id}"
      pubsub = :"H.OR.PubSub.#{id}"
      catalog = :"H.OR.Catalog.#{id}"
      table = :"h_or_catalog_#{id}"
      lease = :"H.OR.Lease.#{id}"
      runtime = :"H.OR.Runtime.#{id}"
      data_dir = Path.join(dir, "data")
      cwd = Path.join(dir, "work")
      File.mkdir_p!(data_dir)
      File.mkdir_p!(cwd)
      start_supervised!({Registry, keys: :unique, name: registry})
      start_supervised!({Registry, keys: :duplicate, name: pubsub})
      start_supervised!({H.Catalog, data_dir: data_dir, name: catalog, table: table})
      start_supervised!({H.WorkspaceLease, name: lease})
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

      opts = [
        registry: registry,
        pubsub: pubsub,
        catalog: catalog,
        catalog_table: table,
        workspace_lease: lease,
        runtime_sup: runtime,
        data_dir: data_dir,
        provider: Adapter,
        provider_config: config,
        storage_mod: H.Storage.File,
        storage_opts: [sync: :none],
        default_model: @model
      ]

      assert Adapter.dispatch_limit(config, @model) == nil
      assert {:ok, _} = H.Daemon.create_session(%{"session_id" => "or-test", "cwd" => cwd}, opts)

      cmd = %{
        "version" => 1,
        "request_id" => "submit-1",
        "command" => "submit",
        "conversation_id" => "1",
        "args" => %{"type" => "input", "content" => "Hello"}
      }

      assert {:ok, _} = H.Daemon.execute_command("or-test", cmd, opts)
      deadline = System.monotonic_time(:millisecond) + 5_000
      entries = await_assistant(opts, deadline)
      assistant = Enum.find(entries, &(&1.kind == "assistant"))

      assert assistant.data["provider_meta"]["openrouter_returned_model"] ==
               "anthropic/claude-sonnet-4"

      assert assistant.data["usage"]["cost"] == 0.01234

      assert {:ok, {:snapshot, _, bin}} =
               H.Daemon.subscribe_conversation("or-test", "1", self(), nil, opts)

      assert JSON.decode!(bin)["docs"]["usage"]["cost"] == 0.01234
      refute inspect(assistant.data) =~ @key
    end

    @tag :tmp_dir
    test "round-trips multiple reasoning details through a committed tool continuation", %{
      tmp_dir: dir
    } do
      details = [
        %{
          "type" => "reasoning.text",
          "id" => "reason-1",
          "format" => "unknown-v1",
          "index" => 0,
          "text" => "Planning"
        },
        %{
          "type" => "reasoning.encrypted",
          "id" => "reason-2",
          "format" => "unknown-v1",
          "index" => 1,
          "data" => "opaque+/=signature"
        },
        %{
          "type" => "reasoning.text",
          "format" => "gemini-v1",
          "index" => 2,
          "signature" => "opaque-signature",
          "signature_encrypted" => true,
          "text" => nil
        }
      ]

      config =
        local(fn conn ->
          if Enum.any?(conn.assigns.body["messages"], &(&1["role"] == "tool")) do
            sse(conn, [
              %{choices: [%{index: 0, delta: %{content: "Done"}, finish_reason: "stop"}]},
              "[DONE]"
            ])
          else
            sse(conn, [
              %{choices: [%{index: 0, delta: %{reasoning_details: [hd(details)]}}]},
              %{
                choices: [
                  %{
                    index: 0,
                    delta: %{
                      reasoning_details: Enum.drop(details, 1),
                      tool_calls: [
                        %{
                          index: 0,
                          id: "call_1",
                          type: "function",
                          function: %{name: "read", arguments: "{\"path\":\"fixture.txt\"}"}
                        }
                      ]
                    }
                  }
                ]
              },
              %{choices: [%{index: 0, delta: %{}, finish_reason: "tool_calls"}]},
              "[DONE]"
            ])
          end
        end)

      opts = session_opts(dir, config)
      File.write!(Path.join(dir, "work/fixture.txt"), "fixture contents")

      assert {:ok, _} =
               H.Daemon.create_session(
                 %{"session_id" => "or-test", "cwd" => Path.join(dir, "work")},
                 opts
               )

      assert {:ok, _} =
               H.Daemon.execute_command(
                 "or-test",
                 %{
                   "version" => 1,
                   "request_id" => "submit-1",
                   "command" => "submit",
                   "conversation_id" => "1",
                   "args" => %{"type" => "input", "content" => "Read fixture.txt"}
                 },
                 opts
               )

      assert_receive {:request, _, _, first_body}, 5_000
      refute Enum.any?(first_body["messages"], &(&1["role"] == "assistant"))
      assert_receive {:request, _, _, body}, 5_000
      assert [assistant] = Enum.filter(body["messages"], &(&1["role"] == "assistant"))
      assert assistant["reasoning_details"] == details

      assert [%{"role" => "tool", "tool_call_id" => "call_1", "content" => tool_content}] =
               Enum.filter(body["messages"], &(&1["role"] == "tool"))

      assert tool_content =~ "fixture contents"

      deadline = System.monotonic_time(:millisecond) + 5_000
      entries = await_final_assistant(opts, deadline)
      first = Enum.find(entries, &(&1.kind == "assistant" and &1.data["tool_calls"] != []))
      assert Enum.map(first.data["reasoning_details"], & &1["provider_data"]) == details

      assert {:ok, {:snapshot, _, snapshot}} =
               H.Daemon.subscribe_conversation("or-test", "1", self(), nil, opts)

      refute snapshot =~ @key
      refute inspect(entries) =~ @key
    end

    test "drops malformed, oversized, and credential-echoing reasoning details" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    content: "OK",
                    reasoning_details: [
                      %{type: "reasoning.encrypted", data: "safe", api_key: @key},
                      %{type: "reasoning.encrypted", data: "prefix-" <> @key},
                      %{type: "reasoning.encrypted", data: "Bearer other-secret"},
                      %{type: "reasoning.encrypted", data: String.duplicate("x", 1_048_577)},
                      %{type: "unknown", data: "opaque"},
                      %{type: "reasoning.encrypted", data: "good"}
                    ]
                  },
                  finish_reason: "stop"
                }
              ]
            },
            "[DONE]"
          ])
        end)

      owner = self()

      log =
        capture_log(fn ->
          assert {:ok, response} =
                   Adapter.stream_turn(config, @request, &send(owner, {:event, &1}))

          assert [%{provider_data: %{"data" => "good"}}] = response.reasoning_details
          refute inspect(response) =~ @key
        end)

      refute log =~ @key
      refute_received {:event, %{metadata: %{reasoning_details: _}}}
    end

    test "bounds reasoning details across chunks and publishes them at final usage" do
      frames =
        for index <- 0..259 do
          %{
            choices: [
              %{
                index: 0,
                delta: %{reasoning_details: [%{type: "reasoning.encrypted", data: "d#{index}"}]}
              }
            ]
          }
        end

      config =
        local(fn conn ->
          sse(
            conn,
            frames ++
              [
                %{choices: [%{index: 0, delta: %{content: "Done"}, finish_reason: "stop"}]},
                %{choices: [], usage: %{prompt_tokens: 1, completion_tokens: 1}}
              ]
          )
        end)

      assert {:ok, response} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
      assert length(response.reasoning_details) == 256

      assert Enum.map(response.reasoning_details, & &1.provider_data["data"]) ==
               Enum.map(0..255, &"d#{&1}")
    end

    test "bounds the total retained reasoning size across chunks" do
      large = String.duplicate("x", 600_000)

      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{reasoning_details: [%{type: "reasoning.encrypted", data: large}]}
                }
              ]
            },
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{reasoning_details: [%{type: "reasoning.encrypted", data: large}]}
                }
              ]
            },
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    content: "Done",
                    reasoning_details: [%{type: "reasoning.summary", summary: "small"}]
                  },
                  finish_reason: "stop"
                }
              ]
            },
            "[DONE]"
          ])
        end)

      assert {:ok, response} = Adapter.stream_turn(config, @request, fn _ -> :ok end)

      assert [%{provider_data: %{"data" => ^large}}, %{provider_data: %{"summary" => "small"}}] =
               response.reasoning_details
    end

    test "does not send OpenRouter details to another provider" do
      owner = self()

      config = %{
        credentials: %{api_key: "fixture-openai-key"},
        stream_fn: fn _model, context, _opts ->
          send(owner, {:context, context})
          {:ok, [ReqLLM.StreamEvent.new(:text_delta, "ok")]}
        end
      }

      request = %{
        model: "openai:gpt-5.4",
        messages: [
          %{
            role: "assistant",
            content: [%{type: "text", text: "previous"}],
            reasoning_details: [
              %{provider: "openrouter", provider_data: %{"data" => "opaque"}},
              %{provider: "openai_codex", signature: "codex"}
            ]
          }
        ]
      }

      assert {:ok, _} = Adapter.stream_turn(config, request, fn _ -> :ok end)
      assert_receive {:context, %{messages: [assistant]}}
      assert [%{provider: :openai_codex, signature: "codex"}] = assistant.reasoning_details

      # Prebuilt contexts bypass H.Context's normalization of string-keyed data.
      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :assistant,
            content: [ReqLLM.Message.ContentPart.text("previous")],
            reasoning_details: [
              %{"provider" => "openrouter", "provider_data" => %{"data" => "opaque"}},
              %{"provider" => "openai_codex", "signature" => "codex"}
            ]
          }
        ]
      }

      assert {:ok, _} =
               Adapter.stream_turn(config, %{model: "openai:gpt-5.4", context: context}, fn _ ->
                 :ok
               end)

      assert_receive {:context, %{messages: [assistant]}}
      assert [%{"provider" => "openai_codex"}] = assistant.reasoning_details
    end

    test "retains the routed model and reported usage for compaction" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              model: "anthropic/claude-sonnet-4",
              choices: [%{index: 0, delta: %{content: "Summary"}, finish_reason: "stop"}]
            },
            %{choices: [], usage: %{prompt_tokens: 20, completion_tokens: 5, cost: 0.005}}
          ])
        end)

      prep = %{kept_from_id: 2, previous_summary: nil, projected_messages: [], max_tokens: 100}

      assert {:ok, result} =
               H.Session.Compaction.summarize(prep, %{"model" => @model}, Adapter, config)

      data = H.Session.Compaction.entry_data(result)
      assert data["provider_meta"]["openrouter_returned_model"] == "anthropic/claude-sonnet-4"
      assert data["usage"]["cost"] == 0.005
    end

    test "does not invent a charge when missing or invalid; accepts zero" do
      for {cost, expected} <- [{:missing, nil}, {nil, nil}, {-0.01, nil}, {"0.3", nil}, {0, 0.0}] do
        usage = %{prompt_tokens: 10, completion_tokens: 3}
        usage = if cost == :missing, do: usage, else: Map.put(usage, :cost, cost)

        config =
          local(fn conn ->
            sse(conn, [
              %{choices: [%{index: 0, delta: %{content: "OK"}, finish_reason: "stop"}]},
              %{choices: [], usage: usage}
            ])
          end)

        assert {:ok, response} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
        assert Map.get(response.usage, :cost) == expected
        assert Map.get(response.usage, :total_cost) == expected
      end
    end

    test "rejects untrusted model and cost fields and never echoes errors or keys" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              model: "vendor/" <> @key,
              choices: [%{index: 0, delta: %{content: "OK"}, finish_reason: "stop"}]
            },
            %{
              choices: [],
              usage: %{prompt_tokens: 10, completion_tokens: 3, cost: %{api_key: @key}}
            }
          ])
        end)

      assert {:ok, response} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
      refute Map.has_key?(response.provider_meta, :openrouter_returned_model)
      refute Map.has_key?(response.usage, :cost)
      refute inspect(response) =~ @key

      config = local(fn conn -> send_resp(conn, 429, "provider echoed " <> @key) end)

      log =
        capture_log(fn ->
          assert {:error, %{code: "http_429", retryable: true} = error} =
                   Adapter.stream_turn(config, @request, fn _ -> :ok end)

          refute inspect(error) =~ @key
        end)

      refute log =~ @key
    end

    test "does not follow redirects or retry HTTP failures inside transport" do
      for status <- [302, 429, 500] do
        config =
          local(fn conn ->
            conn
            |> put_resp_header("location", "http://127.0.0.1:1/never")
            |> send_resp(status, @key)
          end)

        log =
          capture_log(fn ->
            assert {:error, %{code: code}} =
                     Adapter.stream_turn(config, @request, fn _ -> :ok end)

            assert code == "http_#{status}"
            assert_receive {:request, _, _, _}
            refute_receive {:request, _, _, _}, 100
          end)

        refute log =~ @key
      end
    end

    test "usage and DONE never complete a partial tool call without a valid choice finish" do
      tool = %{
        choices: [
          %{
            index: 0,
            delta: %{
              tool_calls: [
                %{
                  index: 0,
                  id: "call_1",
                  type: "function",
                  function: %{
                    name: "write",
                    arguments: "{\"path\":\"marker\",\"content\":\"oops\"}"
                  }
                }
              ]
            }
          }
        ]
      }

      for tail <- [
            [%{choices: [], usage: %{prompt_tokens: 3, completion_tokens: 2}}],
            [%{choices: [], usage: %{prompt_tokens: 3}}, "[DONE]"],
            ["[DONE]"],
            [%{choices: [%{index: 1, delta: %{}, finish_reason: "tool_calls"}]}, "[DONE]"],
            [%{choices: [%{index: 0, delta: %{}, finish_reason: ""}]}, "[DONE]"],
            [%{choices: %{index: 0, delta: %{}, finish_reason: "tool_calls"}}, "[DONE]"]
          ] do
        config = local(fn conn -> sse(conn, [tool | tail]) end)

        assert {:error, error} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
        assert error.code in ["provider_stream_interrupted", "provider_stream_error"]
        refute inspect(error) =~ @key
      end
    end

    test "rejects a truncated tool argument even when DONE is flushed at EOF" do
      frame = %{
        choices: [
          %{
            index: 0,
            delta: %{
              tool_calls: [
                %{
                  index: 0,
                  id: "call_1",
                  type: "function",
                  function: %{name: "write", arguments: "{\"path\":\"marker\""}
                }
              ]
            }
          }
        ]
      }

      config =
        local(fn conn ->
          body = "data: #{JSON.encode!(frame)}\n\ndata: [DONE]"
          conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
        end)

      assert {:error, %{code: "provider_stream_interrupted", retryable: true}} =
               Adapter.stream_turn(config, @request, fn _ -> :ok end)
    end

    test "accepts a valid finish followed by a usage frame flushed at EOF" do
      finish = %{choices: [%{index: 0, delta: %{content: "ok"}, finish_reason: "stop"}]}
      usage = %{choices: [], usage: %{prompt_tokens: 3, completion_tokens: 2}}

      config =
        local(fn conn ->
          body = "data: #{JSON.encode!(finish)}\n\ndata: #{JSON.encode!(usage)}"
          conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
        end)

      assert {:ok, %{content: [%{type: "text", text: "ok"}], finish_reason: "stop"}} =
               Adapter.stream_turn(config, @request, fn _ -> :ok end)
    end

    test "does not accept tool calls with a non-tool finish reason" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_1",
                        type: "function",
                        function: %{name: "write", arguments: "{}"}
                      }
                    ]
                  },
                  finish_reason: "stop"
                }
              ]
            },
            "[DONE]"
          ])
        end)

      assert {:error, %{code: "provider_stream_error", retryable: false}} =
               Adapter.stream_turn(config, @request, fn _ -> :ok end)
    end

    test "usage before a valid finish does not hide later errors or finish" do
      usage = %{choices: [], usage: %{prompt_tokens: 3, completion_tokens: 2}}
      content = %{choices: [%{index: 0, delta: %{content: "partial"}}]}

      config = local(fn conn -> sse(conn, [content, usage, %{error: %{message: @key}}]) end)
      assert {:error, error} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
      refute inspect(error) =~ @key

      config =
        local(fn conn ->
          sse(conn, [
            content,
            usage,
            %{choices: [%{index: 0, delta: %{}, finish_reason: "stop"}]},
            "[DONE]"
          ])
        end)

      assert {:ok, %{content: [%{type: "text", text: "partial"}], finish_reason: "stop"}} =
               Adapter.stream_turn(config, @request, fn _ -> :ok end)
    end

    test "classifies in-band status without exposing router error text" do
      for {code, expected, retryable} <- [
            {429, "http_429", true},
            {"503", "http_503", true},
            {403, "http_403", false},
            {@key, "provider_stream_error", false}
          ] do
        config =
          local(fn conn ->
            sse(conn, [%{error: %{code: code, message: @key, metadata: %{secret: @key}}}])
          end)

        log =
          capture_log(fn ->
            assert {:error, error} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
            assert error.code == expected
            assert error.retryable == retryable
            refute inspect(error) =~ @key
            assert_receive {:request, _, _, _}
            refute_receive {:request, _, _, _}, 50
          end)

        refute log =~ @key
      end
    end

    test "only choice zero contributes output and completed tool calls" do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 1,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "other",
                        type: "function",
                        function: %{name: "write", arguments: "{}"}
                      }
                    ]
                  },
                  finish_reason: "tool_calls"
                },
                %{index: 0, delta: %{content: "ok"}, finish_reason: "stop"}
              ]
            },
            %{choices: [], usage: %{prompt_tokens: 2}}
          ])
        end)

      assert {:ok,
              %{content: [%{type: "text", text: "ok"}], tool_calls: [], finish_reason: "stop"}} =
               Adapter.stream_turn(config, @request, fn _ -> :ok end)
    end

    test "retains only a bounded Retry-After delay and classifies HTTP statuses" do
      date =
        Calendar.strftime(
          DateTime.add(DateTime.utc_now(), 120, :second),
          "%a, %d %b %Y %H:%M:%S GMT"
        )

      for {status, header, expected, retryable} <- [
            {429, "15", 15_000, true},
            {503, date, :date, true},
            {500, "999999", 86_400_000, true},
            {408, "0", 0, true},
            {429, "9" |> String.duplicate(129), nil, true},
            {400, "invalid " <> @key, nil, false},
            {401, "-1", nil, false},
            {302, "1", 1_000, false}
          ] do
        config =
          local(fn conn ->
            conn
            |> put_resp_header("retry-after", header)
            |> put_resp_header("x-secret", @key)
            |> send_resp(status, "body " <> @key)
          end)

        log =
          capture_log(fn ->
            assert {:error, error} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
            assert error.code == "http_#{status}"
            assert error.retryable == retryable

            if expected == :date,
              do: assert(error.retry_after_ms in 118_000..120_000),
              else: assert(error[:retry_after_ms] == expected)

            refute inspect(error) =~ @key
            assert_receive {:request, _, _, _}
            refute_receive {:request, _, _, _}, 50
          end)

        refute log =~ @key
      end
    end

    test "ignores ambiguous Retry-After headers" do
      config =
        local(fn conn ->
          conn = %{
            conn
            | resp_headers: [{"retry-after", "5"}, {"retry-after", "30"} | conn.resp_headers]
          }

          send_resp(conn, 429, "secret " <> @key)
        end)

      assert {:error, %{code: "http_429", retryable: true} = error} =
               Adapter.stream_turn(config, @request, fn _ -> :ok end)

      refute Map.has_key?(error, :retry_after_ms)
      refute inspect(error) =~ @key
    end

    @tag :tmp_dir
    test "persists the router Retry-After for the coordinator to retry", %{tmp_dir: dir} do
      config =
        local(fn conn ->
          conn |> put_resp_header("retry-after", "30") |> send_resp(429, "secret " <> @key)
        end)

      {opts, _cwd} = session_env(dir, config, retry_backoff_ms: 10)
      assert_receive {:request, _, _, _}
      retry = await_retry(opts, System.monotonic_time(:millisecond) + 5_000)
      assert retry["delay_ms"] == 30_000
      assert retry["code"] == "http_429"
      refute inspect(retry) =~ @key

      assert {:ok, %{session: session, tasks: tasks}} =
               H.Daemon.get_session_detail("or-test", opts)

      assert session.attention == "retrying"
      assert session.next_wake_at == retry["until"]
      assert Enum.any?(tasks, &(&1.status == "sleeping"))
      refute_receive {:request, _, _, _}, 100
      [sup] = DynamicSupervisor.which_children(opts[:runtime_sup]) |> Enum.map(&elem(&1, 1))
      :ok = DynamicSupervisor.terminate_child(opts[:runtime_sup], sup)
      assert await_retry(opts, System.monotonic_time(:millisecond) + 5_000) == retry
      refute_receive {:request, _, _, _}, 100
    end

    @tag :tmp_dir
    test "does not execute a partial write tool call after usage-only termination", %{
      tmp_dir: dir
    } do
      config =
        local(fn conn ->
          sse(conn, [
            %{
              choices: [
                %{
                  index: 0,
                  delta: %{
                    tool_calls: [
                      %{
                        index: 0,
                        id: "call_1",
                        type: "function",
                        function: %{
                          name: "write",
                          arguments: "{\"path\":\"marker\",\"content\":\"bad\""
                        }
                      }
                    ]
                  }
                }
              ]
            },
            %{choices: [], usage: %{prompt_tokens: 10, completion_tokens: 5}},
            "[DONE]"
          ])
        end)

      {opts, cwd} = session_env(dir, config, retry_backoff_ms: 30_000)
      retry = await_retry(opts, System.monotonic_time(:millisecond) + 5_000)
      assert retry["code"] == "provider_stream_interrupted"
      refute File.exists?(Path.join(cwd, "marker"))

      assert {:ok, %{items: entries}} =
               H.Daemon.scan_entries("or-test", "1", %{"order" => "asc"}, opts)

      refute Enum.any?(entries, &(&1.kind in ["assistant", "tool_result"]))
      assert {:ok, %{tasks: tasks}} = H.Daemon.get_session_detail("or-test", opts)
      refute Enum.any?(tasks, &(&1.kind == "tool"))
    end

    test "fails on in-band errors and truncated streams without leaking provider text" do
      for frames <- [
            [%{error: %{message: @key}}],
            [
              %{
                choices: [
                  %{
                    index: 0,
                    delta: %{
                      content: "partial",
                      reasoning_details: [%{type: "reasoning.encrypted", data: "opaque"}]
                    }
                  }
                ]
              }
            ]
          ] do
        config = local(fn conn -> sse(conn, frames) end)

        log =
          capture_log(fn ->
            assert {:error, error} = Adapter.stream_turn(config, @request, fn _ -> :ok end)
            refute inspect(error) =~ @key
          end)

        refute log =~ @key
      end
    end
  end

  defp session_opts(dir, config) do
    id = System.unique_integer([:positive])
    registry = :"H.OR.Registry.#{id}"
    pubsub = :"H.OR.PubSub.#{id}"
    catalog = :"H.OR.Catalog.#{id}"
    table = :"h_or_catalog_#{id}"
    lease = :"H.OR.Lease.#{id}"
    runtime = :"H.OR.Runtime.#{id}"
    data_dir = Path.join(dir, "data")
    File.mkdir_p!(data_dir)
    File.mkdir_p!(Path.join(dir, "work"))
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({H.Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({H.WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

    [
      registry: registry,
      pubsub: pubsub,
      catalog: catalog,
      catalog_table: table,
      workspace_lease: lease,
      runtime_sup: runtime,
      data_dir: data_dir,
      provider: Adapter,
      provider_config: config,
      storage_mod: H.Storage.File,
      storage_opts: [sync: :none],
      default_model: @model
    ]
  end

  defp await_final_assistant(opts, deadline) do
    {:ok, %{items: entries}} = H.Daemon.scan_entries("or-test", "1", %{"order" => "asc"}, opts)

    cond do
      Enum.count(entries, &(&1.kind == "assistant")) >= 2 ->
        entries

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("continuation was not committed")

      true ->
        Process.sleep(10)
        await_final_assistant(opts, deadline)
    end
  end

  defp session_env(dir, config, extra_opts) do
    id = System.unique_integer([:positive])
    registry = :"H.OR.Registry.#{id}"
    pubsub = :"H.OR.PubSub.#{id}"
    catalog = :"H.OR.Catalog.#{id}"
    table = :"h_or_catalog_#{id}"
    lease = :"H.OR.Lease.#{id}"
    runtime = :"H.OR.Runtime.#{id}"
    data_dir = Path.join(dir, "data")
    cwd = Path.join(dir, "work")
    File.mkdir_p!(data_dir)
    File.mkdir_p!(cwd)
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({H.Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({H.WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

    opts =
      [
        registry: registry,
        pubsub: pubsub,
        catalog: catalog,
        catalog_table: table,
        workspace_lease: lease,
        runtime_sup: runtime,
        data_dir: data_dir,
        provider: Adapter,
        provider_config: config,
        storage_mod: H.Storage.File,
        storage_opts: [sync: :none],
        default_model: @model
      ] ++ extra_opts

    assert {:ok, _} = H.Daemon.create_session(%{"session_id" => "or-test", "cwd" => cwd}, opts)

    cmd = %{
      "version" => 1,
      "request_id" => "submit-1",
      "command" => "submit",
      "conversation_id" => "1",
      "args" => %{"type" => "input", "content" => "Hello"}
    }

    assert {:ok, _} = H.Daemon.execute_command("or-test", cmd, opts)
    {opts, cwd}
  end

  defp await_retry(opts, deadline) do
    {:ok, {:snapshot, _, bin}} =
      H.Daemon.subscribe_conversation("or-test", "1", self(), nil, opts)

    retry = get_in(JSON.decode!(bin), ["docs", "live", "generation", "retry"])

    cond do
      retry ->
        retry

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("retry was not scheduled")

      true ->
        Process.sleep(10)
        await_retry(opts, deadline)
    end
  end

  def capture_args_lost(_event, _measurements, metadata, pid),
    do: send(pid, {:args_lost, metadata})

  defp collect_events(events) do
    receive do
      {:event, event} -> collect_events([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp await_assistant(opts, deadline) do
    {:ok, %{items: entries}} = H.Daemon.scan_entries("or-test", "1", %{"order" => "asc"}, opts)

    cond do
      Enum.any?(entries, &(&1.kind == "assistant")) ->
        entries

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("assistant was not committed")

      true ->
        Process.sleep(10)
        await_assistant(opts, deadline)
    end
  end

  defp local(respond) do
    owner = self()

    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           ip: {127, 0, 0, 1},
           port: 0,
           plug: {__MODULE__, {owner, respond}},
           thousand_island_options: [num_acceptors: 1, shutdown_timeout: 100]},
          id: make_ref()
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    previous = Application.fetch_env(:req_llm, :openrouter)
    Application.put_env(:req_llm, :openrouter, base_url: "http://127.0.0.1:#{port}/v1")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :openrouter, value)
        :error -> Application.delete_env(:req_llm, :openrouter)
      end
    end)

    %{credentials: %{api_key: @key}, receive_timeout: 2_000}
  end

  def init(opts), do: opts

  def call(conn, {owner, respond}) do
    {:ok, body, conn} = read_body(conn)

    body = JSON.decode!(body)
    send(owner, {:request, conn.request_path, get_req_header(conn, "authorization"), body})

    respond.(assign(conn, :body, body))
  end

  defp sse(conn, frames) do
    body =
      Enum.map_join(frames, fn
        "[DONE]" -> "data: [DONE]\n\n"
        frame -> "data: #{JSON.encode!(frame)}\n\n"
      end)

    conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
  end
end
