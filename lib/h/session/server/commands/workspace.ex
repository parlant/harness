defmodule H.Session.Server.Commands.Workspace do
  @moduledoc false

  alias H.{Document, Storage, Submission, WorkspaceLayout, WorkspacePresets}
  alias H.Session.Server.Commands.Context
  alias H.Session.Server.{ConversationEvents, StagedBatch, State, Stream}

  @spec stage_workspace(Context.t(), map()) ::
          {:immediate, term(), term(), [term()], map()} | {:batch, StagedBatch.t(), map()}
  def stage_workspace(
        %Context{
          from: from,
          cid: cid,
          request_id: req_id,
          fingerprint: fp,
          args: args,
          now: now
        } = ctx,
        state
      ) do
    case transition_workspace(state.workspace, args, state.daemon_opts) do
      {:ok, next_ws} ->
        {:ok, sub_id, store} = Storage.mint_id(state.store)
        state = %{state | store: store, workspace: next_ws}

        sub =
          Submission.new(%{
            id: sub_id,
            request_id: req_id,
            fingerprint: fp,
            kind: "workspace",
            status: "done",
            conversation_id: cid,
            created_at: now
          })

        writes = [
          {:check, {:unique_request_id, req_id, fp}},
          {:put_submission, sub},
          {:put_doc, {:session, "workspace"}, Document.wrap("workspace", next_ws)}
        ]

        conv_events =
          Map.new(Map.keys(state.conversations), fn conv_id ->
            {conv_id, %ConversationEvents{doc_ops: %{"workspace" => [["replace", next_ws]]}}}
          end)

        staged = %StagedBatch{
          raw_item: Context.raw_item(ctx),
          writes: writes,
          conv_events: conv_events,
          submissions: [sub],
          reply_from: from,
          receipt: Submission.to_receipt(sub, state.seq)
        }

        {:batch, staged, state}

      {:error, :not_found} ->
        {:immediate, from, {:error, :not_found}, [], state}

      {:error, {:bad_request, _}} = err ->
        {:immediate, from, err, [], state}

      {:error, reason} when is_binary(reason) ->
        {:immediate, from, {:error, {:bad_request, reason}}, [], state}
    end
  end

  @doc false
  @spec handle_tool(map(), map()) :: {{:ok, map()} | {:error, String.t(), String.t()}, map()}
  def handle_tool(%{incarnation: inc}, %{incarnation: cur} = state) when inc != cur do
    {{:error, "stale_invocation", "Session incarnation changed; workspace call rejected."}, state}
  end

  def handle_tool(%{op: "get"}, state) do
    {:ok, %{default_preset_id: default_id, presets: presets}} =
      WorkspacePresets.list_presets(state.daemon_opts)

    preset_summaries =
      Enum.map(presets, fn preset ->
        %{
          "id" => preset["id"],
          "name" => preset["name"],
          "builtin" => preset["builtin"] == true
        }
      end)

    {{:ok,
      %{
        "workspace" => state.workspace,
        "default_preset_id" => default_id,
        "presets" => preset_summaries
      }}, state}
  end

  def handle_tool(%{op: op, action_args: action_args}, state)
      when op in ["open_pane", "close_pane", "arrange"] do
    if State.draining?(state) do
      {{:error, "daemon_draining", "Daemon is shutting down; workspace changes are fenced."},
       state}
    else
      case transition_workspace(state.workspace, action_args, state.daemon_opts) do
        {:ok, next_ws} ->
          commit_workspace_update(state, next_ws)

        {:error, :not_found} ->
          {{:error, "preset_not_found", "Workspace preset not found."}, state}

        {:error, {:bad_request, reason}} ->
          {{:error, "invalid_arguments", reason}, state}

        {:error, reason} when is_binary(reason) ->
          {{:error, "invalid_arguments", reason}, state}
      end
    end
  end

  def handle_tool(_request, state) do
    {{:error, "invalid_arguments", "Unsupported workspace tool operation."}, state}
  end

  defp transition_workspace(current, %{action: "apply_preset", preset_id: preset_id}, daemon_opts) do
    with {:ok, preset} <- WorkspacePresets.get_preset(preset_id, daemon_opts) do
      WorkspaceLayout.apply_preset(current, preset)
    end
  end

  defp transition_workspace(
         current,
         %{"action" => "apply_preset", "preset_id" => preset_id},
         daemon_opts
       ) do
    with {:ok, preset} <- WorkspacePresets.get_preset(preset_id, daemon_opts) do
      WorkspaceLayout.apply_preset(current, preset)
    end
  end

  defp transition_workspace(current, args, _daemon_opts) do
    WorkspaceLayout.apply_action(current, args)
  end

  defp commit_workspace_update(state, next_ws) do
    writes = [{:put_doc, {:session, "workspace"}, Document.wrap("workspace", next_ws)}]

    case Storage.commit(state.store, [writes]) do
      {:ok, %{seqs: [batch_seq]}, committed_store} ->
        next_state = %{
          state
          | store: committed_store,
            seq: batch_seq,
            workspace: next_ws,
            idle_resume_seq: nil
        }

        next_state =
          Enum.reduce(Map.keys(next_state.conversations), next_state, fn cid, acc_state ->
            Stream.broadcast_commit_frame(acc_state, cid, batch_seq, [], %{
              "workspace" => [["replace", next_ws]]
            })
          end)

        {{:ok, %{"workspace" => next_ws}}, next_state}

      {:error, io_err} ->
        send(self(), {:stop_storage_failed, io_err})

        {{:error, "storage_failed", "Failed to persist workspace layout."},
         %{state | storage_failed: true}}
    end
  end
end
