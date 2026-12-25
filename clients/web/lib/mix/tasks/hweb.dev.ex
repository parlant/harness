defmodule Mix.Tasks.Hweb.Dev do
  use Mix.Task

  @shortdoc "Alias for mix hiweb.dev"
  @moduledoc "Compatibility alias for `mix hiweb.dev`. See `mix help hiweb.dev`."

  @impl true
  def run(args), do: Mix.Task.run("hiweb.dev", args)
end
