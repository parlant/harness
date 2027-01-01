defmodule HWeb.SessionLive.PaneComponents do
  @moduledoc """
  Stateless function components rendering the body of each dynamic workbench
  pane kind (`"chat"` secondary sessions, `"workspaces"`, `"file_browser"`,
  `"file_preview"`, `"extension"`, and `"artifact"`) for both `HWeb.SessionLive`
  and `HWeb.PaneLive`.
  """

  use HWeb, :html

  alias HWeb.{CatalogState, DynamicWorkbench, Extensions, FilePane, InboxFilter, ReviewPath}
  alias HWeb.Panes.FileBrowserComponent
  alias HWeb.SessionLive.State

  @doc "Returns true when `pane` is the primary root-socket `\"chat\"` pane."
  @spec primary_chat_pane?(map(), String.t() | nil, String.t() | nil) :: boolean()
  def primary_chat_pane?(_pane, nil, _conversation_id), do: false

  def primary_chat_pane?(%{"id" => "chat", "params" => params}, session_id, conversation_id)
      when is_binary(session_id) and session_id != "" and is_map(params) do
    param_sid = State.non_empty(params["session_id"])
    param_cid = State.non_empty(params["conversation_id"])

    (is_nil(param_sid) or param_sid == session_id) and
      (is_nil(param_cid) or param_cid == conversation_id)
  end

  def primary_chat_pane?(%{"id" => "chat"}, session_id, _conversation_id)
      when is_binary(session_id) and session_id != "",
      do: true

  def primary_chat_pane?(_pane, _session_id, _conversation_id), do: false

  attr :pane, :map, required: true
  attr :socket, :any, required: true
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"

  def secondary_chat_pane(assigns) do
    pane = assigns.pane
    params = pane["params"] || %{}
    pane_id = pane["id"] || "chat"

    target_sid =
      State.non_empty(params["session_id"]) ||
        if(pane_id == "chat", do: assigns.session_id)

    target_cid =
      State.non_empty(params["conversation_id"]) ||
        if(target_sid == assigns.session_id, do: assigns.conversation_id || "1", else: "1")

    assigns =
      assign(assigns,
        pane_id: pane_id,
        target_sid: target_sid,
        dom_id: "wb-chat-live-" <> DynamicWorkbench.dom_safe_id(pane_id),
        live_session:
          if is_binary(target_sid) and target_sid != "" do
            %{
              "embedded_pane" => true,
              "pane_id" => pane_id,
              "session_id" => target_sid,
              "conversation_id" => target_cid
            }
          end
      )

    ~H"""
    <%= if @live_session do %>
      <div id={@dom_id <> "-wrap"} class="wb-embedded-session-wrap" data-chat-pane={@pane_id}>
        {live_render(@socket, HWeb.EmbeddedSessionLive, id: @dom_id, session: @live_session)}
      </div>
    <% else %>
      <div class="wb-pane-empty" data-contextual-empty="chat">
        <p class="muted">
          No session bound to this chat pane. Select a session from Workspaces or Sessions.
        </p>
      </div>
    <% end %>
    """
  end

  attr :pane, :map, required: true
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :session, :map, default: nil
  attr :selected_path, :string, default: nil
  attr :on_open_file, :any, default: nil

  def file_browser_pane(assigns) do
    params = assigns.pane["params"] || %{}
    dom_id = "wb-fb-" <> DynamicWorkbench.dom_safe_id(assigns.pane["id"] || "files")
    has_active_session? = is_binary(assigns.session_id) and assigns.session_id != ""

    assigns =
      assign(assigns,
        dom_id: dom_id,
        has_active_session?: has_active_session?,
        initial_tab: params["tab"] || "files",
        initial_commit: params["commit"]
      )

    ~H"""
    <%= if @has_active_session? do %>
      <.live_component
        module={FileBrowserComponent}
        id={@dom_id}
        session_id={@session_id}
        conversation_id={@conversation_id}
        session={@session}
        initial_tab={@initial_tab}
        initial_commit={@initial_commit}
        selected_path={@selected_path}
        on_open_file={@on_open_file}
      />
    <% else %>
      <div class="wb-pane-empty" data-contextual-empty="file_browser">
        <p class="muted">
          No active session selected — open or focus a session pane to browse workspace files.
        </p>
      </div>
    <% end %>
    """
  end

  attr :pane, :map, required: true
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :session, :map, default: nil
  attr :inbox_filter, InboxFilter, required: true
  attr :from_inbox?, :boolean, default: false
  attr :show_open_browser_button?, :boolean, default: true

  def file_preview_pane(assigns) do
    pane = assigns.pane
    params = pane["params"] || %{}
    pane_id = pane["id"] || "preview"
    has_active_session? = is_binary(assigns.session_id) and assigns.session_id != ""
    raw_path = params["path"]

    path =
      if has_active_session? and is_binary(raw_path) and ReviewPath.valid?(raw_path), do: raw_path

    source = State.non_empty(params["source"]) || "working"

    alternate_source =
      State.non_empty(params["alternate_source"]) || if(source == "working", do: "head")

    archived? = CatalogState.archived?(assigns.session)
    readonly? = params["readonly"] == true or archived? or source != "working"

    full_review_path =
      if is_binary(path) and has_active_session? do
        InboxFilter.review_path(
          assigns.session_id,
          assigns.inbox_filter,
          assigns.from_inbox?,
          assigns.conversation_id,
          path
        )
      end

    primary_review_dom? = pane_id == "preview"
    dom_id = DynamicWorkbench.dom_safe_id(pane_id)

    assigns =
      assign(assigns,
        pane_id: pane_id,
        dom_id: dom_id,
        has_active_session?: has_active_session?,
        primary_review_dom?: primary_review_dom?,
        path: path,
        source: source,
        source_label: source_label(source),
        alternate_source: alternate_source,
        alternate_label: if(source == "working", do: "HEAD", else: "Parent"),
        changed?: params["changed"] == true,
        deleted?: params["deleted"] == true,
        archived?: archived?,
        readonly?: readonly?,
        poll?: source == "working" and not archived? and not readonly?,
        full_review_path: full_review_path
      )

    ~H"""
    <aside
      :if={@path}
      id={if(@primary_review_dom?, do: "session-file-review", else: "wb-file-preview-" <> @dom_id)}
      class="session-file-pane wb-file-preview-pane"
      data-review-file={@path}
      aria-labelledby={if(@primary_review_dom?, do: "session-file-review-title")}
    >
      <div class="wb-preview-subbar">
        <span
          :if={@primary_review_dom?}
          id="session-file-review-title"
          class="mono muted wb-preview-path"
        >
          {@path}
        </span>
        <span :if={not @primary_review_dom?} class="mono muted wb-preview-path">{@path}</span>
        <div class="session-file-actions">
          <.link :if={@full_review_path} class="btn btn-sm" navigate={@full_review_path}>
            Open full review
          </.link>
        </div>
      </div>

      <.live_component
        module={FilePane}
        id={"wb-file-pane-" <> @dom_id}
        session_id={@session_id}
        conversation_id={@conversation_id}
        path={@path}
        source={@source}
        source_label={@source_label}
        alternate_source={@alternate_source}
        alternate_label={@alternate_label}
        changed?={@changed?}
        deleted?={@deleted?}
        archived?={@archived?}
        readonly?={@readonly?}
        poll?={@poll?}
      />
    </aside>

    <div :if={not @has_active_session?} class="wb-pane-empty" data-contextual-empty="file_preview">
      <p class="muted">No active session selected — open or focus a session pane to preview files.</p>
    </div>

    <div :if={@has_active_session? and is_nil(@path)} class="wb-pane-empty">
      <p class="muted">Select a file from the File browser to preview or edit it here.</p>
      <button
        :if={@show_open_browser_button?}
        type="button"
        class="btn btn-sm"
        phx-click="wb_open_pane"
        phx-value-kind="file_browser"
        phx-value-position="left"
        phx-value-ratio="0.24"
      >
        Open file browser
      </button>
    </div>
    """
  end

  attr :pane, :map, required: true
  attr :socket, :any, required: true
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :sidebar_context, :map, required: true
  attr :workspace, :map, required: true
  attr :artifacts, :map, default: %{}

  def extension_pane(assigns) do
    pane = assigns.pane
    params = pane["params"] || %{}
    ext_id = params["ext_id"]
    pane_slug = params["pane_slug"]

    resolved =
      case Extensions.find_pane(ext_id, pane_slug) do
        {:ok, spec} -> spec
        :error -> nil
      end

    pane_context =
      Map.merge(assigns.sidebar_context, %{
        pane_id: pane["id"],
        params: params,
        workspace: assigns.workspace,
        artifacts: assigns.artifacts
      })

    assigns =
      assign(assigns,
        ext_id: ext_id,
        pane_slug: pane_slug,
        resolved: resolved,
        pane_context: pane_context,
        dom_id: "wb-ext-" <> DynamicWorkbench.dom_safe_id(pane["id"] || "ext")
      )

    ~H"""
    <div id={@dom_id} class="wb-extension-pane" data-ext-id={@ext_id} data-pane-slug={@pane_slug}>
      <%= cond do %>
        <% is_nil(@resolved) -> %>
          <div class="wb-pane-empty">
            <p class="muted">
              Extension pane <code class="mono">{@ext_id}:{@pane_slug}</code> is not currently loaded.
            </p>
          </div>
        <% @resolved.kind == :page -> %>
          {live_render(@socket, HWeb.ExtensionPaneLive,
            id: @dom_id <> "-page",
            session: %{
              "embedded_pane" => true,
              "slug" => @resolved.slug,
              "pane_id" => @pane["id"]
            }
          )}
        <% @resolved.kind == :live_component -> %>
          <.live_component
            module={@resolved.module}
            id={@dom_id <> "-live"}
            pane={@pane_context}
            session_id={@session_id}
            conversation_id={@conversation_id}
          />
        <% true -> %>
          {apply(@resolved.module, @resolved.function, [
            %{
              id: @pane["id"],
              ext_id: @resolved.ext_id,
              pane: @pane_context,
              sidebar: @sidebar_context
            }
          ])}
      <% end %>
    </div>
    """
  end

  attr :pane, :map, required: true
  attr :socket, :any, required: true
  attr :session, :map, default: nil

  def workspaces_pane(assigns) do
    pane = assigns.pane
    params = pane["params"] || %{}
    pane_id = pane["id"] || "workspaces"
    env_id = State.non_empty(params["env_id"]) || (assigns.session && assigns.session.env_id)
    path = State.non_empty(params["path"]) || (assigns.session && assigns.session.cwd) || ""

    assigns =
      assign(assigns,
        dom_id: "wb-ws-live-" <> DynamicWorkbench.dom_safe_id(pane_id),
        live_session: %{
          "embedded_pane" => true,
          "pane_id" => pane_id,
          "env_id" => env_id,
          "path" => path
        }
      )

    ~H"""
    <div id={@dom_id <> "-wrap"} class="wb-workspaces-pane" data-workspaces-pane={@pane["id"]}>
      {live_render(@socket, HWeb.WorkspaceLive, id: @dom_id, session: @live_session)}
    </div>
    """
  end

  attr :pane, :map, required: true
  attr :socket, :any, required: true
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :workbench_id, :string, default: "default"

  def settings_pane(assigns) do
    pane = assigns.pane
    params = pane["params"] || %{}
    pane_id = pane["id"] || "settings"

    return_to =
      cond do
        is_binary(assigns.session_id) and assigns.session_id != "" ->
          "/sessions/#{assigns.session_id}/conversations/#{assigns.conversation_id || "1"}"

        is_binary(assigns.workbench_id) and assigns.workbench_id != "default" ->
          "/workbench/#{assigns.workbench_id}"

        true ->
          "/workbench"
      end

    assigns =
      assign(assigns,
        dom_id: "wb-settings-live-" <> DynamicWorkbench.dom_safe_id(pane_id),
        live_session: %{
          "pane_id" => pane_id,
          "tab" => State.non_empty(params["tab"]),
          "provider" => State.non_empty(params["provider"]),
          "return_to" => return_to
        }
      )

    ~H"""
    <div id={@dom_id <> "-wrap"} class="wb-settings-pane-wrap" data-settings-pane={@pane["id"]}>
      {live_render(@socket, HWeb.SettingsPaneLive, id: @dom_id, session: @live_session)}
    </div>
    """
  end

  attr :pane, :map, required: true
  attr :artifacts, :map, default: %{}

  def artifact_pane(assigns) do
    artifact_id = get_in(assigns.pane, ["params", "artifact_id"])
    artifact = if is_binary(artifact_id), do: Map.get(assigns.artifacts || %{}, artifact_id)

    assigns = assign(assigns, artifact_id: artifact_id, artifact: artifact)

    ~H"""
    <div class="wb-pane-empty" data-artifact-id={@artifact_id}>
      <p :if={@artifact} class="mono">{@artifact["title"] || @artifact_id}</p>
      <p :if={is_nil(@artifact)} class="muted">
        Artifact <span :if={@artifact_id} class="mono">{@artifact_id}</span> is not available yet.
      </p>
    </div>
    """
  end

  defp source_label("working"), do: "Working file"
  defp source_label("head"), do: "HEAD"
  defp source_label(_commit), do: "Commit file"
end
