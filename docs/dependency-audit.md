# Dependency audit records

These are dated audit snapshots, not a claim that the current tree or published
artifacts are free of vulnerabilities. No advisory scan was rerun for this
documentation audit at `4cebf8a`.

## Later release evidence

- **0.7.2:** [release preparation](announcements/v0.7.2/release-notes.md) records
  Plug 1.21.0 for EEF-CVE-2026-155471, including the extension locks missed by
  the failed 0.7.1 build.
- **0.11.0:** [release notes](announcements/v0.11.0/release-notes.md) record Mint
  1.12.2 for CVE-2026-155482. Tracked consuming Mix locks at the audited revision
  select Mint 1.12.2 and Plug 1.21.0, not the earlier Mint snapshot below.
- **December 29 native review:** the new `native/code_mode/Cargo.lock` brings the
  tracked lockfile count to **17**. The [native review](announcements/v0.11.0/native-review.md)
  records the runner's serde_json 1.0.157 patch and zero OSV version matches for
  its 109 registry entries, plus separate checks of the two Rust clients. This
  is not a rerun of the December 21 audit across every ecosystem. The review
  explicitly retains unresolved QuickJS records and toolchain/resource limits;
  do not call the complete native stack advisory-clean.
- [Notice packaging review](../native/code_mode/notices/README.md) and
  [final publication verification](../websites/shared/docs/v0.11.0-promotion-preparation.md)
  cover different obligations: license notices and actual distributed artifacts,
  respectively. Neither substitutes for an advisory or security audit.

## December 21, 2026 audit (historical)

The following record is preserved from commit `6bf97a2`. Version, “latest”,
lockfile-count and test claims apply to that audit date and source revision.

This audit covered all 16 then-tracked dependency lockfiles. It compared the original and updated resolutions against the advisory sources below. No advisory was suppressed.

| Scope | Baseline findings and remediation | Final result |
| --- | --- | --- |
| Hex: root, web, installer, four extensions, extension template (8 lockfiles) | 15 distinct advisories across Mint, HPAX, Decimal, Phoenix and LiveView, including critical Mint CVE-2026-144982. Updated to Mint 1.12.1, HPAX 1.1.1, Decimal 3.2.1, Phoenix 1.8.19 and LiveView 1.2.18. The installer lockfile had no findings. | `mix hex.audit --check-unused-ignores` reported no advisories or retirements in any project. |
| npm: web assets, analytics assets, both websites (4 lockfiles) | Monaco pinned an affected DOMPurify (GHSA-qm7q-q8h9-jg8q, GHSA-hrxw-jjj6-2g2j). The sites had affected `postcss-selector-parser` (GHSA-rj75-hqrm-r3gf) and `source-map-js` (GHSA-68fv-2mgg-jv7q). Updated `source-map-js` to 1.2.4 and used scoped overrides for the other two fixes. The analytics lockfile had no findings. | `npm audit` reported zero vulnerabilities in all four projects. |
| RustSec: `clients/tui` and `clients/import` (2 lockfiles) | Both had three `serde_json` advisories (RUSTSEC-2026-0649, -0650, -0659) and three yanked Serde packages. Updated `serde_json` to 1.0.157 and Serde to 1.0.230. | `cargo-audit` 0.23.0 reported no vulnerabilities or warnings against RustSec snapshot `6fe4086e32f60eab01f048dee05c271c9b681994`. The Scandir 0.2.0 Hex package's upstream Cargo lockfile also passed. |
| RubySec: hiness.app and hiness.dev (2 lockfiles) | Both had 20 Addressable advisories and one JSON advisory (CVE-2026-71847). Updated to Addressable 2.10.0 and JSON 2.21.2. Kept `jekyll-llms-txt` at its existing Git revision. | `bundle-audit` 0.9.3 reported no known vulnerabilities in either lockfile against RubySec snapshot `1c4abdbbd7dca3d0e4b1dbd90cd8ff0837d47502`. |

### Compatibility and update limits

- Hex listed ReqLLM **1.33.0** and LLMDB **2026.12.3** as the latest stable releases. Both are locked in all seven projects that consume them. Named Chat Completions providers now use LLMDB's public provider list for collision checks and define their own USD pricing components. H still disables ReqLLM transport retries (`max_retries: 0`).
- LLMDB now supplies the stock Gemini Neon metadata. H applies the catalog's synchronous output caps for Google and Vertex and supplies the missing 65,536-token cap for Neon. The curated model lists and defaults are unchanged; new catalog models such as Gemini Helium and GPT-6.3 Astra resolve by explicit ID.
- The npm resolutions retained the 30-day release-age policy for normal updates. The web resolver needed a package-scoped exception for the already-pinned Monaco 0.58.0 graph and for DOMPurify 3.5.0, the first version that clears both advisories. Neither website's `.npmrc` changed. Remove the `dompurify` and `postcss-selector-parser` overrides once Monaco and `@tailwindcss/typography` respectively pin patched dependencies. Newer Vega and Vega Interpreter releases were still within the waiting window; the existing direct pins were kept. The analytics build still rejects dynamic code generation: the CSP transform now targets the file exported by `d3-dsv` 3.0.2.
- Advisory scans cover the locked package graphs, not unpublished vulnerabilities, OS/toolchain packages, or a source audit of the Git-pinned Jekyll plugin. Clean builds of upstream `msgpax` 2.4.0, the latest release and an LLMDB dependency, emit Elixir 1.20 warnings; H's projects passed `mix compile --warnings-as-errors`.

### Verification

- Elixir 1.20.5 / OTP 29: checked lock consistency in applicable Mix environments, formatting and compilation; 687 root tests passed (the live-provider test stayed excluded), 189 web tests passed including the native client integration, and the installer, four extensions and example suites passed. An earlier concurrent run hit a worker-exit timing assertion in `H.ToolCrashRecoveryTest`; the focused rerun and subsequent full run passed. Root and installer docs built with warnings as errors.
- Both Rust suites passed with `cargo test --locked`. The Monaco/Tailwind build, web JavaScript tests and the analytics supply-chain/CSP gates passed. Both sites passed `make verify` and `make verify-prod` on Ruby 3.3 and Node 22.
- Tests ran on Apple Silicon with disposable storage, fake providers and local fixtures. No live model calls, Linux runtime verification, release build, or publication was performed. No H release tags were fetched or pushed; Bundler resolved the existing third-party Jekyll plugin pin without changing it.
