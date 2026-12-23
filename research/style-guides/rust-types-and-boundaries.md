# Rust Types, Domain Modeling & Validated Boundaries

Rust's strongest readability asset is its type system: when valid states, protocol replies, and failure modes are encoded directly in `enum`s and `struct`s, the compiler eliminates defensive runtime checks and string sniffing across the codebase.

---

## 1. Make invalid states unrepresentable: replace sibling `Option<T>` / `bool` fields with `enum`s

When a struct accumulates mutually exclusive `Option<T>` fields or boolean flags (e.g. an app that is *either* in Inbox mode *or* viewing a Session, and displaying *at most one* modal overlay), every event handler has to repeat a fragile `if/else if` precedence ladder, fabricate placeholder values (`sid: String::new()`), and manually clear 8 fields on navigation.

Encode mutually exclusive modes and modal overlays as algebraic data types (`enum`).

### Bad

```rust
struct Ui {
    target: Target, // fabricated with sid: "" when in inbox mode!
    inbox: Option<InboxMode>,
    picker: Option<PickerState>,
    tree: Option<TreeState>,
    login: Option<Login>,
    secret: Option<SecretInput>,
    entered_from_inbox: bool,
}
```

### Good

```rust
enum ScreenMode {
    Inbox(InboxMode),
    Session(Box<SessionScreen>),
}

enum Overlay {
    None,
    Secret(SecretInput),
    Login(Login),
    Tree(TreeState),
    Picker(PickerState),
}
```

Now `SessionScreen` always owns a valid `Target`, switching sessions drops the old `Overlay` automatically, and `match &mut session.overlay` forces exhaustive handling whenever a new modal is added.

---

## 2. Never round-trip domain dispatch or errors through human display strings

Converting typed `ClientError`s or menu kinds into `String` inside an action layer — only to match on display titles or `err.contains("cwd_missing")` in the UI layer — creates silent bugs whenever user-facing copy changes.

Keep domain enums and typed error variants all the way to the UI presentation boundary; format strings only when rendering for the user.

### Bad

```rust
// In actions.rs:
pub fn execute(effect: Effect) -> Result<Reply, String> {
    // ...
    Ok(Reply::Menu("Log out Codex account".to_string(), choices))
}

// In app.rs:
let kind = match title.as_str() {
    "models" => PickerKind::Models,
    "Log out Codex account" => PickerKind::LogoutSources,
    _ => PickerKind::Info, // Copy edit silently breaks interactive picker!
};
let is_cwd_missing = err_str.contains("cwd_missing");
```

### Good

```rust
pub enum MenuPayload {
    Models(Vec<MenuItem>),
    LoginSources(Vec<MenuItem>),
    LogoutSources(Vec<MenuItem>),
    Info { title: String, lines: Vec<String> },
}

pub enum ActionError {
    CwdMissing,
    AmbiguousSubmit(ClientError),
    Client(ClientError),
    Validation(String),
}
```

---

## 3. Parse, don't validate (and avoid magic return indices)

When reading external JSON, CLI flags, or JSONL headers, parse them once into a typed struct or enum rather than validating a `serde_json::Value` and calling `.unwrap()` on `value["id"].as_str()` later. Similarly, return descriptive enums rather than magic integer codes (`0..5`).

### Bad

```rust
pub struct Session<R> {
    header: serde_json::Value,
    lines: Lines<R>,
}

impl<R> Session<R> {
    pub fn id(&self) -> &str {
        self.header["id"].as_str().unwrap() // Relies on remembering open() checked it
    }
}

// Caller indexes counts[0..5] using a magic usize return value:
fn import(path: &Path) -> Result<usize, Box<dyn Error>> { Ok(2) }
```

### Good

```rust
#[derive(Debug, Deserialize)]
pub struct SessionHeader {
    pub id: String,
    pub cwd: String,
    pub timestamp: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImportOutcome {
    Created,
    Updated,
    Unchanged,
    Stale,
}
```

---

## References

- Official Rust API Guidelines — [Type Safety (`C-NEWTYPE`, `C-CUSTOM-TYPE`)](https://rust-lang.github.io/api-guidelines/type-safety.html)
- Microsoft Type-Driven Correctness in Rust — [Ch. 7: Validated Boundaries — Parse, Don't Validate](https://microsoft.github.io/RustTraining/type-driven-correctness-book/ch07-validated-boundaries-parse-dont-validate.html)
- Google Comprehensive Rust — [Typestate & Enum State Machines](https://google.github.io/comprehensive-rust/idiomatic/leveraging-the-type-system/typestate-pattern.html)
