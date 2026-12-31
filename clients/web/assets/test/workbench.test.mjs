import assert from "node:assert/strict";
import { test } from "node:test";
import {
  InboxBrowser,
  WorkbenchSplitter,
  WorkbenchPaneDock,
  WorkbenchFloating,
  clampSplitRatio,
  detectDropZone,
  clampFloatingGeometry
} from "../../priv/static/workbench.js";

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

test("WorkbenchSplitter clamps ratio on pointer drag and keyboard navigation and pushes wb_resize_split", () => {
  assert.equal(clampSplitRatio(0.02), 0.15);
  assert.equal(clampSplitRatio(0.99), 0.85);
  assert.equal(clampSplitRatio(0.41234), 0.4123);

  const listeners = new Map();
  const pushed = [];
  const styleProps = new Map();
  let capturedId = null;

  const box = {
    style: { setProperty: (k, v) => styleProps.set(k, v) },
    getBoundingClientRect: () => ({ left: 100, top: 50, width: 1000, height: 600 })
  };

  const el = {
    parentElement: box,
    dataset: { splitId: "split-1", direction: "row", ratio: "0.5" },
    classList: { add() {}, remove() {} },
    setAttribute(k, v) { this[k] = v; },
    setPointerCapture(id) { capturedId = id; },
    hasPointerCapture(id) { return capturedId === id; },
    addEventListener(type, fn) { listeners.set(type, fn); },
    removeEventListener(type) { listeners.delete(type); }
  };

  const hook = {
    ...WorkbenchSplitter,
    el,
    pushEvent: (event, payload) => pushed.push({ event, payload })
  };
  hook.mounted();

  listeners.get("pointerdown")({ button: 0, pointerId: 1 });
  listeners.get("pointermove")({ pointerId: 1, clientX: 110, clientY: 100 });
  assert.equal(styleProps.get("--split-ratio"), "0.15");
  listeners.get("pointermove")({ pointerId: 1, clientX: 700, clientY: 100 });
  assert.equal(styleProps.get("--split-ratio"), "0.6");
  listeners.get("lostpointercapture")({});
  assert.deepEqual(pushed, [{ event: "wb_resize_split", payload: { split_id: "split-1", ratio: 0.6 } }]);

  listeners.get("keydown")({ key: "ArrowRight", preventDefault() {} });
  assert.equal(pushed.at(-1).payload.ratio, 0.65);

  listeners.get("keydown")({ key: "Home", preventDefault() {} });
  assert.equal(pushed.at(-1).payload.ratio, 0.2);

  listeners.get("keydown")({ key: "End", preventDefault() {} });
  assert.equal(pushed.at(-1).payload.ratio, 0.8);

  hook.destroyed();
});

test("WorkbenchPaneDock detects left/right/top/bottom/center drop zones and emits move or swap events", () => {
  const rect = { left: 0, top: 0, width: 400, height: 400 };
  assert.equal(detectDropZone(50, 200, rect), "left");
  assert.equal(detectDropZone(350, 200, rect), "right");
  assert.equal(detectDropZone(200, 40, rect), "top");
  assert.equal(detectDropZone(200, 360, rect), "bottom");
  assert.equal(detectDropZone(200, 200, rect), "center");

  const listeners = new Map();
  const pushed = [];
  const el = {
    dataset: { paneId: "chat" },
    contains: () => true,
    getBoundingClientRect: () => rect,
    addEventListener(type, fn) { listeners.set(type, fn); },
    removeEventListener(type) { listeners.delete(type); }
  };

  const hook = {
    ...WorkbenchPaneDock,
    el,
    pushEvent: (event, payload) => pushed.push({ event, payload })
  };
  hook.mounted();

  const dataTransfer = {
    types: ["application/x-hweb-pane"],
    getData: (mime) => (mime === "application/x-hweb-pane" ? "files" : "")
  };

  listeners.get("dragover")({ clientX: 20, clientY: 200, dataTransfer, preventDefault() {} });
  assert.equal(el.dataset.dropZone, "left");
  listeners.get("drop")({ clientX: 20, clientY: 200, dataTransfer, preventDefault() {} });
  assert.deepEqual(pushed.at(-1), {
    event: "wb_move_pane",
    payload: { pane_id: "files", target_pane_id: "chat", side: "left" }
  });

  listeners.get("dragover")({ clientX: 200, clientY: 200, dataTransfer, preventDefault() {} });
  assert.equal(el.dataset.dropZone, "center");
  listeners.get("drop")({ clientX: 200, clientY: 200, dataTransfer, preventDefault() {} });
  assert.deepEqual(pushed.at(-1), {
    event: "wb_swap_panes",
    payload: { pane_id: "files", target_pane_id: "chat" }
  });

  hook.destroyed();
});

test("WorkbenchFloating clamps drag and resize geometry within viewport bounds", t => {
  const originalWindow = globalThis.window;
  globalThis.window = { innerWidth: 1000, innerHeight: 700 };
  t.after(() => { globalThis.window = originalWindow; });

  assert.deepEqual(
    clampFloatingGeometry({ x: -50, y: -20, w: 100, h: 90 }, { width: 1000, height: 700 }),
    { x: 0, y: 0, w: 240, h: 180 }
  );

  const listeners = new Map();
  const pushed = [];
  const dragHandle = { setPointerCapture() {} };
  const resizeHandle = { dataset: { resize: "se" }, setPointerCapture() {} };
  const el = {
    dataset: { paneId: "preview", active: "true", x: "100", y: "80", w: "500", h: "400" },
    style: {},
    contains: (node) => node === dragHandle || node === resizeHandle,
    addEventListener(type, fn) { listeners.set(type, fn); },
    removeEventListener(type) { listeners.delete(type); }
  };

  const hook = {
    ...WorkbenchFloating,
    el,
    pushEvent: (event, payload) => pushed.push({ event, payload })
  };
  hook.mounted();

  // Drag handle moves window and clamps negative coordinates to 0.
  listeners.get("pointerdown")({
    button: 0,
    pointerId: 1,
    clientX: 150,
    clientY: 100,
    target: { closest: (sel) => (sel === ".wb-float-drag-handle" ? dragHandle : null) }
  });
  listeners.get("pointermove")({ pointerId: 1, clientX: 250, clientY: 10 });
  listeners.get("lostpointercapture")({});
  assert.deepEqual(pushed.at(-1), {
    event: "wb_float_geometry",
    payload: { pane_id: "preview", x: 200, y: 0, w: 500, h: 400 }
  });

  // Corner resize handle enforces minimum width/height.
  listeners.get("pointerdown")({
    button: 0,
    pointerId: 2,
    clientX: 700,
    clientY: 400,
    target: { closest: (sel) => (sel === "[data-resize]" ? resizeHandle : null) }
  });
  listeners.get("pointermove")({ pointerId: 2, clientX: 100, clientY: 50 });
  listeners.get("lostpointercapture")({});
  assert.deepEqual(pushed.at(-1), {
    event: "wb_float_geometry",
    payload: { pane_id: "preview", x: 200, y: 0, w: 240, h: 180 }
  });

  hook.destroyed();
});
