defmodule HWeb.PageTitle do
  @moduledoc "Informative browser-title text; the root layout appends the H brand."

  def session(%{title: title}, _) when is_binary(title) and title != "", do: title
  def session(%{cwd: cwd}, _) when is_binary(cwd) and cwd != "", do: Path.basename(cwd)
  def session(_, sid), do: sid

  def review(session, sid, nil), do: session(session, sid) <> " — File review"

  def review(session, sid, %{path: path}),
    do: session(session, sid) <> " — " <> path <> " — File review"
end
