defmodule Mix.Tasks.Hweb.Dev do
  use Mix.Task

  @shortdoc "Starts a development web UI attached to an existing H daemon"
  @moduledoc """
  Starts only the development web client, never a daemon.

      mix hweb.dev --attach --data-dir ~/.local/share/h --port 4001

  Options:

    * `--attach` — required explicit acknowledgement of attach-only mode
    * `--data-dir` — existing daemon connection directory; defaults to
      `H_DATA_DIR` or `~/.local/share/h`
    * `--port` — development web port (default 4001)
    * `--bind` — concrete IP address (default 127.0.0.1); non-loopback
      exposes development facilities and must only be used on a trusted network

  Requires MIX_ENV=dev. The selected daemon must already be running. Ctrl-C
  stops this web process, not H.app. Engine edits do not affect that daemon.
  """

  # Loads runtime configuration and compiles, but does NOT start applications.
  # Override embedded startup after that configuration, before app.start.
  @requirements ["app.config"]

  @impl true
  def run(args) do
    if Mix.env() != :dev, do: Mix.raise("mix hweb.dev requires MIX_ENV=dev")

    if Process.whereis(H.Daemon.Instance) || Process.whereis(HWeb.Supervisor) do
      Mix.raise("Run mix hweb.dev in a fresh Mix process, before applications start.")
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
