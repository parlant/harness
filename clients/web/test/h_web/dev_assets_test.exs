defmodule HWeb.DevAssetsTest do
  use ExUnit.Case, async: true

  alias HWeb.DevAssets

  test "reports missing tools and dependencies without installing anything" do
    assert {:error, message} = DevAssets.validate("/unused", nil)
    assert message =~ "Node.js"
    assert {:error, message} = DevAssets.validate("/unused", "/node")
    assert message =~ "mix assets.setup"
  end

  test "assets.setup installs locked npm dependencies without booting applications" do
    assert Mix.Project.config()[:aliases][:"assets.setup"] == "cmd --cd assets npm ci"
  end

  test "watch command belongs to Phoenix and uses the asset directory" do
    assert [{"/node", ["build.mjs", "--watch", cd: dir]}] = DevAssets.watchers("/node")
    assert dir == DevAssets.directory()
    assert File.regular?(Path.join(dir, "build.mjs"))
  end

  test "development reload covers web modules, templates and non-CSS static assets" do
    config = Config.Reader.read!(Path.expand("../../config/dev.exs", __DIR__))
    patterns = config[:harness_web][HWeb.Endpoint][:live_reload][:patterns]

    for path <- ~w(lib/h_web/live/session_live.ex lib/h_web/live/session_live.html.heex
                   priv/static/app.css priv/static/app.js priv/static/images/test.svg
                   priv/static/images/test.webp priv/static/fonts/test.woff2) do
      assert Enum.any?(patterns, &Regex.match?(&1, path)), "not watched: #{path}"
    end
  end
end
