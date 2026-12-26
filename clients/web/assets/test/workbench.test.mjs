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

for (const selectorClass of [".entry-compaction", ".activity-line"]) {
  test(`opening ${selectorClass} pauses following; Latest explicitly resumes it`, async t => {
    const { FollowTranscript } = await import("../../priv/static/workbench.js");
    const originals = { document: globalThis.document, ResizeObserver: globalThis.ResizeObserver,
      MutationObserver: globalThis.MutationObserver };
    const button = {hidden: true};
    let resize;
    globalThis.document = {getElementById: () => button};
    globalThis.ResizeObserver = class {
      constructor(callback) { resize = callback; }
      observe() {}
      disconnect() {}
    };
    globalThis.MutationObserver = class { observe() {} disconnect() {} };
    const details = {open: false, parentElement: {id: "entry-42"}};
    const scroller = {
      dataset: {sessionId: "s", conversationId: "1"},
      scrollHeight: 1000, clientHeight: 400, scrollTop: 600,
      firstElementChild: {},
      addEventListener() {}, removeEventListener() {},
      querySelector: selector => selector.includes(selectorClass) && details.open ? details : null
    };
    const hook = {...FollowTranscript, el: scroller};
    hook.mounted();
    t.after(() => { hook.destroyed(); Object.assign(globalThis, originals); });

    // Model the browser's clamped scroll position after mounting at the bottom.
    scroller.scrollTop = 600;
    hook.onActivityClick({target: {closest: selector =>
      selector.includes(selectorClass) ? {parentElement: details} : null}});
    details.open = true;
    scroller.scrollHeight = 1600;
    resize();
    assert.equal(scroller.scrollTop, 600);
    assert.equal(button.hidden, false);

    // Scroll events during disclosure layout must not re-enable following.
    scroller.scrollTop = 1200;
    scroller.onscroll();
    scroller.scrollHeight = 1700;
    resize();
    assert.equal(scroller.scrollTop, 1200);
    assert.equal(button.hidden, false);
    button.onclick();
    assert.equal(scroller.scrollTop, 1700);
    assert.equal(button.hidden, true);
  });

}

test("an open live disclosure moves to history when its DOM node is reused", async t => {
  const { FollowTranscript } = await import("../../priv/static/workbench.js");
  const originals = { document: globalThis.document, ResizeObserver: globalThis.ResizeObserver,
    MutationObserver: globalThis.MutationObserver };
  const button = {hidden: true};
  let mutated, historical = null;
  const details = {open: false, parentElement: {id: "live-activity", dataset: {activityKey: "ephemeral"}}};
  globalThis.document = {getElementById: id => id === "jump-latest" ? button :
    id === "entry-activity-10-details" ? historical : null};
  globalThis.ResizeObserver = class { observe() {} disconnect() {} };
  globalThis.MutationObserver = class {
    constructor(callback) { mutated = callback; }
    observe() {}
    disconnect() {}
  };
  const scroller = {
    dataset: {sessionId: "s", conversationId: "1"},
    scrollHeight: 1000, clientHeight: 400, scrollTop: 600, firstElementChild: {},
    addEventListener() {}, removeEventListener() {},
    contains: node => node === details || node === historical,
    getBoundingClientRect: () => ({top: 0, bottom: 400, height: 400})
  };
  const hook = {...FollowTranscript, el: scroller};
  hook.mounted();
  t.after(() => { hook.destroyed(); Object.assign(globalThis, originals); });
  hook.onActivityClick({target: {closest: () => ({parentElement: details})}});
  details.open = true;
  // Assigning a durable key alone must not close the live group.
  details.parentElement.dataset.activityKey = "10";
  mutated();
  assert.equal(details.open, true);

  historical = {open: false, getBoundingClientRect: () => ({top: -100, bottom: 100, height: 200})};
  details.parentElement.dataset.activityKey = "20";
  mutated();
  assert.equal(historical.open, true);
  assert.equal(details.open, false);
  assert.equal(button.hidden, false);
  mutated();
  assert.equal(historical.open, true);
});
