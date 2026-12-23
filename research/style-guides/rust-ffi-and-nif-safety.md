# Rust FFI & BEAM NIF Safety

In `H`, Rust interacts with OS syscalls (`poll`, `kill`, `opendir`/`readdir`/`closedir`) and runs inside the BEAM VM via Rustler NIFs (`scandir`). A single UB bug, ABI width mismatch, blocking syscall on a normal BEAM scheduler, or `panic = "abort"` across an FFI boundary can corrupt memory or crash the entire Erlang VM.

---

## 1. Never hand-write `extern "C"` prototypes when `libc` provides platform-verified types

C typedefs like `nfds_t`, `mode_t`, `off_t`, and `errno` constants (`ELOOP`, `EAGAIN`) vary subtly between macOS (Darwin/arm64) and Linux (`glibc`/`musl`). Hand-declaring `fn poll(fds: *mut PollFd, nfds: u64, ...)` silently mismatches macOS's `typedef unsigned int nfds_t` (`u32`) and relies on register ABI luck.

Always use the `libc` crate's structs, typedefs, constants, and function declarations, and precede every `unsafe` block with an explicit `// SAFETY:` comment stating why the pointer, lifetime, and aliasing invariants hold.

### Bad

```rust
#[repr(C)]
struct PollFd { fd: i32, events: i16, revents: i16 }

unsafe extern "C" {
    fn poll(fds: *mut PollFd, nfds: u64, timeout: i32) -> i32; // Wrong nfds_t on macOS!
}

let rc = unsafe { poll(&mut pfd, 1, 0) };
let eloop = if cfg!(target_os = "macos") { 62 } else { 40 };
```

### Good

```rust
let mut pfd = libc::pollfd {
    fd,
    events: libc::POLLIN,
    revents: 0,
};

// SAFETY: `pfd` is a valid, initialized stack allocation of 1 `libc::pollfd`
// that outlives the synchronous `poll` call (`timeout = 0`).
let rc = unsafe { libc::poll(&mut pfd, 1 as libc::nfds_t, 0) };
let is_eloop = err.raw_os_error() == Some(libc::ELOOP);
```

---

## 2. Avoid forming Rust references (`&T`) to variable-length or unaligned C structs

C structs with flexible/variable-length trailing arrays (such as `libc::dirent` and `d_name`) can invoke undefined behavior in Rust if dereferenced into a full `&libc::dirent` reference whose static size exceeds the OS's actual directory record buffer.

Read fields via raw pointer projections (`std::ptr::addr_of!((*entry).field)`).

### Bad

```rust
let entry_ref = unsafe { &*entry }; // UB hazard if dirent record is smaller than sizeof::<libc::dirent>()!
let d_type = entry_ref.d_type;
```

### Good

```rust
// SAFETY: `entry` is non-null and valid until the next `readdir` or `closedir` on this `DIR*`.
// We project fields via `addr_of!` without creating a reference to the variable-length `dirent`.
let d_type = unsafe { std::ptr::addr_of!((*entry).d_type).read() };
let name_ptr = unsafe { std::ptr::addr_of!((*entry).d_name).cast::<libc::c_char>() };
```

---

## 3. BEAM / Rustler NIF invariants (exemplified by `scandir`)

Every Rustler NIF running inside the `:harness` BEAM VM must uphold four hard guarantees:

1. **Schedule blocking or filesystem work on dirty schedulers:**
   - Normal BEAM schedulers expect NIF calls to finish in **< 1 millisecond**. Any filesystem syscall (`opendir`, `readdir`, `closedir`, `stat`) **must** use `#[rustler::nif(schedule = "DirtyIo")]` (or `"DirtyCpu"` for CPU-bound native work).
2. **Never block, lock, or do I/O inside `Drop` of a `ResourceArc<T>`:**
   - BEAM can run resource destructors on normal scheduler/GC threads when the last Erlang reference is garbage-collected. Blocking on a `Mutex` or calling `closedir` on a slow mount inside `Drop` stalls the BEAM scheduler!
   - As `scandir` demonstrates: store abandoned raw handles into a bounded lock-free atomic slot (`AtomicPtr::store(..., Ordering::Release)`) in `Drop`, and reap them asynchronously on a `DirtyIo` NIF call.
3. **Never set `panic = "abort"` on a NIF crate:**
   - Rustler catches Rust panics at the NIF boundary via `std::panic::catch_unwind` and converts them into Erlang exceptions. `panic = "abort"` kills the entire BEAM VM. (Still write panic-free NIF code — no `.unwrap()` on external inputs!)
4. **Enforce hard resource & batch caps:**
   - Cap concurrent native handles and per-call batch sizes (`MAX_BATCH = 128`) so dirty schedulers stay responsive and Elixir retains control over deadlines, filtering, and cancellation.

---

## References

- Erlang/OTP `erts` Manual — [`erl_nif` (Dirty Schedulers, Lengthy Work & Resource Destructors)](https://www.erlang.org/doc/apps/erts/erl_nif.html)
- Rustler Documentation — [`#[rustler::nif]` Scheduling Attributes](https://docs.rs/rustler/latest/rustler/attr.nif.html)
- Leandro Pereira — [Rust in Elixir: A Survival Guide](https://leandro.io/posts/rust-in-elixir-survival-guide/)
