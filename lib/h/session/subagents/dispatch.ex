defmodule H.Session.Subagents.Dispatch do
  @moduledoc false

  alias H.{Catalog, Daemon, Document, ExecutionEnv, Schema, Storage, Task}
  alias H.Session.CodeMode
  alias H.Session.Subagents.ModelGuidance
  alias H.Session.Server.{State, Stream, Tools}
  alias H.Session.Subagents.{Settlement, Watches}

  @read_only_tools ["read", "search_history"]

  @spec spawn_or_dispatch(pos_integer(), map(), map(), map(), ([term()], map() -> map())) :: map()
  def spawn_or_dispatch(cid, tool_task, validated_args, state, apply_effects_fn) do
    ctx = %{
      cid: cid,
      task: tool_task,
      args: validated_args,
      now: System.system_time(:millisecond),
      apply_effects: apply_effects_fn,
      mode: Map.get(validated_args, "mode") || "wait"
    }

    case ctx.mode do
      "models" -> dispatch_models(ctx, state)
      _ -> dispatch_mode(ctx, state)
    end
  end

  defp dispatch_models(%{args: args} = ctx, state) do
    if Enum.any?(
         ~w(prompt session_id model thinking cwd title read_only request_id reason),
         &Map.has_key?(args, &1)
       ) do
      output = %{
        content: [
          %{"type" => "text", "text" => "mode=models accepts only query; no child was started."}
        ],
        details: %{"mode" => "models", "diagnostic" => "invalid_arguments"},
        is_error: true,
        diagnostic: "invalid_arguments"
      }

      commit_tool_result(Map.put(ctx, :output, output), state)
    else
      output = %{
        content: [
          %{
            "type" => "text",
            "text" => ModelGuidance.list(state.provider_mod, state.provider_config, args["query"])
          }
        ],
        details: %{"mode" => "models"},
        is_error: false,
        diagnostic: nil
      }

      commit_tool_result(Map.put(ctx, :output, output), state)
    end
  end

  defp dispatch_mode(%{cid: cid, task: tool_task, args: validated_args, mode: mode} = ctx, state) do
    prompt = Map.get(validated_args, "prompt")
    target_sid = Map.get(validated_args, "session_id")

    with :ok <- validate_mode_args(mode, prompt, target_sid, validated_args),
         :ok <- validate_spawn_model(validated_args, target_sid, state),
         {:ok, target_entry} <- resolve_target_and_guards(mode, target_sid, state),
         {:ok, validated_args} <- resolve_spawn_cwd(validated_args, target_entry, state) do
      ctx = %{
        cid: cid,
        task: tool_task,
        args: validated_args,
        target: target_entry,
        now: ctx.now,
        apply_effects: ctx.apply_effects
      }

      case mode do
        "wait" -> dispatch_wait(ctx, state)
        "start" -> dispatch_start(ctx, state)
        "await" -> dispatch_await(ctx, state)
        "steer" -> dispatch_steer(ctx, state)
        "abort" -> dispatch_abort(ctx, state)
      end
    else
      {:error, diagnostic, message} ->
        commit_tool_result(
          ctx
          |> Map.put(:output, %{
            content: [%{"type" => "text", "text" => message}],
            details: %{"diagnostic" => diagnostic, "mode" => mode},
            is_error: true,
            diagnostic: diagnostic
          }),
          state
        )
    end
  end

  @spec resume_waiting(pos_integer(), pos_integer(), map()) :: map()
  def resume_waiting(_cid, tool_task_id, state) do
    case Map.get(state.tasks, tool_task_id) do
      %{kind: "tool_call", status: "waiting", memos: memos} = tool_task when is_map(memos) ->
        mode = memos["mode"]
        child_sid = memos["child_session_id"]
        child_req_id = memos["child_request_id"]

        cond do
          CodeMode.legacy?(tool_task) ->
            send(self(), {:subagent_failed, tool_task.id, {:conflict, "interrupted"}})
            state

          not (is_binary(child_sid) and is_binary(child_req_id)) ->
            send(self(), {:subagent_failed, tool_task.id, :invalid_subagent_memo})
            state

          mode == "wait" ->
            dispatch_and_watch(tool_task, state)

          mode == "await" ->
            Watches.watch_and_track(child_sid, child_req_id, tool_task.id, state)

          true ->
            state
        end

      _ ->
        state
    end
  end

  @spec abort_child(String.t(), pos_integer() | nil, String.t() | nil, map()) :: map()
  def abort_child(child_sid, child_cid, reason, state) do
    req_id = "abort:#{state.session_id}:#{System.unique_integer([:positive])}"
    abort_reason = if is_binary(reason) and reason != "", do: reason, else: "parent_aborted"

    envelope = %{
      "version" => 1,
      "request_id" => req_id,
      "conversation_id" => to_string(child_cid || 1),
      "command" => "abort",
      "args" => %{"reason" => abort_reason}
    }

    try do
      _ = Daemon.execute_command(child_sid, envelope, child_daemon_opts(state))
    catch
      :exit, _ -> :ok
    end

    state
  end

  @spec child_daemon_opts(map(), map() | nil) :: keyword()
  def child_daemon_opts(state, _task \\ nil) do
    base =
      state
      |> Map.get(:daemon_opts, [])
      |> Keyword.put_new(:registry, state.registry)
      |> Keyword.put_new(:pubsub, state.pubsub)
      |> Keyword.put_new(:catalog, state.catalog)
      |> Keyword.put_new(:catalog_table, Map.get(state, :catalog_table, :h_catalog))
      |> Keyword.put_new(:workspace_lease, state.workspace_lease)
      |> Keyword.put_new(:runtime_sup, Map.get(state, :runtime_sup, H.Session.RuntimeSupervisor))
      |> Keyword.put_new(:provider, state.provider_mod)
      |> Keyword.put_new(:provider_config, state.provider_config)
      |> Keyword.put_new(:default_model, state.default_model)
      |> Keyword.put_new(:max_subagent_depth, Map.get(state, :max_subagent_depth, 1))
      |> Keyword.put(:internal_dispatch, true)
      |> Keyword.put(:parent_verified, true)

    {explicit_tools, base} = Keyword.pop(base, :explicit_tools)

    cond do
      is_list(explicit_tools) ->
        child_depth = parent_depth(state) + 1
        max_depth = Map.get(state, :max_subagent_depth, 1)

        filtered =
          if child_depth >= max_depth do
            Enum.reject(explicit_tools, &(&1 == H.Tools.Subagent))
          else
            explicit_tools
          end

        Keyword.put(base, :tools, filtered)

      true ->
        base
    end
  end

  # Live calls reuse direct-tool admission and child configuration, but this
  # plan exists only in the callback heap. It is never a task checkpoint.
  def prepare_live(cid, task, args, state) do
    mode = args["mode"]

    with :ok <- validate_mode_args(mode, args["prompt"], args["session_id"], args),
         :ok <- validate_spawn_model(args, args["session_id"], state),
         {:ok, target} <- resolve_target_and_guards(mode, args["session_id"], state),
         {:ok, args} <- resolve_spawn_cwd(args, target, state) do
      nonce = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      ctx = %{cid: cid, task: task, args: args, target: target}
      memos = child_input_memos(mode, ctx, state)
      sid = if target, do: target.session_id, else: "live-sub-" <> nonce
      request_id = if mode == "await", do: args["request_id"], else: "live-sub:" <> nonce
      memos = Map.merge(memos, %{"child_session_id" => sid, "child_request_id" => request_id})
      ephemeral_task = %{task | memos: memos}
      create_params = if target, do: nil, else: live_create_params(cid, ephemeral_task, state)

      {:ok,
       %{
         identity: %{"session_id" => sid, "conversation_id" => 1, "request_id" => request_id},
         create_params: create_params,
         opts: child_daemon_opts(state),
         prompt: args["prompt"],
         mode: mode
       }}
    end
  end

  # Mode handlers

  defp dispatch_wait(%{cid: cid, task: tool_task, now: now} = ctx, state) do
    memos = child_input_memos("wait", ctx, state)
    child_sid = memos["child_session_id"]
    child_req_id = memos["child_request_id"]

    waiting_task = %{
      Task.start_waiting(tool_task, now, %{"phase" => "waiting", "replay" => "unsafe"})
      | memos: memos,
        wake: %{
          "on" => "submission_settled",
          "session_id" => child_sid,
          "request_id" => child_req_id
        },
        started_at: tool_task.started_at || now
    }

    case commit_waiting_tool(cid, waiting_task, child_sid, "wait", state) do
      {:ok, state} -> dispatch_and_watch(waiting_task, state)
      {:error, state} -> state
    end
  end

  defp dispatch_await(
         %{
           cid: cid,
           task: tool_task,
           args: validated_args,
           target: target_entry,
           now: now,
           apply_effects: apply_effects_fn
         },
         state
       ) do
    child_sid = target_entry.session_id

    child_req_id =
      Map.get(validated_args, "request_id") || latest_tracked_request_id(state, child_sid)

    if is_nil(child_req_id) do
      commit_tool_result(
        %{
          cid: cid,
          task: tool_task,
          now: now,
          apply_effects: apply_effects_fn,
          output: %{
            content: [
              %{
                "type" => "text",
                "text" =>
                  "No tracked submission request_id found for child session #{child_sid}; pass request_id explicitly."
              }
            ],
            details: %{
              "child_session_id" => child_sid,
              "mode" => "await",
              "diagnostic" => "missing_request_id"
            },
            is_error: true,
            diagnostic: "missing_request_id"
          }
        },
        state
      )
    else
      memos = %{
        "mode" => "await",
        "spawning_new" => false,
        "child_session_id" => child_sid,
        "child_conversation_id" => 1,
        "child_request_id" => child_req_id,
        "at_entry_id" => tool_task.checkpoint["assistant_entry_id"],
        "cwd" => target_entry.cwd
      }

      waiting_task = %{
        Task.start_waiting(tool_task, now, %{"phase" => "waiting", "replay" => "unsafe"})
        | memos: memos,
          wake: %{
            "on" => "submission_settled",
            "session_id" => child_sid,
            "request_id" => child_req_id
          },
          started_at: tool_task.started_at || now
      }

      case commit_waiting_tool(cid, waiting_task, child_sid, "await", state) do
        {:ok, state} -> Watches.watch_and_track(child_sid, child_req_id, waiting_task.id, state)
        {:error, state} -> state
      end
    end
  end

  defp dispatch_start(
         %{cid: cid, task: tool_task, now: now, apply_effects: apply_effects_fn} = ctx,
         state
       ) do
    memos = child_input_memos("start", ctx, state)
    child_sid = memos["child_session_id"]
    child_req_id = memos["child_request_id"]

    case commit_running_intent(cid, tool_task, memos, now, state) do
      {:error, state} ->
        state

      {:ok, running_task, state} ->
        child_opts = child_daemon_opts(state)

        with :ok <- maybe_create_child_session(cid, running_task, child_opts, state),
             {:ok, receipt} <-
               submit_child_input(
                 %{
                   session_id: child_sid,
                   conversation_id: 1,
                   request_id: child_req_id,
                   prompt: memos["prompt"],
                   when_busy: "follow_up",
                   when_idle: "start"
                 },
                 child_opts
               ) do
          commit_tool_result(
            %{
              cid: cid,
              task: running_task,
              now: System.system_time(:millisecond),
              apply_effects: apply_effects_fn,
              output: %{
                content: [
                  %{
                    "type" => "text",
                    "text" =>
                      "Started subagent #{child_sid} (request_id: #{child_req_id}, status: #{receipt.status})."
                  }
                ],
                details: %{
                  "child_session_id" => child_sid,
                  "child_conversation_id" => "1",
                  "request_id" => child_req_id,
                  "submission_id" => to_string(receipt.submission_id),
                  "status" => receipt.status,
                  "mode" => "start",
                  "cwd" => memos["cwd"],
                  "model" => memos["model"],
                  "thinking" => memos["thinking"],
                  "read_only" => memos["read_only"]
                },
                is_error: false,
                diagnostic: nil
              }
            },
            state
          )
        else
          {:error, reason} ->
            diagnostic = Settlement.format_diagnostic(reason)

            commit_tool_result(
              %{
                cid: cid,
                task: running_task,
                now: System.system_time(:millisecond),
                apply_effects: apply_effects_fn,
                output: %{
                  content: [
                    %{
                      "type" => "text",
                      "text" => Settlement.format_error_message(child_sid, reason)
                    }
                  ],
                  details: %{
                    "child_session_id" => child_sid,
                    "request_id" => child_req_id,
                    "mode" => "start",
                    "diagnostic" => diagnostic
                  },
                  is_error: true,
                  diagnostic: diagnostic
                }
              },
              state
            )
        end
    end
  end

  defp dispatch_steer(
         %{
           cid: cid,
           task: tool_task,
           args: validated_args,
           target: target_entry,
           now: now,
           apply_effects: apply_effects_fn
         },
         state
       ) do
    child_sid = target_entry.session_id
    child_req_id = "sub:#{state.session_id}:#{tool_task.id}"
    prompt = validated_args["prompt"]

    memos = %{
      "mode" => "steer",
      "spawning_new" => false,
      "child_session_id" => child_sid,
      "child_conversation_id" => 1,
      "child_request_id" => child_req_id,
      "prompt" => prompt
    }

    case commit_running_intent(cid, tool_task, memos, now, state) do
      {:error, state} ->
        state

      {:ok, running_task, state} ->
        child_opts = child_daemon_opts(state)

        case submit_child_input(
               %{
                 session_id: child_sid,
                 conversation_id: 1,
                 request_id: child_req_id,
                 prompt: prompt,
                 when_busy: "steer",
                 when_idle: "reject"
               },
               child_opts
             ) do
          {:ok, receipt} ->
            commit_tool_result(
              %{
                cid: cid,
                task: running_task,
                now: System.system_time(:millisecond),
                apply_effects: apply_effects_fn,
                output: %{
                  content: [
                    %{
                      "type" => "text",
                      "text" =>
                        "Steered subagent #{child_sid} (request_id: #{child_req_id}, status: #{receipt.status})."
                    }
                  ],
                  details: %{
                    "child_session_id" => child_sid,
                    "child_conversation_id" => "1",
                    "request_id" => child_req_id,
                    "submission_id" => to_string(receipt.submission_id),
                    "status" => "steered",
                    "queue_status" => receipt.status,
                    "mode" => "steer"
                  },
                  is_error: false,
                  diagnostic: nil
                }
              },
              state
            )

          {:error, {:conflict, "conversation_idle"}} ->
            commit_tool_result(
              %{
                cid: cid,
                task: running_task,
                now: System.system_time(:millisecond),
                apply_effects: apply_effects_fn,
                output: %{
                  content: [
                    %{
                      "type" => "text",
                      "text" =>
                        "Subagent #{child_sid} is currently idle; use mode \"wait\" or \"start\" to send a follow-up turn."
                    }
                  ],
                  details: %{
                    "child_session_id" => child_sid,
                    "request_id" => child_req_id,
                    "mode" => "steer",
                    "diagnostic" => "conversation_idle"
                  },
                  is_error: true,
                  diagnostic: "conversation_idle"
                }
              },
              state
            )

          {:error, reason} ->
            diagnostic = Settlement.format_diagnostic(reason)

            commit_tool_result(
              %{
                cid: cid,
                task: running_task,
                now: System.system_time(:millisecond),
                apply_effects: apply_effects_fn,
                output: %{
                  content: [
                    %{
                      "type" => "text",
                      "text" => Settlement.format_error_message(child_sid, reason)
                    }
                  ],
                  details: %{
                    "child_session_id" => child_sid,
                    "request_id" => child_req_id,
                    "mode" => "steer",
                    "diagnostic" => diagnostic
                  },
                  is_error: true,
                  diagnostic: diagnostic
                }
              },
              state
            )
        end
    end
  end

  defp dispatch_abort(
         %{
           cid: cid,
           task: tool_task,
           args: validated_args,
           target: target_entry,
           now: now,
           apply_effects: apply_effects_fn
         },
         state
       ) do
    child_sid = target_entry.session_id
    child_req_id = "sub:#{state.session_id}:#{tool_task.id}"
    reason = validated_args["reason"] || "aborted_by_parent"

    memos = %{
      "mode" => "abort",
      "spawning_new" => false,
      "child_session_id" => child_sid,
      "child_conversation_id" => 1,
      "child_request_id" => child_req_id,
      "reason" => reason
    }

    case commit_running_intent(cid, tool_task, memos, now, state) do
      {:error, state} ->
        state

      {:ok, running_task, state} ->
        child_opts = child_daemon_opts(state)

        envelope = %{
          "version" => 1,
          "request_id" => child_req_id,
          "conversation_id" => "1",
          "command" => "abort",
          "args" => %{"reason" => reason}
        }

        case Daemon.execute_command(child_sid, envelope, child_opts) do
          {:ok, _receipt} ->
            commit_tool_result(
              %{
                cid: cid,
                task: running_task,
                now: System.system_time(:millisecond),
                apply_effects: apply_effects_fn,
                output: %{
                  content: [
                    %{
                      "type" => "text",
                      "text" => "Aborted subagent #{child_sid} (reason: #{reason})."
                    }
                  ],
                  details: %{
                    "child_session_id" => child_sid,
                    "child_conversation_id" => "1",
                    "request_id" => child_req_id,
                    "status" => "aborted",
                    "reason" => reason,
                    "mode" => "abort"
                  },
                  is_error: false,
                  diagnostic: nil
                }
              },
              state
            )

          {:error, err} ->
            diagnostic = Settlement.format_diagnostic(err)

            commit_tool_result(
              %{
                cid: cid,
                task: running_task,
                now: System.system_time(:millisecond),
                apply_effects: apply_effects_fn,
                output: %{
                  content: [
                    %{
                      "type" => "text",
                      "text" => Settlement.format_error_message(child_sid, err)
                    }
                  ],
                  details: %{
                    "child_session_id" => child_sid,
                    "request_id" => child_req_id,
                    "mode" => "abort",
                    "diagnostic" => diagnostic
                  },
                  is_error: true,
                  diagnostic: diagnostic
                }
              },
              state
            )
        end
    end
  end

  # Dispatch, RPC, and persistence helpers

  defp child_input_memos(mode, %{cid: cid, task: task, args: args, target: target}, state) do
    agent = state.docs[cid]["agent"]

    %{
      "mode" => mode,
      "spawning_new" => is_nil(target),
      "child_session_id" =>
        if(target, do: target.session_id, else: mint_child_session_id(state.session_id, task.id)),
      "child_conversation_id" => 1,
      "child_request_id" => "sub:#{state.session_id}:#{task.id}",
      "at_entry_id" => task.checkpoint["assistant_entry_id"],
      "cwd" => if(target, do: target.cwd, else: args["cwd"]),
      "model" =>
        if(target, do: nil, else: args["model"] || agent["model"] || state.default_model),
      "thinking" => if(target, do: nil, else: args["thinking"] || agent["thinking"] || "medium"),
      "read_only" => args["read_only"] == true,
      "title" => args["title"],
      "prompt" => args["prompt"]
    }
  end

  defp dispatch_and_watch(tool_task, state) do
    memos = tool_task.memos
    child_sid = memos["child_session_id"]
    child_cid = memos["child_conversation_id"] || 1
    child_req_id = memos["child_request_id"]

    child_opts = child_daemon_opts(state, tool_task)

    submission = %{
      session_id: child_sid,
      conversation_id: child_cid,
      request_id: child_req_id,
      prompt: memos["prompt"],
      when_busy: "follow_up",
      when_idle: "start"
    }

    case ensure_child_submission(submission, tool_task, child_opts, state) do
      :ok ->
        Watches.watch_and_track(child_sid, child_req_id, tool_task.id, state)

      {:error, :daemon_draining} ->
        state

      {:error, diagnostic, _message} ->
        send(self(), {:subagent_failed, tool_task.id, {:conflict, diagnostic}})
        state

      {:error, reason} ->
        send(self(), {:subagent_failed, tool_task.id, reason})
        state
    end
  end

  defp ensure_child_submission(submission, tool_task, child_opts, state) do
    case Daemon.get_submission(submission.session_id, submission.request_id, child_opts) do
      {:ok, _outcome} ->
        # Reattach without replaying submit or reauthorizing already-admitted work.
        :ok

      {:error, :not_found} ->
        # A committed wait is not authority to initiate missing work after recovery.
        cid = tool_task.checkpoint["conversation_id"]

        with :ok <- CodeMode.admission_error(tool_task, state, cid),
             :ok <- maybe_create_child_session(cid, tool_task, child_opts, state),
             {:ok, _receipt} <- submit_child_input(submission, child_opts) do
          :ok
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp maybe_create_child_session(cid, tool_task, child_opts, state) do
    memos = tool_task.memos

    if memos["spawning_new"] do
      create_params = child_create_params(cid, tool_task, state)

      case Daemon.create_session(create_params, child_opts) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp live_create_params(cid, task, state) do
    params = child_create_params(cid, task, state)

    case state.docs[cid]["agent"]["budget"] do
      budget when is_map(budget) and map_size(budget) > 0 ->
        Map.update(params, "agent", %{"budget" => budget}, &Map.put(&1, "budget", budget))

      _ ->
        params
    end
  end

  defp child_create_params(cid, tool_task, state) do
    memos = tool_task.memos

    child_agent =
      %{}
      |> maybe_put("model", memos["model"])
      |> maybe_put("thinking", memos["thinking"])
      |> maybe_put_read_only_tools(memos["read_only"] == true)

    parent_param =
      %{
        "session_id" => state.session_id,
        "conversation_id" => to_string(cid),
        "task_id" => to_string(tool_task.id)
      }
      |> maybe_put("at_entry_id", if(memos["at_entry_id"], do: to_string(memos["at_entry_id"])))

    %{
      "session_id" => memos["child_session_id"],
      "env_id" => state.env_id,
      "cwd" => memos["cwd"] || state.cwd,
      "role" => "subagent",
      "parent" => parent_param
    }
    |> maybe_put("title", memos["title"])
    |> maybe_put_non_empty_map("agent", child_agent)
  end

  defp submit_child_input(
         %{
           session_id: child_sid,
           conversation_id: child_cid,
           request_id: child_req_id,
           prompt: prompt,
           when_busy: when_busy,
           when_idle: when_idle
         },
         child_opts
       ) do
    envelope = %{
      "version" => 1,
      "request_id" => child_req_id,
      "conversation_id" => to_string(child_cid),
      "command" => "submit",
      "args" => %{
        "type" => "input",
        "content" => prompt,
        "when_busy" => when_busy,
        "when_idle" => when_idle
      }
    }

    Daemon.execute_command(child_sid, envelope, child_opts)
  end

  defp commit_waiting_tool(cid, waiting_task, child_sid, mode, state) do
    call_id = waiting_task.checkpoint["call_id"]

    live =
      put_subagent_live(state.docs[cid]["live"], %{
        call_id: call_id,
        status: "waiting",
        child_session_id: child_sid,
        mode: mode,
        task_id: waiting_task.id,
        model: waiting_task.memos["model"],
        thinking: waiting_task.memos["thinking"]
      })

    state =
      state
      |> State.put_task(waiting_task)
      |> State.put_doc(cid, "live", live)

    case Storage.commit(state.store, [
           [
             {:put_task, waiting_task},
             {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
           ]
         ]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}

        state =
          Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
            "live" => [["set", ["tools", call_id], get_in(live, ["tools", call_id])]]
          })

        {:ok, state}

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        {:error, %{state | storage_failed: true}}
    end
  end

  defp commit_running_intent(cid, tool_task, memos, now, state) do
    {:ok, attempt_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}
    call_id = tool_task.checkpoint["call_id"]

    running_task = %{
      Task.start_running(tool_task, attempt_id, now, %{
        "phase" => "dispatch",
        "replay" => "unsafe"
      })
      | memos: memos
    }

    live =
      put_subagent_live(state.docs[cid]["live"], %{
        call_id: call_id,
        status: "running",
        child_session_id: memos["child_session_id"],
        mode: memos["mode"],
        task_id: tool_task.id,
        model: memos["model"],
        thinking: memos["thinking"]
      })

    state =
      state
      |> State.put_task(running_task)
      |> State.put_doc(cid, "live", live)

    case Storage.commit(state.store, [
           [
             {:put_task, running_task},
             {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}
           ]
         ]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}

        state =
          Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
            "live" => [["set", ["tools", call_id], get_in(live, ["tools", call_id])]]
          })

        {:ok, running_task, state}

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        {:error, %{state | storage_failed: true}}
    end
  end

  defp commit_tool_result(
         %{
           cid: cid,
           task: tool_task,
           output: out_map,
           now: now,
           apply_effects: apply_effects_fn
         },
         state
       ) do
    call_id = tool_task.checkpoint["call_id"]
    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    entry_data = %{
      "tool_call_id" => call_id,
      "name" => "subagent",
      "content" => Schema.to_json_map(Map.get(out_map, :content, [])),
      "details" => Schema.to_json_map(Map.get(out_map, :details, %{})),
      "is_error" => Map.get(out_map, :is_error, false) == true,
      "diagnostic" => Map.get(out_map, :diagnostic)
    }

    entry = State.build_entry(entry_id, cid, "tool_result", entry_data, now)
    state = State.record_entry(state, cid, entry_id)

    done_task =
      Task.complete(
        tool_task,
        %{
          "entry_id" => entry_id,
          "is_error" => entry_data["is_error"],
          "diagnostic" => entry_data["diagnostic"]
        },
        now
      )

    live = State.put_tool_status(state.docs[cid]["live"], call_id, "done")
    state = state |> State.put_task(done_task) |> State.put_doc(cid, "live", live)

    {:batch, staged, state} =
      Tools.stage_after_tool_settled(
        %{cid: cid, task: done_task, entry: entry, live: live, effects: []},
        state,
        now
      )

    case Storage.commit(state.store, [staged.writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state =
          Stream.apply_committed_batches([staged], [batch_seq], %{state | store: committed_store})

        apply_effects_fn.(staged.effects, state)

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        %{state | storage_failed: true}
    end
  end

  defp validate_mode_args(mode, prompt, target_sid, validated_args) do
    cond do
      mode in ["wait", "start", "steer"] and
          not (is_binary(prompt) and byte_size(String.trim(prompt)) > 0) ->
        {:error, "invalid_arguments", "prompt must be a non-empty string for mode #{mode}"}

      mode in ["await", "steer", "abort"] and not (is_binary(target_sid) and target_sid != "") ->
        {:error, "invalid_arguments", "session_id is required for mode #{mode}"}

      target_sid && validated_args["cwd"] ->
        {:error, "invalid_arguments", "cwd can only be set when spawning a new subagent"}

      true ->
        :ok
    end
  end

  defp validate_spawn_model(%{"model" => _}, target_sid, _state) when is_binary(target_sid) do
    {:error, "invalid_arguments",
     "model only configures a newly spawned subagent; an existing child keeps its own model"}
  end

  defp validate_spawn_model(%{"thinking" => _}, target_sid, _state)
       when is_binary(target_sid) do
    {:error, "invalid_arguments",
     "thinking only configures a newly spawned subagent; an existing child keeps its own thinking level"}
  end

  defp validate_spawn_model(%{"model" => model}, nil, state) do
    provider = state.provider_mod

    ModelGuidance.validate(model, provider, state.provider_config)
  end

  defp validate_spawn_model(_, _, _), do: :ok

  defp resolve_spawn_cwd(%{"cwd" => cwd} = args, nil, state) do
    case ExecutionEnv.bind_canonical_cwd(state.execution_env, cwd) do
      {:ok, env} ->
        {:ok, Map.put(args, "cwd", ExecutionEnv.cwd(env))}

      {:error, reason} ->
        {:error, "invalid_cwd",
         "Cannot use working directory #{inspect(cwd)}: #{inspect(reason)}"}
    end
  end

  defp resolve_spawn_cwd(args, nil, state), do: {:ok, Map.put(args, "cwd", state.cwd)}
  defp resolve_spawn_cwd(args, _target, _state), do: {:ok, args}

  defp resolve_target_and_guards(_mode, nil, state) do
    depth = parent_depth(state)
    max_depth = Map.get(state, :max_subagent_depth, 1)

    if depth >= max_depth do
      {:error, "max_depth_exceeded",
       "Subagent depth limit exceeded (current depth #{depth}, max #{max_depth})."}
    else
      {:ok, nil}
    end
  end

  defp resolve_target_and_guards(_mode, target_sid, state) when is_binary(target_sid) do
    table = Map.get(state, :catalog_table, :h_catalog)

    case Catalog.get_session(target_sid, table) do
      {:error, :not_found} ->
        {:error, "child_not_found", "Child session not found: #{target_sid}"}

      {:ok, entry} ->
        cond do
          get_in(entry, [:parent, :session_id]) != state.session_id ->
            {:error, "forbidden_target",
             "Session #{target_sid} is not a direct child of #{state.session_id}."}

          entry.status == "quarantined" ->
            {:error, "child_quarantined",
             "Child session #{target_sid} is quarantined: #{entry.quarantine_reason || "quarantined"}"}

          true ->
            {:ok, entry}
        end
    end
  end

  defp latest_tracked_request_id(state, target_sid) do
    candidates =
      state.tasks
      |> Map.values()
      |> Enum.filter(fn t ->
        t.kind == "tool_call" and t.checkpoint["name"] == "subagent" and
          t.memos["child_session_id"] == target_sid and
          is_binary(t.memos["child_request_id"]) and
          t.memos["mode"] in ["start", "wait", "steer"] and
          get_in(t.outcome || %{}, ["is_error"]) != true
      end)
      |> Enum.sort_by(& &1.id, :desc)

    preferred = List.first(candidates)

    if preferred, do: preferred.memos["child_request_id"], else: nil
  end

  defp put_subagent_live(
         live,
         %{
           call_id: call_id,
           status: status,
           child_session_id: child_sid,
           mode: mode,
           task_id: task_id
         } = info
       ) do
    existing =
      get_in(live, ["tools", call_id]) ||
        %{"id" => call_id, "name" => "subagent", "output" => ""}

    updated_slot =
      existing
      |> Map.put("status", status)
      |> maybe_put("task_id", if(task_id, do: to_string(task_id)))
      |> maybe_put("child_session_id", child_sid)
      |> maybe_put("mode", mode)
      |> maybe_put("model", info[:model])
      |> maybe_put("thinking", info[:thinking])

    tools = Map.get(live || %{}, "tools") || %{}
    Map.put(live || %{}, "tools", Map.put(tools, call_id, updated_slot))
  end

  defp mint_child_session_id(parent_sid, task_id) do
    suffix = "-sub-#{task_id}"
    max_prefix = 128 - byte_size(suffix)
    prefix = String.slice(parent_sid, 0, max_prefix)
    "#{prefix}#{suffix}"
  end

  defp parent_depth(state) do
    get_in(state, [:session_meta, :parent, :depth]) || 0
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp maybe_put_read_only_tools(map, true), do: Map.put(map, "tools", @read_only_tools)
  defp maybe_put_read_only_tools(map, false), do: map

  defp maybe_put_non_empty_map(map, key, submap) when map_size(submap) > 0,
    do: Map.put(map, key, submap)

  defp maybe_put_non_empty_map(map, _key, _submap), do: map
end
