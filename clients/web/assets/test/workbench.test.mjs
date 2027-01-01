import assert from "node:assert/strict";
import { test } from "node:test";
import {
  InboxBrowser,
  WorkbenchHeaderProximity,
  WorkbenchSplitter,
  WorkbenchPaneDock,
  WorkbenchFloating,
  WorkbenchExtensionPage,
  WorkbenchPresetsDisclosure,
  computeRectProximity,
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

test("computeRectProximity and WorkbenchHeaderProximity smoothly ramp within 10px of pane titlebars", t => {
  const rect = { left: 100, right: 500, top: 50, bottom: 82, width: 400, height: 32 };
  // Inside titlebar -> 1
  assert.equal(computeRectProximity(250, 65, rect, 10), 1);
  assert.equal(computeRectProximity(100, 82, rect, 10), 1);
  // Within 10px below / beside titlebar -> smooth 0..1 gradient
  assert.equal(computeRectProximity(250, 87, rect, 10), 0.5);
  assert.equal(computeRectProximity(250, 84.5, rect, 10), 0.75);
  assert.equal(computeRectProximity(95, 65, rect, 10), 0.5);
  // 10px or further away -> 0
  assert.equal(computeRectProximity(250, 92, rect, 10), 0);
  assert.equal(computeRectProximity(250, 200, rect, 10), 0);
  assert.equal(computeRectProximity(Number.NaN, 65, rect, 10), 0);

  const origWindow = globalThis.window;
  const origDocument = globalThis.document;
  const origRaf = globalThis.requestAnimationFrame;
  const origCancelRaf = globalThis.cancelAnimationFrame;

  const winListeners = new Map();
  const docListeners = new Map();
  globalThis.window = {
    addEventListener(type, fn) { winListeners.set(type, fn); },
    removeEventListener(type) { winListeners.delete(type); }
  };
  globalThis.document = {
    documentElement: {
      addEventListener(type, fn) { docListeners.set(type, fn); },
      removeEventListener(type) { docListeners.delete(type); }
    }
  };
  globalThis.requestAnimationFrame = fn => { fn(); return 1; };
  globalThis.cancelAnimationFrame = () => {};

  const styleA = new Map();
  const attrsA = new Map();
  const headerA = {
    getBoundingClientRect: () => rect,
    style: { setProperty: (k, v) => styleA.set(k, v) },
    toggleAttribute: (k, v) => attrsA.set(k, Boolean(v))
  };

  const styleB = new Map();
  const attrsB = new Map();
  const headerB = {
    getBoundingClientRect: () => ({ left: 506, right: 900, top: 50, bottom: 82, width: 394, height: 32 }),
    style: { setProperty: (k, v) => styleB.set(k, v) },
    toggleAttribute: (k, v) => attrsB.set(k, Boolean(v))
  };

  const el = {
    querySelectorAll: (sel) => (sel === ".wb-pane-header" ? [headerA, headerB] : [])
  };

  const hook = { ...WorkbenchHeaderProximity, el };
  hook.mounted();
  t.after(() => {
    hook.destroyed();
    globalThis.window = origWindow;
    globalThis.document = origDocument;
    globalThis.requestAnimationFrame = origRaf;
    globalThis.cancelAnimationFrame = origCancelRaf;
  });

  // Far from both pane titlebars
  winListeners.get("pointermove")({ pointerType: "mouse", clientX: 250, clientY: 160 });
  assert.equal(styleA.get("--header-proximity"), "0");
  assert.equal(attrsA.get("data-header-interactive"), false);
  assert.equal(styleB.get("--header-proximity"), "0");

  // 5px below headerA -> headerA ramps to 0.5 while headerB stays at 0!
  winListeners.get("pointermove")({ pointerType: "mouse", clientX: 250, clientY: 87 });
  assert.equal(styleA.get("--header-proximity"), "0.5");
  assert.equal(attrsA.get("data-header-interactive"), true);
  assert.equal(styleB.get("--header-proximity"), "0");
  assert.equal(attrsB.get("data-header-interactive"), false);

  // Inside headerA -> 1
  winListeners.get("pointermove")({ pointerType: "mouse", clientX: 250, clientY: 65 });
  assert.equal(styleA.get("--header-proximity"), "1");
  assert.equal(attrsA.get("data-header-interactive"), true);

  // Leaving window resets all headers to 0
  docListeners.get("pointerleave")({});
  assert.equal(styleA.get("--header-proximity"), "0");
  assert.equal(attrsA.get("data-header-interactive"), false);
});

test("WorkbenchPaneDock detects tab/edge drop zones, emits wb_tab_pane with tab index, and detaches multi-tab panes on edge drop", () => {
  const rect = { left: 0, top: 0, width: 400, height: 400 };
  // Titlebar / header area always yields "tab".
  assert.equal(detectDropZone(20, 16, rect, 32), "tab");
  assert.equal(detectDropZone(390, 32, rect, 32), "tab");
  // Outer 22% edges below header yield directional dock zones.
  assert.equal(detectDropZone(40, 200, rect, 32), "left");
  assert.equal(detectDropZone(360, 200, rect, 32), "right");
  assert.equal(detectDropZone(200, 60, rect, 32), "top");
  assert.equal(detectDropZone(200, 360, rect, 32), "bottom");
  // Center yields "tab" (add tab to same pane position).
  assert.equal(detectDropZone(200, 200, rect, 32), "tab");

  const listeners = new Map();
  const pushed = [];
  const header = { getBoundingClientRect: () => ({ top: 0, bottom: 32, height: 32 }) };
  const tabA = { dataset: { tabPaneId: "sidebar", dragPaneId: "sidebar" } };
  const tabB = { dataset: { tabPaneId: "conversations", dragPaneId: "conversations" } };
  const el = {
    dataset: { paneId: "sidebar", tabCount: "1" },
    contains: () => true,
    getBoundingClientRect: () => rect,
    querySelector: (sel) => (sel === ".wb-pane-header" ? header : null),
    querySelectorAll: (sel) =>
      sel.includes(".wb-tab") ? [tabA, tabB] : [],
    addEventListener(type, fn) { listeners.set(type, fn); },
    removeEventListener(type) { listeners.delete(type); }
  };

  const hook = {
    ...WorkbenchPaneDock,
    el,
    pushEvent: (event, payload) => pushed.push({ event, payload })
  };
  hook.mounted();

  const dataTransfer = (id) => ({
    types: ["application/x-hweb-pane"],
    getData: (mime) => (mime === "application/x-hweb-pane" ? id : "")
  });

  // Dropping onto left edge splits side-by-side via wb_move_pane.
  listeners.get("dragover")({ clientX: 20, clientY: 200, dataTransfer: dataTransfer("files"), preventDefault() {} });
  assert.equal(el.dataset.dropZone, "left");
  listeners.get("drop")({ clientX: 20, clientY: 200, dataTransfer: dataTransfer("files"), preventDefault() {} });
  assert.deepEqual(pushed.at(-1), {
    event: "wb_move_pane",
    payload: { pane_id: "files", target_pane_id: "sidebar", side: "left" }
  });

  // Dropping onto center tabs the dragged pane into the target leaf.
  listeners.get("dragover")({ clientX: 200, clientY: 200, dataTransfer: dataTransfer("files"), preventDefault() {} });
  assert.equal(el.dataset.dropZone, "tab");
  listeners.get("drop")({ clientX: 200, clientY: 200, dataTransfer: dataTransfer("files"), preventDefault() {} });
  assert.deepEqual(pushed.at(-1), {
    event: "wb_tab_pane",
    payload: { pane_id: "files", target_pane_id: "sidebar" }
  });

  // Dropping onto a specific tab in the titlebar passes that tab's index for reordering/insertion.
  el.dataset.tabCount = "2";
  listeners.get("dragover")({ clientX: 120, clientY: 16, dataTransfer: dataTransfer("sidebar"), preventDefault() {} });
  assert.equal(el.dataset.dropZone, "tab");
  listeners.get("drop")({
    clientX: 120,
    clientY: 16,
    target: { closest: (sel) => (sel.includes(".wb-tab") ? tabB : null) },
    dataTransfer: dataTransfer("sidebar"),
    preventDefault() {}
  });
  assert.deepEqual(pushed.at(-1), {
    event: "wb_tab_pane",
    payload: { pane_id: "sidebar", target_pane_id: "sidebar", index: 1 }
  });

  // Detaching the active tab from a multi-tab leaf onto an edge emits wb_move_pane.
  listeners.get("dragover")({ clientX: 380, clientY: 200, dataTransfer: dataTransfer("sidebar"), preventDefault() {} });
  assert.equal(el.dataset.dropZone, "right");
  listeners.get("drop")({ clientX: 380, clientY: 200, dataTransfer: dataTransfer("sidebar"), preventDefault() {} });
  assert.deepEqual(pushed.at(-1), {
    event: "wb_move_pane",
    payload: { pane_id: "sidebar", target_pane_id: "sidebar", side: "right" }
  });

  // Dragging selected text (text/plain / text/html without application/x-hweb-pane) must NOT trigger pane drag mode!
  const beforeCount = pushed.length;
  let prevented = false;
  const textTransfer = {
    types: ["text/plain", "text/html"],
    getData: (mime) => (mime === "text/plain" ? "immich-server container) to http://192.168.178.21:3003/ping" : "")
  };
  listeners.get("dragstart")({
    target: { closest: () => null },
    dataTransfer: textTransfer,
    preventDefault() { prevented = true; }
  });
  listeners.get("dragover")({
    clientX: 200,
    clientY: 200,
    dataTransfer: textTransfer,
    preventDefault() { prevented = true; }
  });
  assert.equal(el.dataset.dropZone, undefined);
  assert.equal(prevented, false);
  listeners.get("drop")({
    clientX: 200,
    clientY: 200,
    dataTransfer: textTransfer,
    preventDefault() { prevented = true; }
  });
  assert.equal(prevented, false);
  assert.equal(pushed.length, beforeCount);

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

test("WorkbenchExtensionPage intercepts /ext/* link clicks into ext_embedded_patch and passes through non-ext or modified clicks", () => {
  const pushed = [];
  let clickListener = null;
  const extLink = { getAttribute: (name) => (name === "href" ? "/ext/analytics/models" : null) };
  const sessionLink = { getAttribute: (name) => (name === "href" ? "/sessions/s1" : null) };

  const el = {
    contains: (node) => node === extLink || node === sessionLink,
    addEventListener(type, fn, capture) {
      if (type === "click" && capture === true) clickListener = fn;
    },
    removeEventListener(type, fn, capture) {
      if (type === "click" && fn === clickListener && capture === true) clickListener = null;
    }
  };

  const hook = {
    ...WorkbenchExtensionPage,
    el,
    pushEvent: (event, payload) => pushed.push({ event, payload })
  };
  hook.mounted();
  assert.equal(typeof clickListener, "function");

  let prevented = false;
  let stopped = false;
  clickListener({
    button: 0,
    metaKey: false,
    ctrlKey: false,
    shiftKey: false,
    altKey: false,
    target: { closest: (sel) => (sel === "a[href]" ? extLink : null) },
    preventDefault() { prevented = true; },
    stopPropagation() { stopped = true; }
  });
  assert.equal(prevented, true);
  assert.equal(stopped, true);
  assert.deepEqual(pushed, [{ event: "ext_embedded_patch", payload: { to: "/ext/analytics/models" } }]);

  // Cmd/Ctrl click should NOT intercept.
  prevented = false;
  clickListener({
    button: 0,
    metaKey: true,
    ctrlKey: false,
    shiftKey: false,
    altKey: false,
    target: { closest: (sel) => (sel === "a[href]" ? extLink : null) },
    preventDefault() { prevented = true; },
    stopPropagation() {}
  });
  assert.equal(prevented, false);
  assert.equal(pushed.length, 1);

  // /sessions/* link should NOT intercept.
  prevented = false;
  clickListener({
    button: 0,
    metaKey: false,
    ctrlKey: false,
    shiftKey: false,
    altKey: false,
    target: { closest: (sel) => (sel === "a[href]" ? sessionLink : null) },
    preventDefault() { prevented = true; },
    stopPropagation() {}
  });
  assert.equal(prevented, false);
  assert.equal(pushed.length, 1);

  hook.destroyed();
  assert.equal(clickListener, null);
});

test("WorkbenchPresetsDisclosure collapses Layout presets on mobile viewports and re-collapses on mobile menu close", t => {
  const originalWindow = globalThis.window;
  t.after(() => { globalThis.window = originalWindow; });

  let mediaListener = null;
  let menuToggleListener = null;
  const mql = {
    matches: true,
    addEventListener(type, fn) { if (type === "change") mediaListener = fn; },
    removeEventListener(type, fn) { if (type === "change" && fn === mediaListener) mediaListener = null; }
  };

  globalThis.window = {
    matchMedia: (query) => {
      assert.equal(query, "(max-width: 860px)");
      return mql;
    }
  };

  const menu = {
    addEventListener(type, fn) { if (type === "toggle") menuToggleListener = fn; },
    removeEventListener(type, fn) { if (type === "toggle" && fn === menuToggleListener) menuToggleListener = null; }
  };

  const el = {
    open: true,
    closest: (sel) => (sel === "#app-menu" ? menu : null)
  };

  const hook = { ...WorkbenchPresetsDisclosure, el };
  hook.mounted();

  // Collapsed on mobile mount despite initial `open` HTML attribute.
  assert.equal(el.open, false);

  // User taps summary on mobile -> native <details> sets el.open = true.
  el.open = true;
  menuToggleListener({ newState: "open" });
  assert.equal(el.open, true);

  // Closing the popover menu on mobile resets disclosure back to collapsed.
  menuToggleListener({ newState: "closed" });
  assert.equal(el.open, false);

  // Resizing to desktop (> 860px) expands Layout presets automatically.
  mql.matches = false;
  mediaListener({ matches: false });
  assert.equal(el.open, true);

  // Closing menu on desktop keeps Layout presets expanded.
  menuToggleListener({ newState: "closed" });
  assert.equal(el.open, true);

  hook.destroyed();
  assert.equal(mediaListener, null);
  assert.equal(menuToggleListener, null);
});
