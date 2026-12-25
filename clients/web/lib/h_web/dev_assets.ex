defmodule HWeb.DevAssets do
  @moduledoc false

  @assets_dir Path.expand("../../assets", __DIR__)
  @packages ~w(@tailwindcss/cli tailwindcss daisyui esbuild monaco-editor)

  def directory, do: @assets_dir

  def validate(dir \\ @assets_dir, node \\ System.find_executable("node")) do
    cond do
      is_nil(node) ->
        {:error, "Node.js is required for development assets. Install Node.js and retry."}

      not Enum.all?(
        @packages,
        &File.regular?(Path.join([dir, "node_modules", &1, "package.json"]))
      ) ->
        {:error,
         "Asset dependencies are missing. Run mix assets.setup in clients/web, then retry."}

      true ->
        {:ok, node}
    end
  end

  def build(node) do
    case System.cmd(node, ["build.mjs"],
           cd: @assets_dir,
           into: IO.stream(:stdio, :line),
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {_, _} -> {:error, "Initial asset build failed; fix the reported error and retry."}
    end
  end

  def watchers(node) do
    [{node, ["build.mjs", "--watch", cd: @assets_dir]}]
  end
end
