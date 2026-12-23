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
