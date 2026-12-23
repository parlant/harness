# Phoenix LiveView Readability & Change-Tracking Hygiene

Phoenix LiveView makes real-time UIs concise, but only when server domain state, ephemeral UI state, and HEEx change tracking stay cleanly separated. When a single LiveView module accumulates 60+ flat assigns, 3,000 lines of mixed slash-command/modal/stream handlers, and `<% var = helper(assigns) %>` blocks in its `.heex` template, both human readability and LiveView diff efficiency degrade sharply.

---

## 1. Never break HEEx change tracking with top-level `<% x = ... %>` or `helper(assigns)`

LiveView tracks which `@assign` keys each dynamic expression depends on so it only re-evaluates and sends diffs for expressions whose inputs actually changed. Two patterns **disable change tracking** and force re-evaluation on every incoming stream delta:
1. Defining local variables inside HEEx templates (`<% profile = ... %>`) and referencing `profile` across the template.
2. Passing the raw `assigns` map into helper functions (`<%= running_context_markdown(assigns) %>`).

Compute derived view properties via `assign/3` when the underlying assigns change, and build reusable markup with declarative `Phoenix.Component` function components (`attr` / `slot`).

### Bad

```heex
<% context_md = running_context_markdown(assigns) %>
<% show_context? = show_running_context?(assigns) %>
<% sidebar_ctx = sidebar_context(assigns) %>

<div :if={context_md && show_context?}>
  <%= render_markdown(context_md) %>
</div>
<.sidebar context={sidebar_ctx} />
```

### Good

```elixir
# Recompute only when `running_context`, `context_override`, or `has_visible_message?` changes:
defp assign_running_context(socket) do
  a = socket.assigns
  md = format_running_context(a.running_context)
  show? = not is_nil(md) and resolve_context_visibility(a.context_override, a.has_visible_message?)
  assign(socket, running_context_md: md, show_running_context?: show?)
end
```

```heex
<div :if={@running_context_md && @show_running_context?}>
  <.markdown text={@running_context_md} />
</div>
<.sidebar
  sessions={@sidebar_sessions}
  current_session_id={@session_id}
  collapsed?={@sidebar_collapsed?}
/>
```

---

## 2. Group cohesive UI state instead of juggling 60+ flat assigns

When a LiveView resets 25 flat assigns in `mount/3`, again on session navigation in `handle_params/3`, and a third time on branch switch, forgetting one assign causes stale modal/draft state to leak across conversations.

Group related ephemeral UI state into small domain structs (or dedicated reset helpers per lifetime: **mount-scoped**, **session-scoped**, **conversation-scoped**) so transitions reset an entire sub-state in one assignment.

### Bad

```elixir
socket
|> assign(:tree_open?, false)
|> assign(:tree_nodes, [])
|> assign(:tree_selected_id, nil)
|> assign(:tree_folded_ids, MapSet.new())
|> assign(:fork_edit_entry_id, nil)
|> assign(:fork_edit_source_cid, nil)
|> assign(:fork_edit_predecessor_id, nil)
# ... repeated in 3 different lifecycle functions
```

### Good

```elixir
defmodule HWeb.SessionLive.TreeView do
  defstruct open?: false, nodes: [], selected_id: nil, folded_ids: MapSet.new()
end

defmodule HWeb.SessionLive.ForkEdit do
  defstruct [:entry_id, :source_cid, :predecessor_id]
end

# Resetting on session or branch switch is atomic and impossible to half-reset:
assign(socket, tree: %TreeView{}, fork_edit: nil)
```

---

## 3. Keep LiveViews as event orchestrators; extract pure UI workflows

A LiveView module should own socket lifecycle (`mount`, `handle_params`, `handle_event`, `handle_info`) and delegate self-contained logic to pure modules or stateless `Phoenix.Component` modules:
- Pure command parsing / dispatch → `HWeb.SlashCommands`
- Pure state reducers (catalog indexing, transcript stream projection) → `HWeb.CatalogState`, `HWeb.TranscriptView`
- Stateless markup with explicit `attr` declarations → `HWeb.ConversationComponents`, `HWeb.InboxComponents`

Use stateful `Phoenix.LiveComponent`s sparingly — only when an interactive widget truly owns isolated lifecycle/events — and keep a **single source of truth** (never duplicate authoritative assigns in both parent LiveView and child LiveComponent).

---

## 4. Separate server domain truth from optimistic UI state

In `HWeb`, `H.Daemon` / `HWeb.Backend` is the single authority for transcripts, tasks, and submissions:
- HTTP / backend commands return **receipts**; durable state arrives in causal order over the conversation event stream (`seq`).
- Normalize wire maps once inside `HWeb.Backend` (`InVM` and `HTTP` returning identical shapes) so LiveView modules never probe `receipt[:conversation_id] || receipt["conversation_id"]`.
- Use LiveView `stream/4` for potentially unbounded entry lists so large transcripts do not accumulate on the LiveView process heap.

---

## References

- Phoenix LiveView Official Docs — [Assigns and HEEx templates (Pitfalls)](https://hexdocs.pm/phoenix_live_view/assigns-eex.html) & [Phoenix.Component](https://hexdocs.pm/phoenix_live_view/Phoenix.Component.html)
- Dashbit Blog — [Supercharge your app: latency and rendering optimizations in Phoenix LiveView](https://dashbit.co/blog/latency-rendering-liveview) & [Web apps have client and server state](https://dashbit.co/blog/web-apps-have-client-and-server-state)
