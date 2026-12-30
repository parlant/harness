# Import pi session archives

Published 0.11.0 bundles include `hi-import`; a client-only Cargo install does not. To build and install the complete bundle from a checkout, use `mix h.local` (see [management](management.md)). With the H daemon running:

```sh
hi import --harness pi
hi import --harness pi --directory /path/to/pi/sessions
```

The first form scans `~/.pi/agent/sessions` recursively. Use `--data-dir` or
`H_DATA_DIR` to select a different local daemon, e.g.
`hi import --harness pi --data-dir /path/to/disposable-store`. Importer options
follow `import`; it does not support `--daemon-url`. The importer uses its owner
token and Unix socket, never writes directly to the daemon store, and never
modifies pi files. The bundle installs the standalone `hi-import` binary
alongside `hi`. `hi <name>` looks up executable `hi-<name>` commands on absolute
`PATH` entries after checking built-in commands. Use `hi -- <prompt>` for a
literal prompt that starts with an extension name.

H uses the pi session header ID, not the filename, as the source identity.
Supported headerless exports use their first entry's ID and timestamp. They
and legacy version-1 logs without a workspace appear under `/`; newer headers
require an absolute workspace path.
On repeat runs it skips unchanged files (same modification time and size),
imports missing sessions, and replaces the archived snapshot for newer versions
without creating a second H session. Older revisions are ignored. Deleting a
pi file does not remove its archive. Each session is published only after a
complete upload. Failures are reported per file; rerun to catch up after fixing
malformed files or after pi finishes writing. If you intentionally edit or
restore a file while preserving its modification time, give it a newer mtime.

Find archives in **All** in the web or terminal inbox, not in the attention
queue. Open any retained branch, even if its original directory is gone.
Archives are read-only: no tools or model calls run and `hi -c` skips them.
Reopen an archive to load a newly imported version. Attachments contained in
pi logs are imported with the transcripts; paths pointing to separate files
are not followed. Source versions 1–3 and the supported headerless form are
accepted. Source records are bounded to 128 MiB per line; larger lines fail the file import.
Converted records exceeding 15 MiB are retained as chained, numbered JSON
fragments rather than one oversized transcript entry. This is not a hard
byte ceiling on a whole multi-entry page. Only import logs into a
store whose owner you trust: transcripts can contain private prompts, tool
output, and attachments. No pi account or credential stores are read.
Opaque extension state and deferred provider handles are not imported.

## Continue a pi conversation in H

Open the archive and select a retained conversation with `/branches` or the web
branch selector. In `hi`, run `/cwd /absolute/existing/workspace` to fork that
conversation into a native H session; in the web client, use its workspace fork
action. This does not unarchive or modify the imported source.
The archive retains all imported branches; the new session copies the selected
conversation's visible history, not every branch. When building a provider
request, H gives oversized or nonportable historical tool IDs bounded aliases
and uses the same alias for the call and its result. Pi bookkeeping, prior
system instructions, and failed assistant turns stay visible in history but
are not sent as live context. Pi custom messages and branch summaries are
included as historical user context, not as system instructions. Missing
results get an interruption marker. Unpaired outputs and numbered fragments
of oversized records stay in the transcript. None of this reruns historical
tools or restores old provider state.

These context compatibility rules also apply to existing native forks of pi
archives; upgrading does not require re-importing them. Use **Continue** or
`/continue` in the native fork to resume a paused turn, not in the read-only
archive. Model context limits and attachment support still depend on the selected model.

Implementation evidence: [import CLI](../../clients/import/src/main.rs), [pi parser and tests](../../clients/import/src/pi.rs), [archive/fork integration tests](../../test/h/archive_test.exs), and [context projection tests](../../test/h/context_test.exs).
