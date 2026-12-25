defmodule Mix.Tasks.Hiweb.Dev do
  use Mix.Task

  @shortdoc "Starts a development web UI attached to an existing H daemon"
  @moduledoc """
  Starts only the development web client, never a daemon.

      mix hiweb.dev --attach --data-dir ~/.local/share/h --port 4001

  Options:

    * `--attach` — required explicit acknowledgement of attach-only mode
    * `--data-dir` — existing daemon connection directory; defaults to
      `H_DATA_DIR` or `~/.local/share/h`
    * `--no-extensions` — skip configured extension UI (also `H_NO_EXTENSIONS=1`)
    * `--port` — development web port (default 4001)
    * `--bind` — concrete IP address (default 127.0.0.1); non-loopback
      exposes development facilities and must only be used on a trusted network

  Builds assets once and watches Tailwind CSS and bundled JavaScript. Phoenix
  reloads web modules, templates and static assets. Requires Node.js and installed
  asset dependencies (`mix assets.setup` in clients/web).

  Loads enabled, trusted prebuilt packages from the selected data directory's
  extensions.json and registers their web UI only. No extension services start.
  Rebuild packages and restart this server to pick up extension code changes.

  Requires MIX_ENV=dev. The selected daemon must already be running. Ctrl-C
  stops this web process, not H.app. Engine edits do not affect that daemon.
  """

  # Loads runtime configuration and compiles, but does NOT start applications.
  # Override embedded startup after that configuration, before app.start.
  @requirements ["app.config"]

  @impl true
  def run(args) do
    if Mix.env() != :dev, do: Mix.raise("mix hiweb.dev requires MIX_ENV=dev")

    if Process.whereis(H.Daemon.Instance) || Process.whereis(HWeb.Supervisor) do
      Mix.raise("Run mix hiweb.dev in a fresh Mix process, before applications start.")
    end

    config =
      case HWeb.DevServer.parse(args) do
        {:ok, config} -> config
        {:error, message} -> Mix.raise(message)
      end

    :ok = HWeb.DevServer.configure(config)
    {:ok, _} = Application.ensure_all_started(:req)

    case HWeb.DevServer.probe(config) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end

    case HWeb.DevServer.load_extensions(config) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end

    node =
      case HWeb.DevAssets.validate() do
        {:ok, node} -> node
        {:error, message} -> Mix.raise(message)
      end

    case HWeb.DevAssets.build(node) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end

    endpoint = Application.fetch_env!(:harness_web, HWeb.Endpoint)

    Application.put_env(
      :harness_web,
      HWeb.Endpoint,
      Keyword.put(endpoint, :watchers, HWeb.DevAssets.watchers(node)),
      persistent: true
    )

    unless HWeb.DevServer.loopback?(config) do
      Mix.shell().info(
        "WARNING: Development reload/debug facilities are exposed on this address. " <>
          "HTTP is unencrypted: login tokens and session cookies can be intercepted. " <>
          "Use only a trusted private network; never a public proxy."
      )
    end

    Mix.shell().info("Attached web UI: #{HWeb.DevServer.url(config)}/inbox")
    Mix.shell().info("H.app keeps running independently. Sign in with its owner token.")
    Mix.Task.run("phx.server", [])
  end
end
