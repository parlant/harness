# Release H

H releases have one source version and two delivery paths. Native releases bundle `hi`, `hi-import`, `hi-exec`, `hi-mcp`, `hi-code-mode`, `hiweb`, the OTP daemon, and optional extensions; macOS also has H.app. `hiness` is the core library on Hex; its OTP app and configuration key remain `:harness`. The separate `h_setup` Mix archive installs signed native bundles. Publishing `h_setup` on Hex is a separate decision from publishing the `.ez` assets.

This is the procedure for a **new release**, not an outstanding checklist for
0.11.0. Read the [release-record index](announcements/README.md) and
[completed 0.11.0 publication record](announcements/v0.11.0/README.md) for actual
outcomes. That release had an explicitly recorded CI publication exception and
owner-approved Hex-first sequence; neither changes the default sequence below.

## Choose the version and scope

- Start at the last published tag reachable from the candidate (`git describe --tags --abbrev=0 HEAD`, then confirm it against the [release record](../websites/shared/data/releases.yml) and the forges). Review `git log --no-merges <base>..HEAD` and `git diff <base>..HEAD`, not just the most recent merge. Note API, CLI, storage, runtime and migration changes. Use [SemVer](https://semver.org/): a patch for compatible fixes, a minor for compatible new capability, and a major for incompatible public API changes after 1.0. While `0.x`, call out incompatibilities explicitly and use a minor, not a patch, for a planned breaking release. Review prerelease and stable update channels separately.
- Set `VERSION` to the chosen version without `v`, and `TAG=v$VERSION`. Align `mix.exs`, `clients/web/mix.exs`, `installer/mix.exs`, the four [bundled extensions](../extensions/), and the `h-tui`, `hi-import`, and `hi-code-mode` package versions in both `Cargo.toml` and `Cargo.lock` files. The tag-mode [Hex smoke](../scripts/ci/smoke-hex.exs) checks the three main Mix versions; it does not check Rust or extension versions. macOS bundle metadata and tarball names derive from the build manifest, not from separate website version strings. The sample extension and site tooling have their own versioning.
- Prepare the release notes, evidence range, and publication copy, including `docs/announcements/v<VERSION>/appcast-notes.md` with the changes to display inside H.app's Sparkle update dialog. Keep the public `current_version`, downloads, and news unchanged until the artifacts exist and are verified. A source build version is not a published version. Keep a working install path to the previous release through the rollout. In particular, pin any old versioned filenames under `permalink/latest/downloads` to their previous tag's `/releases/<tag>/downloads/<file>` path before changing what `latest` resolves to, or coordinate that switch explicitly. The stable `h_setup.ez` alias is a separate case.

## Repeatable pre-tag gate

Run against the exact clean candidate to be tagged, with Elixir 1.20 / OTP 29 (see [CI](../.gitlab-ci.yml) for pinned images), Hex 2.7+, Rust/Cargo and a native linker for the source-built Scandir dependency, and the locked site dependencies. Use disposable checkouts, test stores and fake providers. Never run `deps.get` or compile native dependencies through shared dependency symlinks: use writable copies or install into private paths. On macOS use an agent-owned `MIX_BUILD_PATH` under `/private/tmp`. Keep deploy and signing credentials out of pre-tag checks.

```sh
: "${VERSION:?Set VERSION to the chosen candidate version without v}"
export VERSION
export TAG="v$VERSION"
git diff --check
git status --short                        # must be clean (use a disposable checkout)
git rev-parse HEAD                        # record the candidate SHA

export MIX_ENV=test
mix deps.get --check-locked
mix format --check-formatted
mix compile --warnings-as-errors
mix test --no-start
H_VALIDATE_USAGE_RULES=1 MIX_ENV=dev mix docs --warnings-as-errors
MIX_ENV=dev mix hex.audit
MIX_ENV=dev mix hex.publish --dry-run --yes
CI_COMMIT_TAG="$TAG" elixir scripts/ci/smoke-hex.exs # exercises tag checks without creating a tag

(cd clients/web && mix deps.get --check-locked && mix format --check-formatted &&
  mix compile --warnings-as-errors && mix test --no-start)
(cd installer && mix format --check-formatted && mix compile --warnings-as-errors && mix test --no-start &&
  MIX_ENV=docs mix deps.get --check-locked && MIX_ENV=docs mix docs --warnings-as-errors &&
  MIX_ENV=docs mix hex.publish --dry-run --yes)
for client in clients/tui clients/import native/code_mode; do
  cargo metadata --locked --no-deps --format-version 1 --manifest-path "$client/Cargo.toml"
done
for client in clients/tui clients/import; do
  cargo test --locked --manifest-path "$client/Cargo.toml"
done

python3 -B scripts/test-install-sh.py
python3 -B scripts/test-generate-appcast.py
python3 -B scripts/test-release-artifacts.py
python3 -B scripts/test-package-code-mode-notices.py
python3 -B scripts/test-macos-packaging.py
diff -u scripts/install.sh websites/hiness.dev/install.sh
for site in websites/hiness.dev websites/hiness.app; do
  (cd "$site" && npm ci --prefer-offline --ignore-scripts --no-audit --fund=false &&
    BUNDLE_FROZEN=true bundle install && make verify && make verify-prod)
done
python3 -B scripts/test-site-releases.py
```

Stop at failures; compare all three Rust package versions reported by `cargo metadata` with `VERSION`. The Hex smoke builds the actual tarball, resolves its dependencies without the checkout lockfile, and boots the embedded daemon against a disposable store with no API listeners or model calls. Use `mix hex.build --unpack --output /path/to/new-directory` to inspect contents when packaging changes.

Also run locked dependency checks, `mix check` and `mix test --no-start` in each
bundled extension and `examples/extension_template`, with separate private build
paths. Record any additional web JavaScript and analytics asset checks relevant
to the release scope. The shell block above is not a substitute for reviewing
all changed subprojects or the actual CI job results.

Every native release ships Code Mode, even though it is optional for Hex users.
Run the [runner build and test sequence](../native/code_mode/README.md#build),
including locked Rust tests/Clippy, protocol tests with `CODE_MODE_SLOW_TESTS=1`,
and `scripts/smoke-code-mode-runtime.py`. Set `HI_CODE_MODE_GUEST` to the freshly
built guest for direct Cargo builds and `HI_CODE_MODE_BIN` for native protocol
tests. Run core tests again with `H_CODE_MODE_RUNNER` pointing to that release
helper. Do not confuse a core suite that skips runner-dependent tests with this
integration check. The tag pipeline's separate `test:code-mode` job is required.

For native changes, exercise `scripts/build-bundle.sh`, `scripts/smoke-bundle.py` and `scripts/package-release.sh` on each supported target in a disposable environment (CI has manual branch bundle jobs). Code Mode notice packaging requires Python 3.11+ and the reviewed Rust 1.100.0 compiler commit; unknown toolchains/dependency versions fail closed. Run `python3 -B scripts/test-package-code-mode-notices.py` and inspect/verify `share/code-mode/notices` in each final artifact. See the [Code Mode notice review](../native/code_mode/notices/README.md) for exact coverage, offline assembly, runtime pins and update procedure. This is not a whole-app compliance or advisory-clearance claim. For installer changes also run `scripts/smoke-install.py` on a built bundle. For a macOS release, check the [permissions and migration matrix](architecture/macos-permissions.md) on a disposable macOS user/system, including an upgrade from the previous signed build. An ad-hoc build is not a Gatekeeper or Sparkle upgrade test.

For local packaging checks, `scripts/build-macos-app.sh <bundle-dir> <output-dir>`
defaults to ad-hoc signing; production runs use `APPLE_CODESIGN_IDENTITY` and
notarization credentials (`H_REQUIRE_PRODUCTION=1` also rejects an ad-hoc identity).
Any non-ad-hoc identity requires notarization. The existing JIT entitlement profile
is applied only to `beam.smp` and `hi-code-mode`, not helpers, launchers, libraries
or the outer app. Sparkle is freshly extracted from a checksum-verified private
snapshot of the pinned archive on every run; only the archive is cached.
`H_SPARKLE_FRAMEWORK` is a development-only override and is rejected in production.
Without an output directory, `fetch-sparkle.sh` returns a live private extraction;
the caller owns cleanup of its parent temporary directory. Local fixture tests do
not establish Developer ID/Gatekeeper, TCC continuity or signed-update behavior;
those still require the production macOS smoke and permissions matrix.

Record the scope, chosen version/base, exact candidate SHA, checks with results, expected artifact set, and any blockers. Before approval, confirm `v*` tag protection, runner availability and protected GitLab settings without exposing keys. The tag pipeline builds Linux on both architectures and automatically requires the Apple Silicon bundle job on `h-macos-arm64`; branch bundle jobs remain manual. Confirm Developer ID and notarization credentials, `H_RELEASE_SIGNING_KEY` matching the published allowed signer and configured as a file-type variable or raw PEM, GitHub mirror setup and `GITHUB_RELEASE_TOKEN`, the Sparkle signing key matching the installed app's `SUPublicEDKey`, and publisher authorization (protected `HEX_API_KEY` for CI). Confirm the version/tag is unused on both forges and any intended Hex packages. Tagged publication requires all three native targets, Developer ID signing and notarization for macOS, and production release signatures. Missing runners, credentials or artifacts block release; unsigned/ad-hoc builds are local development checks only.

**Stop for explicit owner approval of the version, candidate SHA, artifact set, and publication plan before creating a tag or pushing either repository.** Pushing a version tag starts jobs that publish public native assets automatically. Pushing the protected default branch can deploy both H sites automatically. A passing local check is not approval. If the SHA or scope changes, repeat the gate and obtain approval for the new candidate.

## After release approval

1. **Origin, then source mirror.** Land the approved candidate on the GitLab origin's default branch under the agreed rollout plan and verify its SHA and branch checks. Create an annotated `v<VERSION>` tag at that SHA and push only that tag to `origin` (`parlant-co/harness`), not every local tag. Verify the GitHub source mirror (`parlant/harness`) has the same commit and peeled tag; if mirroring needs operator action, sync only the approved refs. Source mirroring is separate from copying release assets. Do not tag a different SHA to work around mirror lag.
2. **Watch the tag pipeline.** Require passing `test:elixir`, `test:hex`, `test:rust`, `test:code-mode`, and `test:websites`, both Linux bundle jobs, the installer archive, and the required macOS job. The macOS job builds and smokes the tarball, then `build-macos-app.sh` signs the app and nested code, notarizes/staples `H.app` before packaging, and signs, notarizes and staples the DMG. The packager reopens the completed app ZIP and mounts the finished DMG read-only without opening a GUI. For both copies it compares the embedded build manifest and app version with the input bundle, verifies Code Mode notices without Cargo, checks deep/strict code signatures and production staples, and runs headless BEAM/Scandir, native-helper and Code Mode JIT smoke tests before detaching its own mount. Confirm production settings and the actual job results. [`release:publish`](../.gitlab-ci.yml) uses the bundle artifacts to generate and sign `SHA256SUMS` and `release-manifest.json`, verify them, and generate `appcast.xml` with an Ed25519-signed app ZIP enclosure. [`gitlab-release.sh`](../scripts/ci/gitlab-release.sh) uploads to GitLab's Generic Package Registry and creates release links, then mirrors release metadata and assets to GitHub if configured. A release page can appear before all assets are present; wait for the job and inspect both forges.
3. **Verify native downloads before promoting the release.** Fetch the tag-specific links anonymously from both forges, following redirects and checking files rather than HTTP status alone. For a full release, expect `harness-v<VERSION>-{linux-x86_64,linux-arm64,darwin-arm64}.tar.gz`, `H-v<VERSION>-darwin-arm64.{dmg,app.zip}`, `h_setup.ez` and `h_setup-v<VERSION>.ez`, `SHA256SUMS`, `release-manifest.json`, their `.sig` files and `appcast.xml`. Run `env -u H_ALLOW_UNSIGNED scripts/verify-release.sh /path/to/downloads` from a trusted checkout with the tracked `packaging/keys/release-signers` (no local signer overrides). It verifies both signatures, file hashes and embedded tarball provenance. Also run `python3 scripts/ci/check-release-artifacts.py /path/to/downloads --version "$VERSION" --commit <approved-source-sha>` using the reviewed checker to inspect all tarballs and the app ZIP, including packaged notices. The container checker does not replace signature or DMG checks. Compare the manifest tag, version, commit and target set with the approved release, then verify the DMG and extracted app with `codesign`, `xcrun stapler validate` and Gatekeeper in the macOS smoke environment. Check the live Sparkle feed URL (by default GitHub's `latest/download/appcast.xml`), enclosure URL, size and signature against the published ZIP and app key; test the upgrade from the previous signed app. Smoke a fresh install and update using isolated homes/stores. If any artifact, signature, feed or mirror check fails, stop promotion and investigate. Do not move or reuse a published SemVer tag to change the bits.
4. **Publish Hex from the verified tag.** Confirm GitHub tag links resolve before publishing docs. Use the protected manual `release:hex` job or, from a clean tag checkout, confirm auth with `mix hex.user whoami` (authenticate with `mix hex.user auth` if needed), then run `MIX_ENV=dev mix deps.get --check-locked` and `MIX_ENV=dev mix hex.publish`. CI allows the core job after the Elixir and Hex smoke jobs without waiting for native publication; the release procedure waits for Step 3. If publishing `h_setup` to Hex was separately approved, use `release:hex-installer` (requires the native publish job and a nonempty `SHA256SUMS.sig`) or run `MIX_ENV=docs mix deps.get --check-locked` and `MIX_ENV=docs mix hex.publish` in `installer/` from the same tag. Run each publisher only once. Verify the exact version on [Hex](https://hex.pm/packages/hiness) and [HexDocs](https://hiness.hexdocs.pm/), check docs source links, and resolve `{:harness, "== <VERSION>", hex: :hiness}` in a clean consumer project. If only docs failed, retry `mix hex.publish docs` in the appropriate project/environment at the same tag.
5. **Promote on both H sites.** After the artifact/link checks, update the [shared release record](../websites/shared/data/releases.yml), download examples, and any package quickstart version that now has a verified published counterpart. Use the actual publication date and only verified artifacts. Review tag-specific and `latest` URLs, run `make verify` and `make verify-prod` for both sites, obtain approval for the rendered pages and deploy via GitLab's protected default branch (Cloudflare Pages). Verify the live releases/install pages, downloads and redirects on both domains. Add the approved human release notes to the forge release descriptions after CI has written the stock descriptions. The appcast generator reads version-specific `docs/announcements/v<VERSION>/appcast-notes.md` from the tagged tree (or an existing release ledger entry with highlights); it fails rather than publishing an update dialog with only a link when neither exists. Prepare these notes before tagging, even when the public website ledger must wait for artifact verification. Check the generated appcast's inline changelog before publishing; a later site deploy does not rewrite the tagged appcast.
6. **Article, then social.** Approve the final rendered article, links, and media under the editorial site's contract before moving the draft to `_posts/`. The separate editorial checkout has its own GitLab/Cloudflare deploy. Check the actual live article, canonical URL, link targets, media and social preview before posting the separately approved LinkedIn and ElixirForum copy; use the confirmed URLs, not prospective ones. Record live links and verification results in the release handoff.

See the [release-record index](announcements/README.md) for completed releases
and historical preparations. The [0.6.0 editorial package](announcements/v0.6.0/README.md)
is a retained draft/checklist, not evidence that its article or social copy was
approved or published.

## Record the outcome without rewriting preparation

Keep a short publication summary with the immutable tag/commit, actual native
and Hex publication dates, artifact/mirror verification and deployment evidence.
Label pre-tag handoffs and failed/superseded candidates as historical, and link
them from that summary rather than leaving old blockers under a current status.
A source version, a tag, a release page and a completed publication are different
facts. Record test revisions/platforms and skipped or failed checks explicitly.

Separate headless app signing/runtime checks, Sparkle enclosure compatibility,
and isolated shell-installer/store upgrades from interactive Sparkle
installation/relaunch and macOS permission persistence. If manual checks were
not exercised, state that and record the owner-approved disposition; do not infer
TCC continuity, active-effect upgrade safety or downgrade support from them.
If publication needs an exception, retain the failed job result, corrected
checker revision, exact unchanged payload provenance and owner authorization.
Never describe a failed tag pipeline as green or move its tag to hide the failure.
See the [0.11.0 evidence](../websites/shared/docs/v0.11.0-promotion-preparation.md)
for the distinction between failed CI publication and verified publication.
