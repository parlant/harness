defmodule HWeb.SessionLive.Composer do
  @moduledoc """
  Composer upload consumption, client draft push-event synchronization, prompt
  submission, and fork-edit lifecycle for `HWeb.SessionLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  import Phoenix.LiveView,
    only: [
      cancel_upload: 3,
      consume_uploaded_entry: 3,
      push_event: 3,
      push_navigate: 2
    ]

  alias HWeb.{Backend, ComposerAttachment, InboxFilter, SlashCommands, Transcript}
  alias HWeb.SessionLive.{Commands, DirectoryPicker, ForkEdit, State}

  @doc "True when the current session is an untouched root with no transcript or tasks."
  @spec empty_root_session?(Phoenix.LiveView.Socket.t()) :: boolean()
  def empty_root_session?(socket) do
    a = socket.assigns

    not is_nil(a.session) and a.session.status == "ok" and not a.session.archived and
      is_nil(a.session.parent) and a.conversation_id == "1" and
      length(a.conversations) == 1 and a.tasks == [] and
      MapSet.size(a.transcript.reducer.entry_ids) == 0 and not a.run_active?
  end

  @doc "Builds the target destination token guarding composer submissions against stale branches."
  @spec composer_destination(String.t(), String.t(), ForkEdit.t() | nil) :: String.t()
  def composer_destination(sid, cid, %ForkEdit{entry_id: id}), do: "#{sid}:#{cid}:edit:#{id}"
  def composer_destination(sid, cid, nil), do: "#{sid}:#{cid}"

  @doc "Encodes client-side slash/model completion metadata JSON for the composer hook."
  @spec completion_metadata_json(map()) :: String.t()
  def completion_metadata_json(model_groups) when is_map(model_groups) do
    model_groups
    |> SlashCommands.client_metadata()
    |> Phoenix.json_library().encode!()
  end

  @doc "Reads completed composer attachments and merges them with `text` into content blocks."
  @spec composer_content(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:ok, String.t() | [map()]} | {:error, String.t()}
  def composer_content(socket, text) when is_binary(text) do
    upload = socket.assigns.uploads.attachment
    active = Enum.reject(upload.entries, & &1.cancelled?)

    cond do
      active == [] and upload.errors == [] ->
        {:ok, text}

      upload.errors != [] or not Enum.all?(active, &(&1.valid? and &1.done?)) ->
        {:error, "Finish uploading or remove invalid attachments before sending."}

      true ->
        # Keep uploads available if the daemon rejects the message (e.g. an idle
        # steer). Upload channels clean up their temp files on removal/reset.
        uploaded =
          Enum.map(active, fn entry ->
            consume_uploaded_entry(socket, entry, fn meta -> {:postpone, {meta, entry}} end)
          end)

        with {:ok, blocks} <- ComposerAttachment.read_all(uploaded) do
          prefix = if text == "", do: [], else: [%{"type" => "text", "text" => text}]
          {:ok, prefix ++ blocks}
        end
    end
  end

  @doc "Cancels a pending or completed composer attachment upload by `ref`."
  @spec remove_attachment(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def remove_attachment(socket, ref) do
    if Enum.any?(
         socket.assigns.uploads.attachment.entries,
         &(&1.ref == ref and not &1.cancelled?)
       ),
       do: cancel_upload(socket, :attachment, ref),
       else: socket
  end

  @doc "Cancels all composer attachments and resets `composer_text` and `attachment_error`."
  @spec reset_composer(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset_composer(socket) do
    socket.assigns.uploads.attachment.entries
    |> Enum.reduce(socket, fn entry, acc -> remove_attachment(acc, entry.ref) end)
    |> assign(composer_text: "", attachment_error: nil)
  end

  @doc "Formats a LiveView upload validation error into user-facing copy."
  @spec upload_error(term()) :: String.t()
  def upload_error(:too_large), do: "Choose an image up to 2 MiB or a text file up to 64 KiB."

  def upload_error(:too_many_files),
    do: "Attach up to #{ComposerAttachment.max_entries()} files at a time."

  def upload_error(_), do: "Upload failed. Remove the attachment and choose it again."

  @doc "Resets server composer state and instructs the browser hook to clear saved draft text."
  @spec clear_composer_and_draft(Phoenix.LiveView.Socket.t(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def clear_composer_and_draft(socket, opts \\ [])

  def clear_composer_and_draft(socket, opts) when is_list(opts) do
    socket
    |> reset_composer()
    |> push_event("clear_draft", %{
      session_id: socket.assigns.session_id,
      conversation_id: socket.assigns.conversation_id,
      preserve_saved: Keyword.get(opts, :preserve_saved?, false)
    })
  end

  @doc "Sets `composer_text` and pushes `set_draft` to synchronize the browser textarea."
  @spec set_composer_draft(Phoenix.LiveView.Socket.t(), String.t(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def set_composer_draft(socket, text, opts \\ [])

  def set_composer_draft(socket, text, opts) when is_binary(text) and is_list(opts) do
    open_reply? = Keyword.get(opts, :open_reply?, false)

    socket
    |> assign(:composer_text, text)
    |> push_event("set_draft", %{
      session_id: socket.assigns.session_id,
      conversation_id: socket.assigns.conversation_id,
      text: text,
      open_reply: open_reply?,
      fork_edit: not is_nil(socket.assigns.fork_edit)
    })
  end

  @doc "Submits a `:steer` or `:follow_up` user prompt with any attached uploads."
  @spec submit_message(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          :steer | :follow_up,
          String.t() | nil
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def submit_message(socket, text, mode, request_id) when mode in [:steer, :follow_up] do
    with {:ok, content} <- composer_content(socket, text) do
      if content == "" do
        {:noreply, socket}
      else
        {when_busy, when_idle} =
          case mode do
            :steer -> {"steer", "reject"}
            :follow_up -> {"follow_up", "start"}
          end

        args = %{
          "type" => "input",
          "content" => content,
          "when_busy" => when_busy,
          "when_idle" => when_idle
        }

        send_submit(socket, args, request_id, clear_composer?: true)
      end
    else
      {:error, message} -> {:noreply, assign(socket, :attachment_error, message)}
    end
  end

  @doc "Executes a `submit` command envelope and handles `cwd_missing` recovery."
  @spec send_submit(Phoenix.LiveView.Socket.t(), map(), String.t() | nil, keyword()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def send_submit(socket, args, request_id, opts \\ [])

  def send_submit(socket, args, request_id, opts) when is_map(args) and is_list(opts) do
    envelope = Commands.build_envelope(socket, "submit", args, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} ->
        socket =
          socket
          |> assign(:error_banner, nil)
          |> maybe_refresh_archived_detail()

        socket =
          if Keyword.get(opts, :clear_composer?, false) do
            socket
            |> reset_composer()
            |> push_event("clear_draft", %{
              session_id: socket.assigns.session_id,
              conversation_id: socket.assigns.conversation_id
            })
          else
            socket
          end

        {:noreply, socket}

      {:error, {:conflict, "cwd_missing"}} ->
        socket =
          socket
          |> State.refresh_detail()
          |> assign(
            cwd_missing?: true,
            error_banner:
              "Working directory no longer exists. Select a directory below to fork and continue."
          )
          |> State.sync_derived_assigns()

        {:noreply, DirectoryPicker.init_directory_picker(socket, socket.assigns.session)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  @doc "Enters fork-edit mode for user entry `entry_id_str` in `source_cid`, prefilling the composer."
  @spec begin_fork_edit(Phoenix.LiveView.Socket.t(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def begin_fork_edit(socket, entry_id_str, source_cid) do
    with :ok <- ensure_fork_editable_session(socket.assigns.session),
         {:ok, data, predecessors} <-
           fetch_fork_edit_user_entry(socket.assigns.session_id, source_cid, entry_id_str) do
      full_text = extract_entry_plain_text(data) || ""
      previous_edit = socket.assigns.fork_edit

      fork_edit = %ForkEdit{
        entry_id: entry_id_str,
        predecessor_id: List.first(predecessors, %{})["id"],
        source_cid: source_cid,
        saved_draft:
          if(previous_edit, do: previous_edit.saved_draft, else: socket.assigns.composer_text),
        images: Enum.filter(List.wrap(data["content"]), &match?(%{"type" => "image"}, &1))
      }

      socket
      |> assign(fork_edit: fork_edit, error_banner: nil, info_banner: nil)
      |> State.sync_derived_assigns()
      |> set_composer_draft(full_text, open_reply?: true)
    else
      {:error, {:banner, msg}} -> assign(socket, :error_banner, msg)
      {:error, reason} -> assign(socket, :error_banner, State.format_error(reason))
    end
  end

  @doc "Submits an active `%ForkEdit{}` either into a new root session or via `fork_and_submit`."
  @spec submit_fork_edit(
          Phoenix.LiveView.Socket.t(),
          ForkEdit.t(),
          String.t(),
          String.t() | nil
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def submit_fork_edit(socket, %ForkEdit{} = fork_edit, text, request_id) do
    with {:ok, content} <- composer_content(socket, text) do
      content =
        case fork_edit.images do
          [] -> content
          images when is_list(content) -> content ++ images
          images when content == "" -> images
          images -> [%{"type" => "text", "text" => content} | images]
        end

      if content == "" do
        {:noreply, socket}
      else
        if is_nil(fork_edit.predecessor_id) do
          submit_root_fork_edit(socket, content, request_id)
        else
          submit_branch_fork_edit(socket, fork_edit, content, request_id)
        end
      end
    else
      {:error, message} -> {:noreply, assign(socket, :attachment_error, message)}
    end
  end

  @doc "Cancels active fork-edit mode and restores any previously saved composer draft."
  @spec cancel_fork_edit(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def cancel_fork_edit(socket) do
    case socket.assigns.fork_edit do
      nil ->
        socket

      %ForkEdit{saved_draft: saved} ->
        socket
        |> assign(fork_edit: nil, info_banner: "Fork edit cancelled.")
        |> State.sync_derived_assigns()
        |> set_composer_draft(saved || "")
    end
  end

  @doc "Scans `entry_id` and its immediate visible predecessor in `cid`."
  @spec scan_through_entry(String.t(), String.t(), String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def scan_through_entry(session_id, cid, entry_id) when is_binary(entry_id) do
    case Integer.parse(entry_id) do
      {id, ""} when id > 0 ->
        case Backend.scan_entries(session_id, cid, %{
               "order" => "desc",
               "cursor" => Integer.to_string(id + 1),
               "limit" => 2
             }) do
          {:ok, %{items: items}} -> {:ok, Enum.map(items, &Transcript.normalize_entry/1)}
          {:error, _} = error -> error
        end

      _ ->
        {:ok, []}
    end
  end

  @doc "Extracts plain UTF-8 text from an entry's `data` map (`\"content\"` string or block list)."
  @spec extract_entry_plain_text(term()) :: String.t() | nil
  def extract_entry_plain_text(data) when is_map(data) do
    case data["content"] do
      text when is_binary(text) ->
        text

      blocks when is_list(blocks) ->
        blocks
        |> Enum.flat_map(fn
          b when is_binary(b) -> [b]
          %{"type" => "text", "text" => t} when is_binary(t) -> [t]
          %{"text" => t} when is_binary(t) -> [t]
          _ -> []
        end)
        |> Enum.join("\n")

      _ ->
        nil
    end
  end

  def extract_entry_plain_text(_), do: nil

  defp submit_root_fork_edit(socket, content, request_id) do
    session = socket.assigns.session
    env_id = if(session, do: session.env_id) || "host"
    cwd = if(session, do: session.cwd) || "/"
    agent = socket.assigns.agent

    create_params =
      if is_map(agent) and map_size(agent) > 0 do
        %{"env_id" => env_id, "cwd" => cwd, "agent" => Map.take(agent, ["model", "thinking"])}
      else
        %{"env_id" => env_id, "cwd" => cwd}
      end

    case Backend.create_session(create_params) do
      {:ok, %{session: new_session}} ->
        new_sid = new_session.session_id

        envelope =
          Commands.build_envelope_for(
            "1",
            "submit",
            %{
              "type" => "input",
              "content" => content,
              "when_busy" => "follow_up",
              "when_idle" => "start"
            },
            request_id
          )

        case Backend.execute_command(new_sid, envelope) do
          {:ok, _} ->
            socket =
              socket
              |> assign(fork_edit: nil, error_banner: nil, info_banner: nil)
              |> State.sync_derived_assigns()
              |> clear_composer_and_draft(preserve_saved?: true)

            if Map.get(socket.assigns, :embedded_pane?, false) do
              if is_pid(socket.parent_pid) do
                send(
                  socket.parent_pid,
                  {:workbench_open_session_pane,
                   %{session_id: new_sid, conversation_id: "1", position: "tab"}}
                )
              end

              {:noreply, socket}
            else
              {:noreply,
               socket
               |> State.unsubscribe_current()
               |> push_navigate(
                 to:
                   InboxFilter.session_path(
                     new_sid,
                     socket.assigns.inbox_filter,
                     socket.assigns.from_inbox?
                   )
               )}
            end

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp submit_branch_fork_edit(socket, fork_edit, content, request_id) do
    pred_int = String.to_integer(fork_edit.predecessor_id)
    args = %{"at_entry_id" => pred_int, "content" => content}

    envelope =
      Commands.build_envelope_for(fork_edit.source_cid, "fork_and_submit", args, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, receipt} ->
        new_cid = to_string(Map.get(receipt, :conversation_id) || "")

        socket =
          socket
          |> assign(fork_edit: nil, error_banner: nil, info_banner: nil)
          |> State.sync_derived_assigns()
          |> clear_composer_and_draft(preserve_saved?: true)
          |> State.refresh_detail()

        if new_cid != "" do
          {:noreply, Commands.navigate_or_switch_conversation(socket, new_cid)}
        else
          {:noreply, socket}
        end

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp maybe_refresh_archived_detail(%{assigns: %{session: %{archived: true}}} = socket),
    do: State.refresh_detail(socket)

  defp maybe_refresh_archived_detail(socket), do: socket

  defp ensure_fork_editable_session(%{status: status}) when status != "archived", do: :ok

  defp ensure_fork_editable_session(_),
    do: {:error, {:banner, "Cannot fork-edit an archived session."}}

  defp fetch_fork_edit_user_entry(session_id, source_cid, entry_id_str) do
    case scan_through_entry(session_id, source_cid, entry_id_str) do
      {:ok, [%{"id" => ^entry_id_str, "kind" => "user", "data" => data} | predecessors]} ->
        {:ok, data, predecessors}

      {:ok, _} ->
        {:error, {:banner, "User prompt ##{entry_id_str} not found."}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
