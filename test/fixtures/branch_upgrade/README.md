# Branch catalog upgrade fixtures

These small synthetic stores were written by the tagged release code, not by
current storage helpers. The upgrade tests boot the current daemon against a
copy. They change only the catalog's workspace path to point at a disposable
directory; the session log and snapshot are used byte-for-byte.

| Fixture | Writer commit | What it covers |
| --- | --- | --- |
| `v0.5.3` | `e08b59dfa4c0aa725a39a35828a35f131210e267` | A native archived session. Its fork was created before snapshot rotation; its newest entry is in the WAL after the snapshot. |
| `v0.6.0` | `b51bdbbd117693c0b9428f2a0cd01bf3a89900ad` | An unloaded, unarchived fork stored only in the WAL. The fork contains a terminal fake-provider failure, dismissed in the old session-wide catalog. |

To regenerate, run `scripts/ci/generate_branch_upgrade_fixture.exs` from a
separate worktree checked out at the corresponding tag, for example:

```sh
MIX_BUILD_PATH=/private/tmp/h-fixture-v060 mix run --no-start \
  /absolute/path/to/current/scripts/ci/generate_branch_upgrade_fixture.exs \
  v0.6.0 /private/tmp/h-fixture-store-v060 /private/tmp/h-fixture-work-v060
```

Use a new store path and an existing empty workspace. Copy only
`catalog/sessions.json` and `sessions/legacy-fork/` from the generated store.
Leave behind daemon metadata, auth tokens, and any other runtime files.
