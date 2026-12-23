# Rust Control Flow, Ownership & Pragmatic Lints

Readable Rust works *with* ownership and pattern matching rather than fighting the borrow checker via reflexive `.clone()` calls or burying control flow inside 500-line `match` arms.

---

## 1. Push `if`s up and `for`s down

Following Alex Kladov (`matklad`):
- **Push `if`s up:** Centralize top-level branching at the caller using `match` or `let ... else { return; }`, then pass concrete, non-optional references down into focused helpers (e.g. `handle_picker_key(&mut PickerState, KeyEvent)` instead of passing `&mut Ui` and re-checking `if let Some(picker) = &mut self.picker` inside three sub-methods).
- **Push `for`s down:** Operate on slices/batches (`&[Entry]`) rather than calling single-item helpers inside outer loops when batching simplifies invariants and allocations.

### Bad

```rust
fn handle_tree_fold(&mut self) {
    if let Some(tree) = &mut self.tree {
        if let Some(node) = tree.selected() {
            // ...
        }
    }
}
```

### Good

```rust
// Caller branches once on Overlay::Tree(tree); methods live directly on TreeState:
impl TreeState {
    pub fn toggle_selected_fold(&mut self) {
        let Some(node_id) = self.selected_id() else { return };
        self.toggle_fold(node_id);
    }
}
```

---

## 2. Use `Option::take` / `mem::take` instead of per-event `.clone()` to appease the borrow checker

Cloning multiple `Option<Payload>` fields on every keypress just so `self` can be mutated later when an overlay closes wastes allocations and obscures ownership transfer. Leave state borrowed while staying in the modal, and transfer ownership with `.take()` only on terminal transitions (`Pick` / `Cancel`).

### Bad

```rust
fn pick_key(&mut self, key: KeyEvent) {
    let Some(state) = self.picker.as_mut() else { return };
    let choice = state.picker.key(key);
    // Clones 3 payloads on EVERY arrow-key movement!
    let scope = state.scope.clone();
    let wait = state.workspace_wait.clone();
    let tree_sel = state.tree_selection.clone();

    match choice {
        Choice::Stay => {}
        Choice::Cancel => { self.picker = None; }
        Choice::Pick(id) => {
            self.picker = None;
            self.finish_pick(id, scope, wait, tree_sel);
        }
    }
}
```

### Good

```rust
fn pick_key(&mut self, key: KeyEvent) {
    let Some(state) = self.picker.as_mut() else { return };
    let choice = state.picker.key(key);
    if matches!(choice, Choice::Stay) {
        return;
    }

    // Move ownership out only when the picker actually closes — zero clones:
    let Some(finished) = self.picker.take() else { return };
    if let Choice::Pick(id) = choice {
        self.finish_pick(id, finished);
    }
}
```

Similarly, accept `&str` and `&[T]` in function signatures instead of `&String` or `&Vec<T>`, and compare borrowed tuples `(&self.target.sid, &self.target.cid) == (&scope.sid, &scope.cid)` rather than cloning `String`s just for equality checks.

---

## 3. Concrete types over speculative traits ("Concrete Abstraction")

Do not introduce a `trait` when there is only one concrete implementation in production and tests can construct a fake server or pure value directly. Inherent methods on concrete types compile faster, jump-to-definition cleanly, and avoid dynamic dispatch ceremony. Introduce a trait only when code genuinely needs to be generic over `T: Trait`.

---

## 4. Configure `[lints]` in `Cargo.toml` to enforce baseline hygiene

Declare crate lints explicitly in `Cargo.toml` so `cargo clippy --all-targets` catches regressions before human review:

```toml
[lints.rust]
unsafe_op_in_unsafe_fn = "warn"

[lints.clippy]
all = { level = "warn", priority = -1 }
undocumented_unsafe_blocks = "warn"
struct_excessive_bools = "warn"
too_many_lines = "warn"
```

Avoid silencing `#[allow(clippy::too_many_arguments)]` on growing functions — group related parameters into a named context struct instead.

---

## References

- Alex Kladov (`matklad`) — [Push Ifs Up And Fors Down](https://matklad.github.io/2023/11/15/push-ifs-up-and-fors-down.html) & [Code Smell: Concrete Abstraction](https://matklad.github.io/2020/08/15/concrete-abstraction.html)
- Unofficial Rust Design Patterns — [Borrowing & `mem::take` Idioms](https://rust-unofficial.github.io/patterns/idioms/mem_replace.html) & [Clone to Satisfy the Borrow Checker (Anti-Pattern)](https://rust-unofficial.github.io/patterns/anti_patterns/borrow_clone.html)
- Rust Clippy Documentation — [Configuring Lints in `Cargo.toml`](https://doc.rust-lang.org/cargo/reference/manifest.html#the-lints-section)
