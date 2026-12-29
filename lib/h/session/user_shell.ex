defmodule H.Session.UserShell do
  @moduledoc """
  Durable backend lifecycle for user-invoked shell commands (`!` / `!!`).

  Enforces `expected_seq` conflict guards, persists `"user_shell"` task intent
  before spawning workers on the bound `H.ExecutionEnv`, coordinates per-workspace
  mutating leases via `H.WorkspaceLease`, supports cooperative and immediate
  `abort_ref` cancellation, and never replays unsafe interrupted work across
  worker crashes or VM restarts.
  """

  require Logger

  alias H.{Document, ExecutionEnv, Schema, Storage, Submission, Task}
  alias H.Session.LiveOutput

  alias H.Session.Server.{
    ConversationEvents,
    Ephemeral,
    StagedBatch,
    State,
    Stream,
    Submissions,
    Worker,
    WorkspaceWait
  }

  @default_timeout_ms 120_000

  @doc "Validates external `user_shell` command arguments."
  @spec validate_args(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_args(raw_args) do
    Schema.validate_map(raw_args, [
      {:command, :non_empty_string, required: true},
      {:include_in_context, :boolean, required: true},
      {:expected_seq, {:int, min: 0}, required: true}
    ])
  end

  @doc "Returns `true` if a `generation`, `user_shell`, or `compaction` run is active in `cid`."
  @spec busy?(map(), pos_integer()) :: boolean()
  def busy?(state, cid) when is_map(state) and is_integer(cid) do
    State.conversation_busy?(state, cid)
  end

  @doc "Returns `true` for unsafe `user_shell` tasks that must never replay on recovery."
  @spec unsafe_task?(map()) :: boolean()
  def unsafe_task?(%{kind: "user_shell"}), do: true
  def unsafe_task?(_task), do: false

  @doc """
  Stages a `user_shell` command batch after verifying `expected_seq` and
  conversation idle state. Persists task intent (`status: "pending"`,
  `replay: "unsafe"`) before spawning.
  """
  @spec stage(
          term(),
          pos_integer(),
          String.t(),
          String.t(),
          map(),
          map(),
          integer()
        ) ::
          {:immediate, term(), {:error, term()}, [term()], map()}
          | {:batch, map(), map()}
  def stage(
        from,
        cid,
        req_id,
        fp,
        args,
        state,
        now \\ System.system_time(:millisecond)
      ) do
    expected_seq = Map.get(args, :expected_seq)
    conv_seq = Map.get(state.conv_last_seq, cid, state.seq)

    cond do
      not (is_integer(expected_seq) and expected_seq >= 0) ->
        {:immediate, from,
         {:error, {:bad_request, "expected_seq must be a non-negative integer"}}, [], state}

      expected_seq not in [conv_seq, state.seq, Map.get(state, :idle_resume_seq)] ->
        {:immediate, from, {:error, {:conflict, "expected_seq mismatch"}}, [], state}

      busy?(state, cid) ->
        {:immediate, from, {:error, {:conflict, "conversation_busy"}}, [], state}

      true ->
        {:ok, sub_id, store} = Storage.mint_id(state.store)
        {:ok, task_id, store} = Storage.mint_id(store)
        state = %{state | store: store}

        command = args.command
        include_in_context = args.include_in_context == true

        sub =
          Submission.new(%{
            id: sub_id,
            request_id: req_id,
            fingerprint: fp,
            kind: "user_shell",
            status: "placed",
            conversation_id: cid,
            created_at: now
          })

        task =
          Task.new(%{
            id: task_id,
            kind: "user_shell",
            owner: {:conversation, cid},
            status: "pending",
            checkpoint: %{
              "conversation_id" => cid,
              "command" => command,
              "include_in_context" => include_in_context,
              "phase" => "pending",
              "replay" => "unsafe",
              "submission_ids" => [sub_id]
            },
            created_at: now
          })

        next_live = %{
          "user_shell" => %{
            "task_id" => to_string(task_id),
            "command" => command,
            "include_in_context" => include_in_context,
            "status" => "pending",
            "output" => ""
          }
        }

        state =
          state
          |> State.put_task(task)
          |> State.put_doc(cid, "live", next_live)

        writes = [
          {:check, {:unique_request_id, req_id, fp}},
          {:put_submission, sub},
          {:put_task, task},
          {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
        ]

        staged = %StagedBatch{
          raw_item:
            {:command, from,
             %{command: "user_shell", conversation_id: cid, request_id: req_id, args: args}},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
          },
          submissions: [sub],
          effects: [{:spawn_user_shell, cid, task_id}],
          reply_from: from,
          receipt: Submission.to_receipt(sub, state.seq)
        }

        {:batch, staged, state}
    end
  end

  @doc """
  Acquires the workspace lease, persists `"running"` task state before spawning,
  and launches the supervised worker executing on `state.execution_env`.
  """
  @spec spawn_worker(pos_integer(), pos_integer(), map(), keyword()) :: map()
  def spawn_worker(cid, task_id, state, opts \\ []) do
    case Map.get(state.tasks, task_id) do
      %{kind: "user_shell", status: "pending"} = task ->
        now = System.system_time(:millisecond)
        command = task.checkpoint["command"]

        case bind_shell_env(state.execution_env, task.checkpoint["exec_cwd"]) do
          {:error, reason} ->
            commit_immediate_failure(
              cid,
              task,
              reason,
              "Bound execution environment is unavailable (#{reason}).",
              state,
              now
            )

          {:ok, env} ->
            cwd = ExecutionEnv.cwd(env)
            task = put_in(task.checkpoint["exec_cwd"], cwd)

            case WorkspaceWait.acquire(cid, task, {state.env_id, cwd}, state) do
              {:waiting, state} ->
                state

              {:ok, state} ->
                {:ok, attempt_id, store} = Storage.mint_id(state.store)
                state = %{state | store: store}

                running_task =
                  Task.start_running(task, attempt_id, now, %{
                    "phase" => "execute",
                    "replay" => "unsafe"
                  })

                live = put_user_shell_status(state.docs[cid]["live"], "running")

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
                  {:error, io_err} ->
                    Logger.error(
                      "Session #{state.session_id} user_shell intent commit failed: #{inspect(io_err)}"
                    )

                    state = State.release_lease(cid, state)
                    send(self(), {:stop_storage_failed, io_err})
                    %{state | storage_failed: true}

                  {:ok, %{seqs: [batch_seq]}, committed_store} ->
                    state = %{state | store: committed_store, seq: batch_seq}

                    state =
                      Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
                        "live" => [["replace", live]]
                      })

                    server_pid = self()
                    inc = state.incarnation
                    abort_ref = make_ref()

                    timeout_ms =
                      Keyword.get(
                        opts,
                        :timeout_ms,
                        Map.get(state, :user_shell_timeout_ms, @default_timeout_ms)
                      )

                    exec_opts =
                      [
                        timeout_ms: timeout_ms,
                        abort_ref: abort_ref,
                        session_id: state.session_id,
                        incarnation: inc,
                        task_id: task_id,
                        attempt_id: attempt_id,
                        on_output:
                          LiveOutput.limit(fn chunk ->
                            send(
                              server_pid,
                              {:user_shell_output, inc, task_id, attempt_id, cid, chunk}
                            )
                          end)
                      ]
                      |> maybe_put_kw(
                        :lease_ms,
                        Keyword.get(opts, :lease_ms, Map.get(state, :user_shell_lease_ms))
                      )

                    worker_spec = %{
                      server_pid: server_pid,
                      inc: inc,
                      task_id: task_id,
                      attempt_id: attempt_id,
                      env: env,
                      command: command,
                      exec_opts: exec_opts
                    }

                    {:ok, worker_pid} =
                      Elixir.Task.Supervisor.start_child(
                        state.task_sup,
                        __MODULE__,
                        :run_shell_worker,
                        [%H.Credentials.Redacted{value: worker_spec}]
                      )

                    ref = Process.monitor(worker_pid)

                    worker_info = %Worker{
                      task_id: task_id,
                      conv_id: cid,
                      kind: :user_shell,
                      pid: worker_pid,
                      monitor_ref: ref,
                      abort_ref: abort_ref,
                      started_at: now,
                      deadline_mono_ms: System.monotonic_time(:millisecond) + timeout_ms
                    }

                    %{state | workers: Map.put(state.workers, attempt_id, worker_info)}
                end
            end
        end

      _ ->
        state
    end
  end

  @doc false
  def run_shell_worker(%H.Credentials.Redacted{value: spec}),
    do: run_shell_worker(spec)

  def run_shell_worker(%{
        server_pid: server_pid,
        inc: inc,
        task_id: task_id,
        attempt_id: attempt_id,
        env: env,
        command: command,
        exec_opts: exec_opts
      }) do
    Process.flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    t0 = System.monotonic_time(:millisecond)
    res = ExecutionEnv.exec(env, {:shell, command}, exec_opts)
    dur = max(0, System.monotonic_time(:millisecond) - t0)
    send(server_pid, {:worker_done, inc, task_id, attempt_id, {:user_shell_result, dur, res}})
  end

  @doc "Requests cooperative cancellation of an active `user_shell` worker via `abort_ref`."
  @spec cancel_worker(pos_integer(), map()) :: :ok | :not_found
  def cancel_worker(task_id, state) when is_map(state) do
    case Enum.find(state.workers, fn {_aid, w} ->
           w.task_id == task_id and w.kind == :user_shell
         end) do
      {_aid, %{pid: pid, abort_ref: abort_ref}} when is_pid(pid) and not is_nil(abort_ref) ->
        send(pid, {:abort_exec, abort_ref})
        :ok

      _ ->
        :not_found
    end
  end

  @doc "Buffers streamed `user_shell` output chunks into ephemeral `live` state."
  @spec handle_output(map(), pos_integer(), pos_integer(), term()) :: map()
  def handle_output(state, cid, tid, chunk) do
    Stream.handle_user_shell_output(state, cid, tid, chunk)
  end

  @doc "Merges buffered ephemeral `user_shell` output into `live`."
  @spec merge_ephemeral(map(), Ephemeral.t() | nil) :: map()
  def merge_ephemeral(live, eph), do: Stream.merge_user_shell_ephemeral(live, eph)

  @doc "Stages completion of a `user_shell` worker result."
  @spec stage_done(
          pos_integer(),
          pos_integer(),
          {:user_shell_result, non_neg_integer(), term()},
          map()
        ) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_done(tid, attempt_id, {:user_shell_result, duration_ms, exec_res}, state) do
    {worker, workers} = Map.pop(state.workers, attempt_id)
    if worker, do: Process.demonitor(worker.monitor_ref, [:flush])
    state = %{state | workers: workers}

    case Map.get(state.tasks, tid) do
      nil ->
        {:skip, state}

      %{status: "terminal"} ->
        {:skip, state}

      shell_task ->
        now = System.system_time(:millisecond)
        cid = shell_task.checkpoint["conversation_id"]
        command = shell_task.checkpoint["command"]
        include_in_context = shell_task.checkpoint["include_in_context"] == true

        eph = Map.get(state.ephemeral, cid)
        live = merge_ephemeral(state.docs[cid]["live"], eph)
        state = Stream.clear_ephemeral_for_conv(state, cid)

        partial_fallback = get_in(live, ["user_shell", "output"]) || ""

        entry_data =
          build_result_entry_data(
            command,
            include_in_context,
            exec_res,
            duration_ms,
            partial_fallback
          )

        {:ok, entry_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store}

        entry = State.build_entry(entry_id, cid, "user_shell", entry_data, now)
        state = State.record_entry(state, cid, entry_id)

        {settled_task, sub_mode, sub_val} =
          if entry_data["cancelled"] do
            {
              %{
                Task.abort(shell_task, "aborted", now)
                | outcome: %{"status" => "aborted", "reason" => "aborted", "entry_id" => entry_id}
              },
              :unanswered,
              "aborted"
            }
          else
            diagnostic = entry_data["diagnostic"]

            task =
              Task.complete(
                shell_task,
                %{
                  "status" => "done",
                  "entry_id" => entry_id,
                  "is_error" => entry_data["is_error"],
                  "diagnostic" => diagnostic
                },
                now
              )

            if diagnostic in ["timeout", "lease_expired", "exec_failed"] do
              {task, :unanswered, diagnostic}
            else
              {task, :done, entry_id}
            end
          end

        sub_ids = shell_task.checkpoint["submission_ids"] || []
        {sub_writes, state} = Submissions.settle(sub_ids, sub_mode, sub_val, state, now)

        next_live = Map.delete(live, "user_shell")

        state =
          state
          |> State.put_task(settled_task)
          |> State.put_doc(cid, "live", next_live)

        writes =
          [{:append_entry, entry}, {:put_task, settled_task}] ++
            sub_writes ++
            [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

        staged = %StagedBatch{
          raw_item: {:worker_done, tid, attempt_id, {:user_shell_result, duration_ms, exec_res}},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{
              entries: [entry],
              doc_ops: %{"live" => [["replace", next_live]]}
            }
          },
          effects: [{:release_lease, cid}]
        }

        {:batch, staged, state}
    end
  end

  @doc """
  Stages failure when a `user_shell` worker crashes abnormally. Never replays
  unsafe work; preserves any streamed partial output.
  """
  @spec stage_crashed(pos_integer(), pos_integer(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_crashed(tid, attempt_id, _reason, state) do
    {worker, workers} = Map.pop(state.workers, attempt_id)
    if worker, do: Process.demonitor(worker.monitor_ref, [:flush])
    state = %{state | workers: workers}

    case Map.get(state.tasks, tid) do
      nil ->
        {:skip, state}

      %{status: "terminal"} ->
        {:skip, state}

      shell_task ->
        now = System.system_time(:millisecond)
        cid = shell_task.checkpoint["conversation_id"]
        eph = Map.get(state.ephemeral, cid)
        live = merge_ephemeral(state.docs[cid]["live"], eph)
        state = Stream.clear_ephemeral_for_conv(state, cid)

        {writes, state} = settle_interrupted(shell_task, live, state, now)
        next_live = state.docs[cid]["live"]

        appended =
          Enum.flat_map(writes, fn
            {:append_entry, e} -> [e]
            _ -> []
          end)

        staged = %StagedBatch{
          raw_item: {:worker_crashed, tid, attempt_id, :crash},
          writes: writes,
          conv_events: %{
            cid => %ConversationEvents{
              entries: appended,
              doc_ops: %{"live" => [["replace", next_live]]}
            }
          },
          effects: [{:release_lease, cid}]
        }

        {:batch, staged, state}
    end
  end

  @doc """
  Stages immediate cancellation of an active `user_shell` task during session `abort`.
  Captures partial output, marks entry cancelled, aborts task, and returns worker
  termination + lease release effects.
  """
  @spec stage_abort(map(), pos_integer(), String.t(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()]}
  def stage_abort(shell_task, cid, reason, state, now) do
    eph = Map.get(state.ephemeral, cid)
    live = merge_ephemeral(state.docs[cid]["live"], eph)
    state = Stream.clear_ephemeral_for_conv(state, cid)

    command = shell_task.checkpoint["command"]
    include_in_context = shell_task.checkpoint["include_in_context"] == true
    partial_out = get_in(live, ["user_shell", "output"]) || ""

    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    entry_data = %{
      "command" => command,
      "output" => partial_out,
      "exit_code" => nil,
      "cancelled" => true,
      "truncated" => false,
      "skipped_bytes" => 0,
      "full_output_path" => nil,
      "include_in_context" => include_in_context,
      "is_error" => true,
      "diagnostic" => "aborted",
      "duration_ms" => nil
    }

    entry = State.build_entry(entry_id, cid, "user_shell", entry_data, now)
    state = State.record_entry(state, cid, entry_id)

    aborted_task = %{
      Task.abort(shell_task, reason, now)
      | outcome: %{"status" => "aborted", "reason" => reason, "entry_id" => entry_id}
    }

    sub_ids = shell_task.checkpoint["submission_ids"] || []
    {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, reason, state, now)

    next_live = Map.delete(live, "user_shell")

    state =
      state
      |> State.put_task(aborted_task)
      |> State.put_doc(cid, "live", next_live)

    writes =
      [{:append_entry, entry}, {:put_task, aborted_task}] ++
        sub_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    kill_effects = State.worker_kill_effects(state, shell_task.id)

    {writes, state, kill_effects ++ [{:release_lease, cid}]}
  end

  @doc """
  Reconciles a non-terminal `user_shell` task (`"running"` or `"pending"`) on
  session open / VM restart. Because `user_shell` is unsafe, it NEVER replays;
  any persisted partial output is recorded in an interrupted entry.
  """
  @spec recover_on_open(map(), map(), integer()) :: {[H.Storage.write()], map()}
  def recover_on_open(shell_task, state, now) do
    cid = shell_task.checkpoint["conversation_id"]
    live = state.docs[cid]["live"] || %{}
    settle_interrupted(shell_task, live, state, now)
  end

  # Internal helpers

  defp settle_interrupted(shell_task, live, state, now) do
    cid = shell_task.checkpoint["conversation_id"]
    command = shell_task.checkpoint["command"]
    include_in_context = shell_task.checkpoint["include_in_context"] == true
    partial_out = get_in(live, ["user_shell", "output"]) || ""

    {:ok, entry_id, store} = Storage.mint_id(state.store)
    state = %{state | store: store}

    entry_data = %{
      "command" => command,
      "output" => partial_out,
      "exit_code" => nil,
      "cancelled" => false,
      "truncated" => false,
      "skipped_bytes" => 0,
      "full_output_path" => nil,
      "include_in_context" => include_in_context,
      "is_error" => true,
      "diagnostic" => "interrupted",
      "duration_ms" => nil
    }

    entry = State.build_entry(entry_id, cid, "user_shell", entry_data, now)
    state = State.record_entry(state, cid, entry_id)

    done_task =
      Task.complete(
        shell_task,
        %{"status" => "interrupted", "reason" => "interrupted", "entry_id" => entry_id},
        now
      )

    sub_ids = shell_task.checkpoint["submission_ids"] || []
    {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, "interrupted", state, now)

    next_live =
      live
      |> Map.delete("user_shell")
      |> Map.delete("workspace_wait")

    state =
      state
      |> State.put_task(done_task)
      |> State.put_doc(cid, "live", next_live)

    writes =
      [{:append_entry, entry}, {:put_task, done_task}] ++
        sub_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    {writes, state}
  end

  defp commit_immediate_failure(cid, task, reason, message, state, now) do
    done_task = Task.complete(task, %{"status" => "failed", "reason" => reason}, now)
    sub_ids = task.checkpoint["submission_ids"] || []
    {sub_writes, state} = Submissions.settle(sub_ids, :unanswered, reason, state, now)

    next_live =
      (state.docs[cid]["live"] || %{})
      |> Map.delete("user_shell")
      |> Map.delete("workspace_wait")
      |> Map.put("run_failure", %{"reason" => reason, "message" => message})

    state =
      state
      |> State.put_task(done_task)
      |> State.put_doc(cid, "live", next_live)

    writes =
      [{:put_task, done_task}] ++
        sub_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    case Storage.commit(state.store, [writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        state = %{state | store: committed_store, seq: batch_seq}
        state = State.release_lease(cid, state)

        state =
          Stream.broadcast_commit_frame(state, cid, batch_seq, [], %{
            "live" => [["replace", next_live]]
          })

        Stream.broadcast_settled_submissions(state, writes, batch_seq)

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})
        %{state | storage_failed: true}
    end
  end

  defp build_result_entry_data(command, include_in_context, {:ok, result}, duration_ms, _fallback) do
    exit_code = Map.get(result, :exit_code)
    is_error = exit_code != 0

    %{
      "command" => command,
      "output" => Map.get(result, :output) || "",
      "exit_code" => exit_code,
      "cancelled" => false,
      "truncated" => Map.get(result, :truncated, false) == true,
      "skipped_bytes" => Map.get(result, :skipped_bytes, 0) || 0,
      "full_output_path" => Map.get(result, :full_output_path),
      "include_in_context" => include_in_context,
      "is_error" => is_error,
      "diagnostic" => if(is_error, do: "exit_code", else: nil),
      "duration_ms" => duration_ms
    }
  end

  defp build_result_entry_data(
         command,
         include_in_context,
         {:error, %{reason: reason} = err},
         duration_ms,
         _fallback
       ) do
    cancelled? = reason == :aborted

    diagnostic =
      case reason do
        :aborted -> "aborted"
        :timeout -> "timeout"
        :lease_expired -> "lease_expired"
        other -> to_string(other)
      end

    %{
      "command" => command,
      "output" => Map.get(err, :output) || "",
      "exit_code" => nil,
      "cancelled" => cancelled?,
      "truncated" => Map.get(err, :truncated, false) == true,
      "skipped_bytes" => Map.get(err, :skipped_bytes, 0) || 0,
      "full_output_path" => Map.get(err, :full_output_path),
      "include_in_context" => include_in_context,
      "is_error" => true,
      "diagnostic" => diagnostic,
      "duration_ms" => duration_ms
    }
  end

  defp build_result_entry_data(
         command,
         include_in_context,
         {:error, reason},
         duration_ms,
         partial_fallback
       ) do
    output =
      if partial_fallback != "" do
        partial_fallback <> "\n\nCommand failed: #{inspect(reason)}"
      else
        "Command failed to start: #{inspect(reason)}"
      end

    %{
      "command" => command,
      "output" => output,
      "exit_code" => nil,
      "cancelled" => false,
      "truncated" => false,
      "skipped_bytes" => 0,
      "full_output_path" => nil,
      "include_in_context" => include_in_context,
      "is_error" => true,
      "diagnostic" => "exec_failed",
      "duration_ms" => duration_ms
    }
  end

  defp bind_shell_env({mod, _} = env, pinned) when is_atom(mod) do
    case ExecutionEnv.bind_canonical_cwd(env, pinned || ExecutionEnv.cwd(env),
           exact: is_binary(pinned)
         ) do
      {:ok, _} = ok -> ok
      {:error, :cwd_changed} -> {:error, "cwd_changed"}
      {:error, _} -> {:error, "cwd_unavailable"}
    end
  end

  defp bind_shell_env(_, _), do: {:error, "missing_execution_env"}

  defp put_user_shell_status(live, status) when is_map(live) do
    if is_map(Map.get(live, "user_shell")) do
      put_in(live, ["user_shell", "status"], status)
    else
      live
    end
  end

  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, key, val), do: Keyword.put(opts, key, val)
end
