defmodule HWeb.FilePane.Markdown do
  @moduledoc "Safe Markdown representation for a bounded Markdown document."
  use HWeb, :live_component

  @behaviour HWeb.FilePane.Representation
  alias HWeb.Markdown

  @impl true
  def id, do: "markdown"
  @impl true
  def label, do: "Markdown"
  @impl true
  def extensions, do: ~w(.md .markdown .mdown .mkd)

  @impl true
  def update(%{document: %{kind: :text, text: text}} = assigns, socket) do
    {:ok, assign(socket, assigns) |> assign(:rendered, Markdown.render(text))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="file-pane-markdown markdown">{@rendered}</div>
    """
  end
end
