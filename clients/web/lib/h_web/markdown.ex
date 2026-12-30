defmodule HWeb.Markdown do
  @moduledoc "Renders untrusted Markdown as a restricted set of HTML elements."

  use Phoenix.Component

  import HWeb.CoreComponents, only: [icon: 1]
  import Phoenix.HTML, only: [attributes_escape: 1, raw: 1]

  alias HWeb.{ReviewPath, WorkspaceMedia}

  @elements ~w(p h1 h2 h3 h4 h5 h6 strong em del blockquote ul ol li pre code table thead tbody tr th td)
  @console_languages ~w(console shell-session sh-session bash-session terminal bash sh shell zsh fish powershell)

  @doc "Renders Markdown; only a host-supplied link builder enables workspace file links."
  @spec render(String.t(), String.t() | nil, (String.t() -> String.t()) | nil) ::
          Phoenix.HTML.safe()
  def render(text, session_id \\ nil, review_link \\ nil)

  def render(text, session_id, review_link) when is_binary(text) do
    # The parser returns a usable AST even for an unfinished streaming fence.
    {_, ast, _} = EarmarkParser.as_ast(text, gfm_tables: true)
    raw(render_nodes(ast, {session_id, review_link}))
  end

  defp render_nodes(nodes, context), do: Enum.map(nodes, &render_node(&1, context))

  defp render_node(text, _context) when is_binary(text),
    do: Plug.HTML.html_escape_to_iodata(text)

  defp render_node({_, _, _, %{verbatim: true}}, _context), do: []

  defp render_node({"pre", _, [{"code", attrs, children, _}], _}, _context) do
    language = List.keyfind(attrs, "class", 0, {"class", ""}) |> elem(1)
    code = children |> render_nodes({nil, nil}) |> raw()

    code_block(%{__changed__: nil, console?: language in @console_languages, code: code})
    |> Phoenix.HTML.Safe.to_iodata()
  end

  defp render_node({"code", _, children, _}, {:link, context}) do
    ["<code>", render_nodes(children, context), "</code>"]
  end

  defp render_node({"code", _, children, _}, context) do
    inline_code(%{__changed__: nil, code: children |> render_nodes(context) |> raw()})
    |> Phoenix.HTML.Safe.to_iodata()
  end

  defp render_node({"a", attrs, children, _}, {_, review_link} = context) do
    case List.keyfind(attrs, "href", 0) do
      {"href", "workspace:" <> path} when is_function(review_link, 1) ->
        case ReviewPath.from_reference(path) do
          {:ok, path} ->
            {:safe, attributes} =
              attributes_escape([
                {:href, review_link.(path)},
                {:"data-phx-link", "patch"},
                {:"data-phx-link-state", "push"},
                {:"data-review-link", true},
                {:aria_controls, "session-file-review"}
              ])

            ["<a", attributes, ">", render_nodes(children, {:link, context}), "</a>"]

          :error ->
            render_nodes(children, context)
        end

      {"href", href} ->
        case URI.new(href) do
          {:ok, %URI{scheme: scheme, host: host}}
          when scheme in ["https", "http"] and is_binary(host) and host != "" ->
            {:safe, attributes} =
              attributes_escape(href: href, target: "_blank", rel: "noopener noreferrer")

            ["<a", attributes, ">", render_nodes(children, {:link, context}), "</a>"]

          _ ->
            render_nodes(children, context)
        end

      _ ->
        render_nodes(children, context)
    end
  end

  # Never fetch URLs from assistant Markdown. A workspace reference is translated
  # into a same-session, raster/video-only preview through the owner endpoint.
  defp render_node({"img", attrs, _, _}, {session_id, _review_link}) do
    {_, alt} = List.keyfind(attrs, "alt", 0, {"alt", ""})

    with {:ok, sid} <- require_session_id(session_id),
         {:ok, path} <- fetch_workspace_src(attrs),
         {:ok, media} <- WorkspaceMedia.from_reference(sid, path) do
      render_media(media, alt)
    else
      :error -> Plug.HTML.html_escape_to_iodata(alt)
    end
  end

  defp render_node({tag, _, _, _}, _context) when tag in ~w(br hr), do: ["<", tag, ">"]

  defp render_node({tag, _, children, _}, context) when tag in @elements do
    ["<", tag, ">", render_nodes(children, context), "</", tag, ">"]
  end

  defp render_node({_, _, children, _}, context), do: render_nodes(children, context)

  attr :code, :any, required: true

  defp inline_code(assigns) do
    ~H"""
    <span class="inline-code" data-inline-code><code>{@code}</code><button
      type="button"
      class="inline-code-copy-btn copy-btn"
      data-copy-btn
      aria-label="Copy inline code"
      title="Copy inline code"
    ><.icon name={:copy} class="toolbar-icon icon-copy" /><.icon
      name={:check}
      class="toolbar-icon icon-check"
    /></button><span class="inline-code-copy-feedback" role="status" data-copy-status></span></span>
    """
  end

  attr :console?, :boolean, required: true
  attr :code, :any, required: true

  defp code_block(assigns) do
    ~H"""
    <div class={["markdown-code-block", if(@console?, do: "console-block")]} data-code-block>
      <pre><code>{@code}</code></pre>
      <div class="code-copy-control">
        <button
          type="button"
          class="code-copy-btn copy-btn"
          data-copy-btn
          aria-label="Copy code"
          title="Copy code"
        >
          <.icon name={:copy} class="toolbar-icon icon-copy" />
          <.icon name={:check} class="toolbar-icon icon-check" />
        </button>
        <span class="code-copy-feedback" role="status" data-copy-status></span>
      </div>
    </div>
    """
  end

  defp render_media({:image, url}, alt) do
    {:safe, attrs} = attributes_escape(src: url, alt: alt, loading: "lazy", decoding: "async")
    ["<img", attrs, ">"]
  end

  defp render_media({:video, url}, alt) do
    {:safe, attrs} =
      attributes_escape(
        src: url,
        aria_label: alt,
        controls: true,
        playsinline: true,
        preload: "none"
      )

    ["<video", attrs, ">", Plug.HTML.html_escape_to_iodata(alt), "</video>"]
  end

  defp require_session_id(sid) when is_binary(sid), do: {:ok, sid}
  defp require_session_id(_), do: :error

  defp fetch_workspace_src(attrs) do
    case List.keyfind(attrs, "src", 0) do
      {"src", "workspace:" <> path} -> {:ok, path}
      _ -> :error
    end
  end
end
