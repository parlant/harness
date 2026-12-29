defmodule HWeb.FilePane do
  @moduledoc """
  A session-scoped workspace file viewer shared by the full review screen and
  embedded session panels.

  `source` is always explicit (`"working"`, `"head"`, or a Git object ID).
  The component owns save/comment policy and representation selection. Embedded
  callers should pass `readonly?={true}`; they can provide Close and deep-link
  controls through the `heading` slot. File events are targeted at this
  component, so the parent LiveView does not forward them.

  Browser presentation metadata is scoped by pane ID, session, path, source and
  alternate source. The targeted `file_pane_restore_representation` event accepts
  that exact identity and only restores Source/Markdown; it cannot save files or
  submit comments. Navigation remains the caller's responsibility.
  """
  use HWeb, :live_component

  alias HWeb.{Backend, FilePane.Representations}

  @max_excerpt 12_000
  @max_line 524_289

  @optional %{
    source_label: "Source",
    alternate_source: nil,
    alternate_label: "Base",
    conversation_id: nil,
    commit: nil,
    deleted?: false,
    changed?: false,
    git_available?: true,
    archived?: false,
    readonly?: false,
    poll?: false,
    heading: []
  }

  @doc "Formats workspace and review file error atoms into user-facing messages."
  @spec error_message(term()) :: String.t()
  def error_message(:enoent), do: "File or directory no longer exists."
  def error_message(:not_in_head), do: "This file does not exist in HEAD."
  def error_message(:not_in_commit), do: "This file does not exist in the selected revision."
  def error_message(:invalid_commit), do: "Enter a full or abbreviated commit hash."
  def error_message(:commit_unavailable), do: "Commit not found or the hash is ambiguous."
  def error_message(:git_unavailable), do: "Git history is unavailable."
  def error_message(:tree_too_large), do: "This directory exceeds the review listing limit."
  def error_message(:file_too_large), do: "File exceeds the full-read limit. Open it in chunks."
  def error_message(:unsupported_binary), do: "This binary format cannot be previewed."
  def error_message(:not_text), do: "Not a UTF-8 text file."

  def error_message(:file_changed),
    do: "The file changed on disk. Reload before saving or commenting."

  def error_message(:workspace_busy),
    do: "An agent is writing in this workspace. Try again when it is idle."

  def error_message(:read_only), do: "This file pane is read-only."
  def error_message(:historical_file), do: "Files from a commit are read-only."
  def error_message(:empty_comment), do: "Enter a comment first."
  def error_message(:invalid_selection), do: "Select a passage of up to 12 KB in the saved file."
  def error_message(:invalid_comment), do: "Select a passage and enter a comment of up to 8 KB."
  def error_message(:symlink_not_followed), do: "Symlinks cannot be opened in the review browser."
  def error_message(:invalid_path), do: "Invalid workspace-relative file path."
  def error_message(_), do: "The workspace operation could not be completed."

  @doc false
  def save(
        %{readonly?: false, archived?: false, source: "working", session_id: sid, path: path},
        %{"path" => path, "revision" => revision, "text" => text}
      ) do
    Backend.save_review_file(sid, path, revision, text)
  end

  def save(%{source: source}, _) when source != "working", do: {:error, :historical_file}
  def save(_, _), do: {:error, :read_only}

  @doc false
  def comment(
        %{
          readonly?: false,
          archived?: false,
          session_id: sid,
          conversation_id: cid,
          commit: commit,
          path: path
        },
        %{
          "note" => note,
          "path" => path,
          "revision" => revision,
          "range" => range,
          "request_id" => request_id,
          "action" => action,
          "source" => source
        }
      )
      when not is_nil(cid) and action in ["save", "ask"] and is_binary(note) and
             byte_size(note) in 1..8000 and is_binary(request_id) and
             byte_size(request_id) == 36 do
    with :ok <- ensure_comment_source(commit, source),
         :ok <- ensure_non_empty_note(note),
         {:ok, %{kind: :text, revision: ^revision, text: text, archived: false}} <-
           Backend.read_review_file(sid, path, source),
         {:ok, location, excerpt} <- extract(text, range) do
      context =
        if not is_nil(commit) and source != commit.id, do: " · parent of #{commit.id}", else: ""

      content =
        "File review · #{path}:#{location} (#{source}, sha256 #{revision})#{context}\n\n#{String.trim(note)}\n\nSelected text:\n#{excerpt}"

      Backend.execute_command(sid, %{
        "version" => 1,
        "command" => "submit",
        "conversation_id" => cid,
        "request_id" => "review-" <> request_id,
        "args" => %{
          "type" => if(action == "ask", do: "input", else: "write"),
          "content" => content
        }
      })
    else
      {:ok, %{archived: true}} -> {:error, :read_only}
      {:ok, _} -> {:error, :file_changed}
      {:error, _} = error -> error
    end
  end

  def comment(_, _), do: {:error, :invalid_comment}

  @impl true
  def update(assigns, socket) do
    assigns = Map.merge(@optional, assigns)
    key = {assigns.session_id, assigns.path, assigns.source, assigns.alternate_source}
    changed? = socket.assigns[:file_key] != key

    socket =
      socket
      |> assign(assigns)
      |> assign(:file_key, key)
      |> assign(
        :presentation_key,
        Jason.encode!([
          assigns.id,
          assigns.session_id,
          assigns.path,
          assigns.source,
          assigns.alternate_source
        ])
      )
      |> assign(:representations, Representations.for_path(assigns.path))

    {:ok,
     if changed? do
       assign(socket,
         representation: nil,
         representation_document: nil,
         representation_error: nil
       )
     else
       socket
       |> assign_new(:representation_document, fn -> nil end)
       |> assign_new(:representation_error, fn -> nil end)
       |> assign_new(:representation, fn -> nil end)
     end}
  end

  @impl true
  def handle_event(
        "file_pane_restore_representation",
        %{"key" => key, "id" => id},
        %{assigns: %{presentation_key: key}} = socket
      )
      when id in ["source", "markdown"] do
    if socket.assigns.representation && socket.assigns.representation.id == id do
      {:noreply, socket}
    else
      handle_event("file_pane_representation", %{"id" => id}, socket)
    end
  end

  def handle_event("file_pane_restore_representation", _, socket), do: {:noreply, socket}

  def handle_event("file_pane_representation", %{"id" => "source"}, socket) do
    {:noreply,
     assign(socket, representation: nil, representation_document: nil, representation_error: nil)}
  end

  def handle_event("file_pane_representation", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.representations, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      item ->
        read_representation(socket, item)
    end
  end

  def handle_event("file_pane_save", params, socket) do
    {:reply, response(save(socket.assigns, params)), socket}
  end

  def handle_event("file_pane_comment", params, socket) do
    {:reply, response(comment(socket.assigns, params)), socket}
  end

  attr :id, :string, required: true
  attr :session_id, :string, required: true
  attr :path, :string, required: true
  attr :source, :string, required: true
  attr :source_label, :string, default: "Source"
  attr :alternate_source, :string, default: nil
  attr :alternate_label, :string, default: "Base"
  attr :conversation_id, :any, default: nil
  attr :commit, :map, default: nil
  attr :deleted?, :boolean, default: false
  attr :changed?, :boolean, default: false
  attr :git_available?, :boolean, default: true
  attr :archived?, :boolean, default: false
  attr :readonly?, :boolean, default: false
  attr :poll?, :boolean, default: false
  slot :heading

  @impl true
  def render(assigns) do
    ~H"""
    <section
      id={@id}
      class="file-pane"
      data-file-pane
      phx-hook="FilePanePresentation"
      data-target={@myself}
      data-presentation-key={@presentation_key}
      data-representation={if @representation, do: @representation.id, else: "source"}
    >
      <header :if={@heading != []} class="file-pane-heading">
        {render_slot(@heading)}
      </header>

      <nav
        :if={@representations != []}
        class="review-toolbar file-pane-view-tabs"
        aria-label="File view"
      >
        <button
          type="button"
          class="btn btn-sm"
          phx-click="file_pane_representation"
          phx-value-id="source"
          phx-target={@myself}
          aria-pressed={to_string(is_nil(@representation))}
        >Source</button>
        <button
          :for={item <- @representations}
          type="button"
          class="btn btn-sm"
          phx-click="file_pane_representation"
          phx-value-id={item.id}
          phx-target={@myself}
          aria-pressed={to_string(@representation && @representation.id == item.id)}
        >{item.label}</button>
      </nav>

      <div class="file-pane-source" hidden={not is_nil(@representation)}>
        <div
          id={@id <> "-editor"}
          phx-hook="ReviewEditor"
          phx-target={@myself}
          phx-update="ignore"
          class="review-editor"
          data-presentation-key={@presentation_key}
          data-path={@path}
          data-url={~p"/sessions/#{@session_id}/review/file?#{%{path: @path}}"}
          data-source={@source}
          data-source-label={@source_label}
          data-alternate={@alternate_source}
          data-alternate-label={@alternate_label}
          data-deleted={to_string(@deleted?)}
          data-changed={to_string(@changed?)}
          data-readonly={to_string(@readonly? || @archived?)}
          data-git={to_string(@git_available?)}
          data-poll={to_string(@poll?)}
          data-target={@myself}
        >
          <div class="review-toolbar">
            <strong class="mono review-open-path" data-review-path>{@path}</strong>
            <button type="button" class="btn btn-sm" data-review="working">{@source_label}</button>
            <button type="button" class="btn btn-sm" data-review="head">{@alternate_label}</button>
            <button type="button" class="btn btn-sm" data-review="diff">Diff</button>
            <button type="button" class="btn btn-sm" data-review="preview" hidden>Preview</button>
            <button type="button" class="btn btn-sm" data-review="wrap" aria-pressed="true">Wrap</button>
            <button type="button" class="btn btn-sm" data-review="reload" hidden>Discard draft &amp; reload</button>
            <button type="button" class="btn btn-sm btn-primary" data-review="save" disabled>Save file</button>
          </div>
          <p class="review-hint muted" role="status" data-review-status>Loading file…</p>
          <div class="review-document">
            <textarea data-review-text spellcheck="false" aria-label="File text" wrap="soft" hidden></textarea>
            <div data-review-monaco hidden></div>
            <div data-review-media hidden></div>
          </div>
          <div class="review-toolbar review-page-controls" data-review-pages hidden>
            <button type="button" class="btn btn-sm" data-review="page-prev">Previous chunk</button>
            <small class="mono muted" data-review-page></small>
            <button type="button" class="btn btn-sm" data-review="page-next">Next chunk</button>
          </div>
          <form class="review-comment" data-review-comment hidden>
            <button type="button" class="btn btn-sm" data-review="select">Use selected text</button>
            <span class="mono muted" data-review-range></span>
            <textarea
              class="textarea"
              name="note"
              maxlength="8000"
              placeholder="Comment for this session…"
              aria-label="Review comment"
              required
            ></textarea>
            <div class="review-toolbar">
              <button type="submit" value="save" class="btn btn-sm btn-primary" disabled>Save comment</button>
              <button
                type="submit"
                value="ask"
                class="btn btn-sm"
                disabled
                title="Send this comment as agent input; may start or queue a run"
              >Ask agent</button>
            </div>
          </form>
        </div>
      </div>

      <div :if={@representation} class="file-pane-representation">
        <div class="review-toolbar">
          <strong class="mono review-open-path">{@path}</strong>
          <span class="muted">{@representation.label} · {@source_label}</span>
        </div>
        <p :if={@representation_error} class="review-hint muted" role="status">
          {@representation_error}
        </p>
        <.live_component
          :if={@representation_document}
          module={@representation.module}
          id={@id <> "-representation-" <> @representation.id}
          document={@representation_document}
          context={
            %{
              path: @path,
              source: @source,
              readonly?: true
            }
          }
        />
      </div>
    </section>
    """
  end

  defp read_representation(socket, item) do
    case Backend.read_review_file(
           socket.assigns.session_id,
           socket.assigns.path,
           socket.assigns.source
         ) do
      {:ok, %{kind: :text} = document} ->
        {:noreply,
         assign(socket,
           representation: item,
           representation_document: Map.take(document, [:kind, :text, :revision]),
           representation_error: nil
         )}

      {:ok, _} ->
        {:noreply,
         assign(socket,
           representation: item,
           representation_document: nil,
           representation_error: "This representation is available for bounded UTF-8 text only."
         )}

      {:error, :file_too_large} ->
        {:noreply,
         assign(socket,
           representation: item,
           representation_document: nil,
           representation_error:
             "This file is too large for a rich representation. Use paged Source view."
         )}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           representation: item,
           representation_document: nil,
           representation_error: error_message(reason)
         )}
    end
  end

  defp ensure_comment_source(commit, source) do
    if comment_source?(commit, source), do: :ok, else: {:error, :invalid_comment}
  end

  defp ensure_non_empty_note(note) do
    if String.valid?(note) and String.trim(note) != "", do: :ok, else: {:error, :empty_comment}
  end

  defp comment_source?(nil, source), do: source in ["working", "head"]

  defp comment_source?(%{id: id, base: base}, source),
    do: source == id or (base not in [nil, "empty"] and source == base)

  # Browser selections use 1-based lines and UTF-16 columns. Re-extract from
  # the revision-verified file rather than accepting a client excerpt.
  defp extract(text, [sl, sc, el, ec])
       when is_integer(sl) and is_integer(el) and is_integer(sc) and is_integer(ec) and
              sl in 1..@max_line and el in sl..@max_line//1 and sc in 1..@max_line and
              ec in 1..@max_line and (el > sl or ec > sc) and el - sl <= @max_excerpt do
    text =
      case text do
        <<0xEF, 0xBB, 0xBF, rest::binary>> -> rest
        _ -> text
      end

    lines = Regex.split(~r/\r\n|\n|\r/, text)
    selected = lines |> Enum.drop(sl - 1) |> Enum.take(el - sl + 1)

    with true <- length(selected) == el - sl + 1,
         bytes =
           selected |> Enum.join("\n") |> :unicode.characters_to_binary(:utf8, {:utf16, :little}),
         last_bytes = utf16_bytes(List.last(selected)),
         first_bytes = utf16_bytes(hd(selected)),
         start = (sc - 1) * 2,
         finish = byte_size(bytes) - last_bytes + (ec - 1) * 2,
         true <- start <= first_bytes and finish <= byte_size(bytes) and finish > start,
         excerpt when is_binary(excerpt) <-
           :unicode.characters_to_binary(
             binary_part(bytes, start, finish - start),
             {:utf16, :little}
           ),
         true <- byte_size(excerpt) <= @max_excerpt do
      {:ok, "#{sl}:#{sc}–#{el}:#{ec}", excerpt}
    else
      _ -> {:error, :invalid_selection}
    end
  end

  defp extract(_, _), do: {:error, :invalid_selection}

  defp utf16_bytes(text),
    do: byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :little}))

  defp response({:ok, result}), do: %{ok: true, result: result}

  defp response({:error, :file_changed}),
    do: %{ok: false, code: "file_changed", error: error_message(:file_changed)}

  defp response({:error, reason}), do: %{ok: false, error: error_message(reason)}
end
