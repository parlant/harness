defmodule HWeb.FilePane.Representation do
  @moduledoc """
  Contract for trusted, source-build file representations.

  Representations are stateful LiveComponents selected only from the compile-time
  registry. They receive one bounded document map and a plain read-only context;
  workspace data and client input can never select a runtime module. This narrow
  surface is not part of the runtime `H.Extensions.Web` contract and is not a
  general plugin system.
  """

  @callback id() :: String.t()
  @callback label() :: String.t()
  @callback extensions() :: [String.t()]
end

defmodule HWeb.FilePane.Representations do
  @moduledoc "A trusted, source-build registry for FilePane alternate representations."

  @builtins [HWeb.FilePane.Markdown]
  @configured Application.compile_env(:harness_web, :file_pane_representations, [])
  @representations @builtins ++ @configured

  @doc false
  def for_path(path, modules \\ @representations) when is_binary(path) and is_list(modules) do
    extension = path |> Path.extname() |> String.downcase()

    for module <- modules,
        Code.ensure_loaded?(module),
        function_exported?(module, :id, 0),
        function_exported?(module, :label, 0),
        function_exported?(module, :extensions, 0),
        id = module.id(),
        label = module.label(),
        extensions = module.extensions(),
        valid?(id, label, extensions),
        extension in extensions do
      %{id: id, label: label, module: module}
    end
    |> Enum.uniq_by(& &1.id)
  end

  defp valid?(id, label, extensions) do
    is_binary(id) and id != "source" and Regex.match?(~r/\A[a-z][a-z0-9_-]{0,31}\z/, id) and
      is_binary(label) and byte_size(label) in 1..40 and is_list(extensions) and
      extensions != [] and length(extensions) <= 16 and
      Enum.all?(extensions, &valid_extension?/1)
  end

  defp valid_extension?(extension) when is_binary(extension),
    do: Regex.match?(~r/\A\.[a-z0-9]{1,12}\z/, extension)

  defp valid_extension?(_), do: false
end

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
