# Rust Terminal UI (`ratatui` / `crossterm`) Architecture

Terminal UIs easily turn into 6,000-line `app.rs` monoliths when keyboard decoding, slash-command string parsing, background HTTP/SSE I/O, layout geometry mutation, and ANSI/Ratatui rendering all live on a single `Ui` struct.

Following Ratatui's **Elm Architecture (TEA)** and **Component** patterns keeps the TUI responsive, testable without a real TTY, and easy to navigate.

---

## 1. Separate Model, Command Parsing, Effect Execution, and View Rendering

Keep four responsibilities in distinct modules with narrow interfaces:

1. **Pure Command / Input Parsing** (`slash.rs`, `keys.rs`):
   - Parse `/fork`, `/compact`, `/model`, etc. into a typed `enum SlashCommand` via `fn parse_slash_command(input: &str) -> Result<SlashCommand, CommandParseError>`.
   - Unit-test all command syntax and flag edge cases without constructing `Ui` or a `Screen`.
2. **State Update / Reducer** (`app.rs` / per-mode modules):
   - Given `(Model, Event | Reply) -> Vec<Effect>`, update in-memory state deterministically.
3. **Background Effect Execution** (`actions/` split by domain: `sessions.rs`, `commands.rs`, `auth.rs`, `files.rs`):
   - Perform HTTP/UDS calls via `Client` and return **typed** `Result<Reply, ActionError>` — never pre-formatted UI menu labels when the UI needs structured metadata.
4. **Pure Rendering** (`screen/` split into `terminal_guard.rs`, `regular.rs`, `fullscreen.rs`, `wrap.rs`):
   - Render `&AppView` into a Ratatui `Frame` or scrollback buffer without querying OS syscalls directly or mutating model state mid-draw.

### Bad

```rust
// Inside Ui::draw(&mut self, screen: &mut Screen) — mutates model state AND calls OS TTY syscalls!
fn draw(&mut self, screen: &mut Screen) -> io::Result<()> {
    let (cols, rows) = crossterm::terminal::size()?; // Bypasses Screen abstraction!
    self.draft.editor.set_width(cols as usize);
    if let Some(tree) = &mut self.tree {
        tree.selector.set_max_visible((rows as usize).saturating_sub(6));
    }
    screen.render(/* ... */)
}
```

### Good

```rust
// Handle viewport resize as an explicit update step before rendering:
fn on_resize(&mut self, size: ViewportSize) {
    self.draft.editor.set_width(size.cols);
    if let Overlay::Tree(tree) = &mut self.overlay {
        tree.set_viewport_rows(size.rows);
    }
}

// Rendering reads state without hidden mutations or direct crossterm syscalls:
fn render(&self, frame: &mut ratatui::Frame<'_>) {
    // Pure layout + widget composition from &self
}
```

---

## 2. RAII Terminal Lifecycle & External Subprocess Hand-off

A crash, panic, or early `?` return must never leave the user's terminal stuck in raw mode, alternate screen, or bracketed paste.

- Encapsulate raw mode, mouse/paste flags, and alternate screen inside an RAII guard (`TerminalModeGuard`) whose `Drop` restores terminal modes best-effort.
- When suspending the TUI to launch an external interactive editor (`$EDITOR`) or re-executing `hi`, restore terminal state cleanly before spawning and re-acquire via a single transition method rather than scattering raw ANSI escape writes across action handlers.

---

## 3. Split large module files along clean vertical responsibilities

When a file in `clients/tui/src/hi/` crosses ~1,000–1,500 lines of production code, split along natural subsystem seams:
- `screen/` → `guard.rs` (RAII terminal setup/teardown), `wrap.rs` (grapheme width & line wrapping), `regular.rs` (inline scrollback renderer), `fullscreen.rs` (Ratatui alternate-screen renderer).
- `actions/` → `sessions.rs`, `commands.rs`, `accounts.rs`, `files.rs`.
- Keep unit tests focused on pure reducers, parsers, and Ratatui `TestBackend` frame snapshots.

---

## References

- Ratatui Official Documentation — [The Elm Architecture (TEA)](https://ratatui.rs/concepts/application-patterns/the-elm-architecture/) & [Component Architecture](https://ratatui.rs/concepts/application-patterns/component-architecture/)
- Alex Kladov (`matklad`) — [Large Rust Workspaces](https://matklad.github.io/2021/08/22/large-rust-workspaces.html)
