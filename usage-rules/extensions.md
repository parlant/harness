# Extension, Tool & Provider Rules for `:harness`

- Declare `H.Tool` `effect_safety/0` conservatively: only deterministic read-only operations (`read`, `search_history`) are `:safe` for automatic crash replay; anything mutating files, networks, or shells is `:unsafe`.
- Route all workspace path resolution, file reads/writes, and command execution through `H.ExecutionEnv` (`H.ExecutionEnv.resolve_path/2`, `H.ExecutionEnv.read_file_bytes/3`, `H.ExecutionEnv.exec/3`) and acquire `H.WorkspaceLease` for mutating operations on the canonical target `cwd`.
- Keep `H.Extension`, `H.Extension.Observer`, and `H.Extension.StatusProjection` callbacks fast, total, and free of secret leakage. Never mutate session storage directly from an observer.
- Resolve provider credentials just before dispatch via `H.Accounts` / `H.Credentials`; never persist resolved tokens in task checkpoints, entries, or `H.Catalog` summaries.
