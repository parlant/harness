---
layout: doc
title: 'Set up H'
description: 'Install a signed release via shell script, Mix archive, or macOS app bundle, or build from source.'
lang: en
permalink: /docs/setup/
---
Run one H server for each data directory. The bundled daemon and the Phoenix development server both host `:harness` in their BEAM VM and take an exclusive lock on the store.

* Contents
{:toc}

## Install a signed release

Download a prebuilt release for **macOS (`darwin-arm64`)** or **Linux (`linux-arm64`, `linux-x86_64`)** from [GitHub Releases](https://github.com/parlant/harness/releases) or [GitLab Releases](https://gitlab.com/parlant-co/harness/-/releases). Every release archive includes a `BUILD_MANIFEST.json` pinned to its source commit and an OpenSSH signature verified against `packaging/keys/release-signers`.

- **Install with the POSIX shell script**: review [`/install.sh`](/install.sh), then run it to verify the OpenSSH signature and SHA-256 digest, unpack `~/.local/opt/harness/current`, symlink `hi` and `hi-import` into the first writable directory on `PATH` (preferring `/usr/local/bin`, `/opt/local/bin`, `/opt/homebrew/bin`, and `~/.local/bin`, falling back to `~/.bin` last, or overriding with `--bin-dir`), and register a per-user macOS LaunchAgent or Linux `systemd --user` service with `--service`:

```sh
curl -fsSL https://hiness.dev/install.sh | sh -s -- --service
```

- **Install with the Mix archive**: when Elixir and Mix are installed on your machine, install `h_setup.ez` from the signed release and run `mix h.setup`:

```sh
mix archive.install https://gitlab.com/parlant-co/harness/-/releases/v0.11.0/downloads/h_setup.ez
mix h.setup --service
```

- **Install the macOS application bundle (`H.app`)**: visit [hiness.app](https://hiness.app) or download `H-v0.11.0-darwin-arm64.dmg` from [GitHub Releases](https://github.com/parlant/harness/releases) or [GitLab Releases](https://gitlab.com/parlant-co/harness/-/releases/v0.11.0), drag `H.app` to `/Applications`, and launch it. Production macOS releases are Developer ID-signed, notarized, and stapled; keep Gatekeeper checks enabled. `H.app` starts or attaches to the daemon on `~/.local/share/h` and opens the browser with a short-lived, single-use sign-in link. If you reach the login screen, choose **Open H Web UI** again or use **Copy Owner Sign-In Token** as a fallback. The menu also links `hi` onto `PATH` and drains and restarts the daemon.

If macOS blocks a downloaded app, verify its source, signature, and notarization before proceeding. Follow the [macOS install and verification guide](https://hiness.app/bundle/#install-and-verify-happ-on-macos); leave quarantine attributes intact.

To verify a release archive manually before extracting, check `SHA256SUMS.sig` against [`packaging/keys/release-signers`](https://github.com/parlant/harness/blob/main/packaging/keys/release-signers):

```sh
ssh-keygen -Y verify -f release-signers -I bingboombam@parlant.xyz -n file -s SHA256SUMS.sig < SHA256SUMS
shasum -a 256 -c SHA256SUMS
```

## Embed H in an Elixir application

Install [`hiness` from Hex](https://hex.pm/packages/hiness) to run the core daemon inside your application's BEAM VM. Use the signed bundles to run `hi`, `hiweb`, or `H.app`. Follow the [embedding guide](/docs/architecture/#embed-the-core-in-an-otp-application) and browse the [Elixir API reference on HexDocs](https://hiness.hexdocs.pm/).

## Build a bundle from source (terminal and web)

Clone the [H repository on GitHub](https://github.com/parlant/harness) or [GitLab](https://gitlab.com/parlant-co/harness) on macOS or Linux. Building from source requires Elixir 1.20 with Erlang/OTP 29, Rust with Cargo, Node with npm for the web assets, and Python 3 for packaging and smoke checks. Build the self-contained release bundle and start the foreground daemon:

```sh
mix h.build --release
export PATH="$PWD/dist/harness/bin:$PATH"
hi daemon start
```

Keep `hi daemon start` running in its terminal. Open a second terminal, add the bundle's absolute `dist/harness/bin` directory to `PATH`, and run `hi daemon status` to confirm the client reaches the daemon. Open `http://127.0.0.1:4200/inbox` in your browser and sign in with the token stored in `${H_DATA_DIR:-$HOME/.local/share/h}/auth.token`.

To install your source build into `~/.local/opt/harness/current` for daily use, follow [manage the daemon](/docs/daemon/).

## Try Code Mode

Native 0.11.0 bundles include `hi-code-mode`, and the bundled launcher configures its path. Existing sessions retain their harness; create a new session to opt in.

For a source or Hex installation, build the optional `hi-code-mode` runner using the [native build instructions](https://github.com/parlant/harness/blob/main/native/code_mode/README.md), then set its absolute path in the daemon's environment before starting the daemon:

```sh
export H_CODE_MODE_RUNNER=/absolute/path/to/hi-code-mode
```

Choose **Code Mode** in the web **New session** harness picker (or switch the composer harness selector before sending the first message), or run:

```sh
hi --harness code_mode
```

Ask for an authorized tool lookup to check `discover` without running WASM. Execution through `code` requires the live v2 runner; an absent or incompatible runner reports an error, with no Node or Elixir fallback. Read the [Code Mode overview](/features/code-mode/), [live API contract](https://github.com/parlant/harness/blob/main/docs/architecture/code-mode.md), and [interruption boundary](/docs/security/#run-code-mode-with-delegated-tool-authority) before asking it to change files or run commands.

## Develop from source instead

To run the Phoenix web workbench with live reloading from the repository root, build the editor assets and start `mix phx.server`:

```sh
(cd clients/web/assets && npm ci && npm run build)
(cd clients/web && mix deps.get && mix phx.server)
```

Open `http://127.0.0.1:4000` in your browser. If you only need the headless daemon HTTP and socket API during development, run `bin/h-daemon` instead of `mix phx.server`:

```sh
mix deps.get
mix compile
bin/h-daemon
```

`bin/h-daemon` loads compiled beams from `_build/dev` by default; set `H_BUILD_PATH` when you compile into a custom Mix build directory. Install the `hi` terminal binary from the checkout root with `cargo install --locked --path clients/tui` and ensure Cargo's bin directory is on your `PATH`.

## Make the first connection

1. Confirm your store path. H stores session data and credentials in `~/.local/share/h` by default. When you override `H_DATA_DIR`, pass the same absolute path to the daemon and to every `hi` client.
2. [Configure a model provider](/docs/providers/). Run `hi login` for a ChatGPT Codex account, or save an API key through `/key set` in `hi` or **Account settings** in `hiweb`.
3. Change into a project checkout you trust, run `hi`, and select a model with `/model`. Submitting a prompt sends project context to your chosen provider and lets tools execute with your OS user's permissions. Press Enter to send your first prompt.
4. Close the client with `/quit`, then run `hi -r` in the same project directory to reattach, or run `hi inbox` to browse sessions across all workspaces.

## Troubleshoot startup

If startup reports an address in use or a locked store, another daemon or Phoenix server is already running against that data directory. Run `hi daemon status` with your target `H_DATA_DIR` to inspect the active server. When running a second development instance alongside your daily daemon, give the second instance its own `H_DATA_DIR`, a separate web `PORT`, and a separate browser profile so localhost cookies stay isolated. If a model appears in `/model` but refuses to run, check [providers and credentials](/docs/providers/) to ensure an active key or login is saved for that provider.

[Checkout quickstart](https://github.com/parlant/harness/blob/main/README.md) · [Bundle layout](https://github.com/parlant/harness/blob/main/rel/README.md)
