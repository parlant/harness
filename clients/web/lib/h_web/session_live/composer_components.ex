defmodule HWeb.SessionLive.ComposerComponents do
  @moduledoc """
  Stateless function components for the `HWeb.SessionLive` footer: flash and
  fork-edit banners, jump-to-latest control, collapsible reply composer form,
  and compact stop-run button.
  """

  use HWeb, :html

  alias HWeb.{ComposerAttachment, ConversationComponents}
  alias HWeb.SessionLive.{Composer, ForkEdit}

  attr :harnesses, :list, default: []
  attr :empty_root_session?, :boolean, default: false
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :session, :map, default: nil
  attr :profile, :map, default: nil
  attr :run_active?, :boolean, default: false
  attr :open_reply_by_default?, :boolean, default: false
  attr :composer_text, :string, default: ""
  attr :composer_destination, :string, required: true
  attr :completion_metadata_json, :string, required: true
  attr :attachment_upload, :any, required: true
  attr :attachment_error, :string, default: nil
  attr :error_banner, :string, default: nil
  attr :info_banner, :string, default: nil
  attr :fork_edit, ForkEdit, default: nil
  attr :id_prefix, :string, default: ""

  def session_footer(assigns) do
    queue_or_steer? = assigns.run_active? and is_nil(assigns.fork_edit)
    active_entries = Enum.reject(assigns.attachment_upload.entries, & &1.cancelled?)
    archived? = not is_nil(assigns.session) and assigns.session.archived

    placeholder =
      if archived?,
        do: "Session is archived (unloaded) — send a message to resume…",
        else: "Message the agent… (type / for commands, @ for files)"

    assigns =
      assign(assigns,
        queue_or_steer?: queue_or_steer?,
        active_entries: active_entries,
        has_draft?: assigns.composer_text != "" or assigns.attachment_upload.entries != [],
        placeholder: placeholder,
        harness_name:
          case Enum.find(assigns.harnesses, &(&1.id == assigns.session.harness_id)) do
            nil -> assigns.session.harness_id
            harness -> harness.name || harness.id
          end,
        fork_edit_attr: if(not is_nil(assigns.fork_edit), do: "true"),
        composer_form:
          to_form(%{
            "content" => assigns.composer_text,
            "destination" => assigns.composer_destination
          })
      )

    ~H"""
    <footer class="session-footer">
      <div
        :if={@error_banner}
        id={@id_prefix <> "session-error-banner"}
        role="alert"
        class="flash-banner flash-error"
      >
        <span>{@error_banner}</span>
        <button type="button" class="btn btn-sm btn-ghost" phx-click="dismiss_error">
          Dismiss
        </button>
      </div>
      <div
        :if={@info_banner}
        id={@id_prefix <> "session-info-banner"}
        role="status"
        class="flash-banner flash-info"
      >
        <span>{@info_banner}</span>
        <button type="button" class="btn btn-sm btn-ghost" phx-click="dismiss_info">
          Dismiss
        </button>
      </div>
      <div
        :if={@fork_edit}
        id={@id_prefix <> "fork-edit-banner"}
        role="status"
        class="flash-banner fork-edit-banner"
      >
        <span>
          Editing prompt <span class="mono">#{@fork_edit.entry_id}</span>
          <%= if @fork_edit.predecessor_id do %>
            (will branch at <span class="mono">#{@fork_edit.predecessor_id}</span>)
          <% else %>
            (will start a new session in this workspace)
          <% end %>
          <span :if={@fork_edit.images != []}>
            · {length(@fork_edit.images)} original image(s) included
          </span>
        </span>
        <button
          id={@id_prefix <> "cancel-fork-edit-btn"}
          data-cancel-fork-edit="true"
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="cancel_fork_edit"
        >
          Cancel
        </button>
      </div>
      <button
        type="button"
        id={@id_prefix <> "jump-latest"}
        data-jump-latest="true"
        class="bar-button jump-latest"
        phx-mounted={JS.ignore_attributes("hidden")}
        hidden
      >
        Latest ↓
      </button>
      <details
        :if={@profile}
        id={@id_prefix <> "reply"}
        class="reply"
        open={@open_reply_by_default?}
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary id={@id_prefix <> "reply-toggle"} class="reply-toggle">
          <span class="reply-open-label">
            {if(@queue_or_steer?, do: "Enqueue or steer reply", else: "Reply")}
          </span>
          <span
            :if={@has_draft?}
            id={@id_prefix <> "reply-draft-indicator"}
            class="reply-draft-indicator"
          >
            Draft
          </span>
          <span class="reply-toggle-end">
            <span class="reply-close-label">Hide reply</span>
            <.icon name={:chevron_down} class="reply-chevron" />
          </span>
        </summary>
        <.form
          for={@composer_form}
          id={@id_prefix <> "composer-form"}
          phx-submit="submit"
          phx-change="composer_change"
          class="composer"
          phx-drop-target={@attachment_upload.ref}
        >
          <div class="composer-drop-label" aria-hidden="true">Drop files to attach</div>
          <input type="hidden" name="destination" value={@composer_destination} />
          <div class="composer-editor-wrap">
            <textarea
              id={@id_prefix <> "prompt-input"}
              name="content"
              rows="1"
              aria-label="Message"
              aria-autocomplete="both"
              aria-controls={@id_prefix <> "prompt-input-completion-list"}
              placeholder={@placeholder}
              phx-hook="ComposerDraft"
              phx-mounted={JS.ignore_attributes(["style", "aria-activedescendant"])}
              data-session-id={@session_id}
              data-conversation-id={@conversation_id}
              data-fork-edit={@fork_edit_attr}
              data-completion-meta={@completion_metadata_json}
              class="composer-input"
            >{@composer_text}</textarea>
            <.completion_layer id={@id_prefix <> "prompt-input-completion"} />
          </div>

          <div :if={@active_entries != []} class="composer-attachments">
            <div
              :for={entry <- @active_entries}
              id={"#{@id_prefix}composer-attachment-#{entry.ref}"}
              class="composer-attachment"
            >
              <.live_img_preview
                :if={entry.valid? and ComposerAttachment.image_name?(entry.client_name)}
                entry={entry}
                class="composer-attachment-preview"
                alt="Selected image preview"
              />
              <span>{entry.client_name}</span>
              <progress
                :if={entry.preflighted? and not entry.done?}
                max="100"
                value={entry.progress}
                aria-label="Uploading attachment"
              />
              <button
                type="button"
                class="btn btn-sm"
                phx-click="remove_attachment"
                phx-value-ref={entry.ref}
                aria-label={"Remove #{entry.client_name}"}
              >
                Remove
              </button>
              <p
                :for={error <- upload_errors(@attachment_upload, entry)}
                role="alert"
                class="attachment-error"
              >
                {Composer.upload_error(error)}
              </p>
            </div>
          </div>
          <p
            :for={error <- upload_errors(@attachment_upload)}
            role="alert"
            class="attachment-error"
          >
            {Composer.upload_error(error)}
          </p>
          <p :if={@attachment_error} role="alert" class="attachment-error">{@attachment_error}</p>

          <div id={@id_prefix <> "composer-actions"} class="composer-actions">
            <label class="bar-button composer-attach" title="Attach files">
              <.icon name={:paperclip} />
              <.live_file_input
                upload={@attachment_upload}
                class="composer-file-input"
                aria-label="Attach files"
              />
            </label>
            <label
              :if={@empty_root_session?}
              class="composer-harness"
              for={@id_prefix <> "composer-harness-select"}
            >
              <span class="sr-only">Harness</span>
              <select
                id={@id_prefix <> "composer-harness-select"}
                name="harness_id"
                aria-label="Harness"
                class="composer-harness-select"
                phx-change="select_empty_harness"
              >
                <option
                  :for={harness <- @harnesses}
                  value={harness.id}
                  selected={harness.id == @session.harness_id}
                >
                  {harness.name || harness.id}
                </option>
              </select>
              <.icon name={:chevron_down} class="composer-harness-caret" />
            </label>
            <span :if={not @empty_root_session?} class="composer-harness-name" title="Harness">
              {@harness_name}
            </span>
            <button
              type="button"
              class="bar-button composer-profile"
              aria-haspopup="dialog"
              aria-controls={@id_prefix <> "agent-options"}
              phx-click="open_agent_settings"
              data-open-panel={@id_prefix <> "agent-options"}
              aria-label={"Agent settings: " <> @profile.label}
              title={@profile.label}
            >
              <span class="composer-profile-name">{@profile.model_label}</span>
              <span class="composer-profile-effort muted" aria-hidden="true">
                · {@profile.thinking_label}
              </span>
              <.icon name={:chevron_down} class="composer-profile-caret" />
            </button>
            <div class="composer-send-actions" role="group" aria-label="Message actions">
              <button
                id={@id_prefix <> "send-btn"}
                data-send-btn="true"
                type="submit"
                class={["btn", if(not @queue_or_steer?, do: "btn-primary")]}
                title={
                  if(@queue_or_steer?,
                    do: "Queue (Shift+Enter)",
                    else: "Send (Shift+Enter)"
                  )
                }
              >
                {if(@queue_or_steer?, do: "Queue", else: "Send")}
              </button>
              <button
                :if={@queue_or_steer?}
                id={@id_prefix <> "steer-btn"}
                type="submit"
                name="mode"
                value="steer"
                class="btn"
              >
                Steer
              </button>
              <ConversationComponents.stop_button
                :if={@run_active?}
                id={@id_prefix <> "composer-stop-btn"}
              />
            </div>
          </div>
        </.form>
      </details>
      <ConversationComponents.stop_button
        :if={@run_active?}
        id={@id_prefix <> "stop-btn"}
        compact
      />
    </footer>
    """
  end
end
