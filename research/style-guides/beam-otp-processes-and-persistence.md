# BEAM / OTP Processes, Mailboxes & Durable Effects

On the BEAM, processes are runtime tools for **concurrency, state ownership, and fault isolation** — not code-organization units like classes. Combining heavy business logic, blocking I/O, and large closure captures inside a `GenServer` creates serialization bottlenecks, memory spikes, and subtle replay bugs on crash recovery.

---

## 1. Functional core, thin OTP shell

Keep state transitions, command validation, triage projections, and wire formatting in **pure functions** that take immutable data and return `{updated_state, writes, effects}`. Keep `GenServer` callbacks (`init/1`, `handle_call/3`, `handle_info/2`, `terminate/2`) as thin orchestrators that:
1. Run pure staging transitions,
2. Commit durable state atomically, and
3. Dispatch external side effects after the commit succeeds.

Pure transitions can then be tested directly in fast `--no-start` unit tests without spawning processes or sleeping.

### Bad

```elixir
# Inside GenServer handle_call: mixes validation, filesystem stat syscalls,
# full-file JSON fsync, and PubSub serialization while blocking every caller.
def handle_call({:report_runtime, sid, patch}, _from, state) do
  updated = Map.merge(state.entries[sid], patch)
  File.write!(state.json_path, Jason.encode!(state.entries))
  cwd_ok? = File.dir?(updated.cwd)
  Phoenix.PubSub.broadcast(state.pubsub, "catalog", {:upserted, Map.put(updated, :cwd_exists, cwd_ok?)})
  {:reply, :ok, put_in(state.entries[sid], updated)}
end
```

### Good

```elixir
# Pure transition module decides whether anything actually changed:
case Catalog.Triage.apply_runtime_patch(entry, patch) do
  :unchanged ->
    {:reply, :ok, state}

  {:changed, updated_entry, persist_needed?} ->
    :ets.insert(state.table, {sid, updated_entry})
    state = if persist_needed?, do: Catalog.Store.persist!(state), else: state
    Catalog.Broadcaster.notify_upsert(state.pubsub, updated_entry)
    {:reply, :ok, state}
end
```

---

## 2. Spawn supervised workers with explicit MFA or minimal payloads — never capture `state`

In BEAM, spawning a process (`Task.Supervisor.start_child/2`, `Task.async/1`, `spawn_link/1`) **deep-copies every variable referenced inside the anonymous function** onto the new process's heap. If a 50-line inline closure references even `state.session_id`, the compiler captures the entire `state` map (every cached document, entry, and buffer in the session!).

Prefer the explicit `{Module, :function, [args]}` (MFA) form of `Task.Supervisor.start_child/4` (or build a small `%WorkerSpec{}` struct in a separate helper function that does not receive `state`). MFA also produces clearer OTP crash reports and SASL/Logger metadata.

### Bad

```elixir
{:ok, worker_pid} =
  Task.Supervisor.start_child(state.task_sup, fn ->
    # Captures ALL of `state` onto the worker's heap because `state.session_id`
    # and `state.provider_mod` are accessed inside the closure!
    result = state.provider_mod.stream(request, state.provider_config)
    send(server_pid, {:generation_result, state.session_id, task_id, attempt_id, result})
  end)
```

### Good

```elixir
spec = %{
  server_pid: self(),
  incarnation: state.incarnation,
  task_id: task_id,
  attempt_id: attempt_id,
  provider_mod: state.provider_mod,
  provider_config: config,
  request: request
}

{:ok, worker_pid} =
  Task.Supervisor.start_child(state.task_sup, __MODULE__, :run_generation_worker, [spec])
```

---

## 3. Supervision is not persistence — persist intent before effects, fence worker replies

An OTP supervisor restarts crashed processes to restore a known good runtime topology; it **cannot** tell you whether an interrupted HTTP `POST` or `bash` command already mutated the outside world.

- **Commit intent first:** Mint `attempt_id`, persist the `running` task record (with replay policy: `:safe` vs `:unsafe`) to storage, and **only then** spawn the effect worker.
- **Fence every worker message:** Tag worker messages with `{incarnation, task_id, attempt_id}` so late replies or `:DOWN` messages from a cancelled or previous attempt are ignored deterministically.
- **Keep retries in domain state, not transport loops:** Persist `sleeping` tasks with `wake_at` deadlines and arm a coordinator timer (`max_retries: 0` at the HTTP client layer) so backoff survives inspection, cancellation, andplanned drain.

---

## 4. Encapsulate process interfaces & respect backpressure

- **No scattered `GenServer.call`s:** Callers outside a module should never know whether `H.Daemon.Boot` or `H.Catalog` is a `GenServer`, an ETS table, or an `:atomics` ref. Expose client functions on the owning module (`H.Daemon.Boot.options/0`) and keep message formats private.
- **Prefer `call` with bounded timeouts over `cast`:** Unbounded `cast`/`send` under load causes mailbox bloat (Little's Law) and OOM kills. Reserve `send`/`cast` for fenced internal worker completion messages and asynchronous notifications where concurrency is already bounded by admission limits.
- **Never `rescue _` across internal OTP calls:** Let unexpected invariant bugs crash the isolated session/worker under its supervisor; reserve `try/catch` or tagged `{:error, _}` translation for true external boundaries (sockets, filesystems, untrusted user extensions, or racing idle-unload teardown).

---

## 5. Deterministic OTP tests without `Process.sleep/1`

- Start only the processes under test via `start_supervised!/1` (`mix test --no-start`).
- Never synchronize tests with `Process.sleep/1`:
  - To wait for process exit: `ref = Process.monitor(pid)` + `assert_receive {:DOWN, ^ref, :process, ^pid, reason}`.
  - To flush prior asynchronous messages on a `GenServer`: `_ = :sys.get_state(server)`.

---

## References

- Saša Jurić — [To spawn, or not to spawn?](https://www.theerlangelist.com/article/spawn_or_not)
- Fred Hebert — [It's About the Guarantees](https://ferd.ca/it-s-about-the-guarantees.html), [The Zen of Erlang](https://ferd.ca/the-zen-of-erlang.html), [Handling Overload](https://ferd.ca/handling-overload.html), & [Stuff Goes Bad: Erlang in Anger](https://erlang-in-anger.com/)
- Elixir Official Documentation — [Process-related anti-patterns](https://hexdocs.pm/elixir/process-anti-patterns.html) (*Code organization by process*, *Scattered process interfaces*, *Sending unnecessary data*, *Unsupervised processes*)
