import assert from "node:assert/strict";
import {test} from "node:test";

function createStorage(initial = {}) {
  const map = new Map(Object.entries(initial));
  return {
    getItem: key => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => { map.set(key, String(value)); },
    removeItem: key => { map.delete(key); },
    snapshot: () => Object.fromEntries(map)
  };
}

function makeTarget() {
  const listeners = new Map();
  return {
    addEventListener(type, fn) {
      const list = listeners.get(type) || [];
      list.push(fn);
      listeners.set(type, list);
    },
    removeEventListener(type, fn) {
      const list = listeners.get(type) || [];
      listeners.set(type, list.filter(item => item !== fn));
    },
    dispatchEvent(event) {
      for (const fn of listeners.get(event.type) || []) fn(event);
      return true;
    }
  };
}

function makeElement(dataset, value = "", destination = "s1:1") {
  const reply = {
    ...makeTarget(),
    open: false,
    contains: () => false,
    querySelector: () => null
  };
  const layer = {
    ...makeTarget(),
    id: "prompt-input-completion",
    innerHTML: "",
    querySelector: () => null,
    append: () => {},
    replaceChildren: () => {},
    getBoundingClientRect: () => ({top: 0, left: 0, width: 300, height: 40, right: 300, bottom: 40})
  };
  const form = {
    ...makeTarget(),
    elements: {destination: {value: destination}},
    requestSubmit() {}
  };
  const el = {
    ...makeTarget(),
    id: "prompt-input",
    value,
    selectionStart: value.length,
    selectionEnd: value.length,
    dataset: {...dataset},
    form,
    closest: selector => (selector === "details" ? reply : null),
    focus() {},
    setSelectionRange(a, b) { this.selectionStart = a; this.selectionEnd = b; },
    getAttribute: () => null,
    setAttribute() {},
    removeAttribute() {},
    parentElement: {querySelector: () => layer}
  };
  return {el, reply, layer};
}

test("ComposerDraft preserves and resyncs drafts across reconnects and restarts", async t => {
  const originals = {
    window: globalThis.window,
    document: globalThis.document,
    CSS: globalThis.CSS,
    Event: globalThis.Event,
    ResizeObserver: globalThis.ResizeObserver,
    cancelAnimationFrame: globalThis.cancelAnimationFrame
  };
  t.after(() => {
    for (const [key, value] of Object.entries(originals)) {
      if (value === undefined) delete globalThis[key];
      else globalThis[key] = value;
    }
  });

  const localStorage = createStorage({"hweb:draft:diy-harness-dec600:1": "Survive H.app restart"});
  const {el, reply, layer} = makeElement({sessionId: "diy-harness-dec600", conversationId: "1"}, "", "diy-harness-dec600:1");
  let hooks;
  globalThis.CSS = {supports: () => true};
  globalThis.ResizeObserver = class {
    observe() {}
    disconnect() {}
  };
  globalThis.cancelAnimationFrame = () => {};
  globalThis.document = {
    activeElement: null,
    querySelector: selector => selector.includes("csrf-token") ? {getAttribute: () => "csrf"} : null,
    getElementById: id => (id === "prompt-input-completion" ? layer : null),
    addEventListener() {},
    removeEventListener() {},
    createElement: () => ({
      className: "",
      hidden: true,
      style: {},
      setAttribute() {},
      append() {},
      replaceChildren() {},
      addEventListener() {},
      removeEventListener() {},
      remove() {}
    }),
    createTextNode: text => ({data: text})
  };
  globalThis.window = {
    location: new URL("http://127.0.0.1:4200/sessions/diy-harness-dec600"),
    localStorage,
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    addEventListener() {},
    removeEventListener() {},
    matchMedia: () => ({matches: false}),
    Phoenix: {Socket: class {}},
    LiveView: {LiveSocket: class {
      constructor(_path, _socket, opts) { hooks = opts.hooks; }
      connect() {}
    }}
  };

  await import(`../../priv/static/app.js?draft-test=${Date.now()}`);
  assert.ok(hooks?.ComposerDraft);

  const pushed = [];
  const serverEvents = new Map();

  const hook = {
    ...hooks.ComposerDraft,
    el,
    pushEvent(name, payload) { pushed.push({name, payload}); },
    handleEvent(name, fn) { serverEvents.set(name, fn); return name; },
    removeHandleEvent(name) { serverEvents.delete(name); }
  };

  // Fresh mount after browser reload or H.app restart restores draft, opens reply, and syncs server.
  hook.mounted();
  assert.equal(el.value, "Survive H.app restart");
  assert.equal(reply.open, true);
  assert.deepEqual(pushed, [
    {name: "composer_change", payload: {content: "Survive H.app restart", destination: "diy-harness-dec600:1"}}
  ]);

  // Typing updates localStorage.
  el.value = "Updated draft before restart";
  el.dispatchEvent(new Event("input", {bubbles: true}));
  assert.equal(localStorage.getItem("hweb:draft:diy-harness-dec600:1"), "Updated draft before restart");

  // Simulate daemon/H.app restart: disconnect, server remounts empty textarea, reconnect.
  hook.disconnected();
  el.value = "";
  reply.open = false;
  hook.updated();
  assert.equal(el.value, "Updated draft before restart");
  assert.equal(reply.open, true);

  pushed.length = 0;
  el.value = "";
  reply.open = false;
  hook.reconnected();
  assert.equal(el.value, "Updated draft before restart");
  assert.equal(reply.open, true);
  assert.deepEqual(pushed, [
    {name: "composer_change", payload: {content: "Updated draft before restart", destination: "diy-harness-dec600:1"}}
  ]);

  // Explicit clear_draft with preserve_saved=true keeps localStorage but does not immediately restore on updated().
  serverEvents.get("clear_draft")({
    session_id: "diy-harness-dec600",
    conversation_id: "1",
    preserve_saved: true
  });
  assert.equal(el.value, "");
  assert.equal(localStorage.getItem("hweb:draft:diy-harness-dec600:1"), "Updated draft before restart");
  hook.updated();
  assert.equal(el.value, "");

  // Explicit clear_draft (normal submit) removes saved draft.
  serverEvents.get("clear_draft")({
    session_id: "diy-harness-dec600",
    conversation_id: "1",
    preserve_saved: false
  });
  assert.equal(localStorage.getItem("hweb:draft:diy-harness-dec600:1"), null);

  hook.destroyed();
});
