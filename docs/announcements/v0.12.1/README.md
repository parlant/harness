# H 0.12.1 publication record

**Published:** native assets, Hex/HexDocs, and website promotion on December 31, 2026
from annotated tag `v0.12.1` (`84b4f4589abe78a3826c0855ba2c971eaa8b347e`).
Supersedes `v0.12.0` (`e08140848f92b2b46508b7453d3a36a8f1f15a18`) before website
promotion.

- [Release notes](release-notes.md) · [Sparkle dialog copy](appcast-notes.md)
- [All release records](../README.md) · [Procedure for future releases](../../releasing.md)

## Published source and artifacts

- Annotated `v0.12.1` on GitLab and GitHub peels to
  `84b4f4589abe78a3826c0855ba2c971eaa8b347e`.
- Tag pipeline [3268109820](https://gitlab.com/parlant-co/harness/-/pipelines/3268109820)
  passed all five test jobs (`test:elixir`, `test:hex`, `test:rust`, `test:code-mode`,
  `test:websites`), all three native bundle jobs (`linux-x86_64`, `linux-arm64`,
  `darwin-arm64`), `bundle:installer-archive`, and `release:publish`.
- [GitLab](https://gitlab.com/parlant-co/harness/-/releases/v0.12.1) and
  [GitHub](https://github.com/parlant/harness/releases/tag/v0.12.1) each published all
  12 assets; independent anonymous downloads matched byte-for-byte across both forges
  and passed `verify-release.sh` (unmodified `packaging/keys/release-signers`) and
  `check-release-artifacts.py --version 0.12.1 --commit 84b4f4589abe78a3826c0855ba2c971eaa8b347e`.
- `H-v0.12.1-darwin-arm64.dmg`, mounted `H.app`, and extracted `H-v0.12.1-darwin-arm64.app.zip`
  passed `codesign --verify --deep --strict`, `xcrun stapler validate`, and Gatekeeper
  (`accepted source=Notarized Developer ID`). App ZIP SHA-256:
  `2ec18a5917dc4b117c0eea1b4702aa61f872701ed7b3f699eb4b9318a61bfd97`.
- The live Sparkle feed (`https://github.com/parlant/harness/releases/latest/download/appcast.xml`)
  matched the tagged `appcast.xml`, and its Ed25519 signature verified against both the
  0.12.1 and prior signed 0.11.0 app keys.
- The isolated signed **0.11.0 → 0.12.1 shell-installer upgrade** preserved exact
  display-only history, retained the old release byte-identically, and stopped both VMs
  with exit 0. As in 0.11.0, this does **not** establish interactive Sparkle GUI
  relaunch, macOS TCC permission persistence, active/ambiguous-effect upgrades, or
  downgrade safety.
- The owner published [hiness 0.12.1](https://hex.pm/packages/hiness/0.12.1) and
  [HexDocs](https://hiness.hexdocs.pm/0.12.1/overview.html) at `2026-12-31T12:05:28Z`
  (`has_docs: true`, checksum
  `985c3c870eda466cd805993634bfbef75a9314b6a325818607c29b460f9be79f`). HexDocs overview
  was verified to target `0.12.1` with working `v0.12.1` source links, and a clean
  consumer resolved `{:harness, "== 0.12.1", hex: :hiness}` and booted `:harness`
  without listeners.
