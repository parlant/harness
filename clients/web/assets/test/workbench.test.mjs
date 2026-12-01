import assert from "node:assert/strict";
import { test } from "node:test";
import { InboxBrowser } from "../../priv/static/workbench.js";

test("Inbox keyboard navigation selects distinct branch rows and survives catalog reordering", t => {
  const originalWindow = globalThis.window;
  const originalDocument = globalThis.document;
  globalThis.window = {addEventListener() {}, removeEventListener() {}};
  globalThis.document = {querySelector: () => null};

  const clicked = [];
  let focused = null;
  const row = (inboxRowId, attentionTarget) => ({
    dataset: {inboxRowId, attentionTarget: String(attentionTarget)},
    classList: {toggle() {}},
    setAttribute() {},
    scrollIntoView() {},
    matches: selector => selector === "a[data-inbox-row='true']",
    focus() { focused = this; },
    click: () => clicked.push(inboxRowId)
  });
  const session = row("session:review", false);
  const fork = row("branch:review:9", true);
  const original = row("branch:review:1", true);
  const peer = row("session:peer", true);
  let rows = [session, fork, original, peer];
  const hook = Object.assign({el: {
    querySelectorAll: () => rows,
    addEventListener() {},
    removeEventListener() {}
  }}, InboxBrowser);
  hook.mounted();
  t.after(() => {
    hook.destroyed();
    globalThis.window = originalWindow;
    globalThis.document = originalDocument;
  });

  const key = (key, target) => hook.onKeydown({key, target, preventDefault() {}});
  assert.equal(hook.selectedRowId, session.dataset.inboxRowId);
  key("j", session);
  assert.equal(focused, fork);
  assert.equal(hook.selectedRowId, fork.dataset.inboxRowId);
  key("j");
  assert.equal(hook.selectedRowId, original.dataset.inboxRowId);
  rows = [session, original, fork, peer];
  hook.updated();
  key("Enter");
  assert.deepEqual(clicked, ["branch:review:1"]);

  key("k");
  key("Enter");
  key("n");
  key("n");
  key("p");
  key("Enter");
  assert.deepEqual(clicked, ["branch:review:1", "session:review", "branch:review:1"]);
});
