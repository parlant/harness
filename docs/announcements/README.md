# Release notes and preparation records

For the latest completed release, see the [0.12.1 publication record](v0.12.1/README.md).
Native assets and Hex/HexDocs for `v0.12.1` (`84b4f45`) were published and verified on
December 31, 2026; `v0.12.0` (`e081408`) was superseded before website promotion to fix
OpenAI's 64-character `prompt_cache_key` limit. The [shared release ledger](../../websites/shared/data/releases.yml)
is the source for the public sites' version history and download links.

## Published releases and retained drafts

| Version | Notes and handoff | Status of these records |
| --- | --- | --- |
| 0.12.1 | [Notes](v0.12.1/release-notes.md) · [Publication record](v0.12.1/README.md) | Published December 31, 2026 (native, Hex/HexDocs, and both websites). |
| 0.12.0 | [Notes](v0.12.0/release-notes.md) · [Record](v0.12.0/README.md) | Published December 31, 2026 (native and Hex); superseded by 0.12.1 before website promotion. |
| 0.11.0 | [Notes](v0.11.0/release-notes.md) · [Publication summary](v0.11.0/README.md) | Completed publication; historical preparation and native-review records are linked separately. |
| 0.10.0 | [Notes](v0.10.0/release-notes.md) · [Handoff](v0.10.0/README.md) · [Verification](../../websites/shared/docs/v0.10.0-promotion-preparation.md) | Published December 25, 2026 (native) and December 26 (Hex); the handoff retains pre-tag evidence. |
| 0.9.0 | [Candidate notes](v0.9.0/release-notes.md) · [Preparation](v0.9.0/README.md) | Historical preparation; the ledger records publication on December 25, 2026. |
| 0.8.0 | [Candidate notes](v0.8.0/release-notes.md) · [Preparation](v0.8.0/README.md) | Historical preparation; the ledger records publication on December 23, 2026. |
| 0.7.2 | [Candidate notes](v0.7.2/release-notes.md) | Historical preparation; the ledger records publication on December 22, 2026. |
| 0.7.1 | [Candidate notes](v0.7.1/release-notes.md) | Did not publish; the macOS build failed and the pipeline was canceled. Superseded by 0.7.2. |
| 0.7.0 | [Candidate notes](v0.7.0/release-notes.md) | Historical preparation; the ledger records publication on December 21, 2026. |
| 0.6.0 | [Preparation and editorial package](v0.6.0/README.md) | Historical drafts; the ledger records release publication on December 1, 2026, not approval or publication of the article/social copy. |
| 0.3.0 | [Elixir Forum copy](elixir-forum-v0.3.0.md) | Historical announcement copy; release publication does not establish that the forum post was published. |

Versions without an announcement directory are still represented in the shared
ledger. A candidate file's “not published” or unchecked gates describe its
preparation stage, not the current release status. Preserve that evidence rather
than checking off tasks retroactively. Local `/private/tmp/...` log paths in these
records identify review-machine evidence; they are not files shipped in the repo.

## How to use this directory

- Use [the release procedure](../releasing.md) for a new release. Historical
  commands and approvals are not authorization to publish again.
- `release-notes.md` is human release copy; read its status notice before treating
  it as final. `appcast-notes.md` is input to the Sparkle generator **from the
  tagged tree**. Editing main or deploying a site does not rewrite a published
  appcast.
- Test counts and advisory results apply to the named revision, platform and
  date. Headless signing, enclosure verification and store-upgrade tests are not
  interactive GUI or permission-persistence tests.
- Article, LinkedIn and forum drafts require separate editorial approval. A
  published binary or Hex package does not establish that approval.
