import assert from "node:assert/strict";
import {test} from "node:test";
import {FilePresentation, FilePanePresentation, ReviewEditor} from "../../priv/static/review.js";

function environment(t) {
  const names = ["sessionStorage", "window", "document", "ResizeObserver", "requestAnimationFrame", "cancelAnimationFrame", "matchMedia", "location", "fetch"];
  const originals = Object.fromEntries(names.map(k => [k, globalThis[k]]));
  const storage = new Map(), frames = new Map();
  let frame = 0;
  const events = () => ({listeners: {}, addEventListener(name, callback) { this.listeners[name] = callback; },
    removeEventListener(name) { delete this.listeners[name]; }});
  globalThis.sessionStorage = {getItem: k => storage.get(k), setItem: (k, v) => storage.set(k, v)};
  globalThis.window = {...events(), confirm: () => true};
  globalThis.document = {...events(), hidden: false, createElement: () => ({...events()}), head: {append() {}}};
  globalThis.ResizeObserver = class { constructor(cb) { this.callback = cb; } observe() {} unobserve() {} disconnect() {} };
  globalThis.requestAnimationFrame = cb => { frames.set(++frame, cb); return frame; };
  globalThis.cancelAnimationFrame = id => frames.delete(id);
  globalThis.matchMedia = () => ({matches: false});
  globalThis.location = {href: "http://localhost/"};
  globalThis.fetch = () => new Promise(() => {});
  const cleanup = [];
  t.after(() => { cleanup.forEach(fn => fn()); Object.assign(globalThis, originals); });
  return {storage, events, cleanup, flush() { const queued = [...frames.values()]; frames.clear(); queued.forEach(cb => cb()); }};
}
function node() {
  return {hidden: false, clientHeight: 300, style: {}, dataset: {}, scrollTop: 0, scrollLeft: 0,
    getClientRects() { return this.hidden || !this.clientHeight ? [] : [{}]; },
    addEventListener() {}, removeEventListener() {}, setAttribute() {}, querySelectorAll: () => [],
    replaceChildren(child) { this.firstElementChild = child; },
    setSelectionRange(start, end) { this.selectionStart = start; this.selectionEnd = end; }};
}
function pane(t) {
  const env = environment(t);
  const fields = Object.fromEntries(["path", "status", "text", "monaco", "media", "comment", "range", "pages", "page"].map(k => [k, node()]));
  fields.comment.elements = {note: {value: ""}};
  fields.comment.classList = {toggle() {}};
  fields.comment.reset = () => { fields.comment.elements.note.value = ""; };
  fields.text.value = "";
  const buttons = Object.fromEntries(["save", "select", "reload", "wrap", "page-prev", "page-next", "working", "head", "diff", "preview"].map(k => [k, {...node(), dataset: {review: k}}]));
  const el = {...node(), id: "file-editor", dataset: {presentationKey: '["pane","session","a.md","working","head"]',
    path: "a.md", source: "working", alternate: "head", target: "1", url: "/file"},
    querySelector: selector => fields[selector.slice(13, -1)], querySelectorAll: () => Object.values(buttons)};
  const hook = {...ReviewEditor, el};
  hook.mounted();
  env.cleanup.push(() => hook.destroyed());
  function display(text = "one\ntwo\nthree", revision = "1") {
    hook.current = {kind: "text", text, revision};
    hook.files = {working: hook.current, head: {kind: "text", text: "base", revision: "base"}};
    hook.display(hook.current);
  }
  return {...env, hook, fields, el, display};
}
const codeState = (line = 40) => ({cursorState: [{inSelectionMode: false, selectionStart: {lineNumber: line, column: 2},
  position: {lineNumber: line, column: 2}}], viewState: {scrollLeft: 8, firstPosition: {lineNumber: line, column: 1}, firstPositionDeltaTop: -4},
  contributionsState: {unsafe: "file text"}});
function monaco() {
  const created = [];
  const editor = () => ({state: codeState(), callbacks: {}, dispose() {}, hasTextFocus: () => false, focus() {},
    updateOptions() {}, layout() {}, createDecorationsCollection: () => ({}),
    onDidChangeModelContent() {},
    onDidScrollChange(cb) { this.callbacks.scroll = cb; return {dispose() {}}; },
    onDidChangeCursorSelection(cb) { this.callbacks.selection = cb; return {dispose() {}}; },
    saveViewState() { return this.state; }, restoreViewState(state) { this.restored = state; this.state = state; }});
  return {created, api: {Uri: {from: p => p}, editor: {
    createModel: () => ({dispose() {}}),
    create() { const e = editor(); created.push(e); return e; },
    createDiffEditor() {
      const original = editor(), modified = editor();
      const e = {...editor(), state: {original: codeState(10), modified: codeState(20), modelState: {collapsedRegions: [{range: [1, 10]}]}},
        getOriginalEditor: () => original, getModifiedEditor: () => modified,
        onDidUpdateDiff(cb) { this.compute = cb; return {dispose() {}}; }, setModel() {}};
      created.push(e); return e;
    }
  }}};
}

test("metadata is bounded, allowlisted, session/path/source/base/pane scoped and corruption tolerant", t => {
  const {storage} = environment(t);
  const key = FilePresentation.key({dataset: {presentationKey: '["pane","s","a","working","head"]'}}, "editor");
  FilePresentation.write(key, {view: "head", wrap: false, draft: "secret", modes: {head: {editor: codeState(), text: "secret"}}});
  assert.equal(FilePresentation.read(key).view, "head");
  assert.equal(FilePresentation.read(key).wrap, false);
  assert.deepEqual(FilePresentation.read(key).modes.head.editor.contributionsState, {});
  assert.ok(![...storage.values()][0].includes("secret"));
  assert.ok(![...storage.values()][0].includes("file text"));
  for (const other of ["pane2", "s2", "b", "commit", "base2"]) assert.equal(FilePresentation.read(`${key}:${other}`).view, null);
  for (let i = 0; i < 100; i++) FilePresentation.write(`file-${i}`, {view: "diff"});
  assert.equal(JSON.parse([...storage.values()][0]).length, 64);
  assert.equal(FilePresentation.read(key).view, null);
  const storeKey = [...storage.keys()][0];
  storage.set(storeKey, "{broken");
  assert.equal(FilePresentation.read(key).view, null);
  FilePresentation.write(key, {view: "preview"});
  assert.equal(FilePresentation.read(key).view, "preview");
  globalThis.sessionStorage = {getItem() { throw Error("blocked"); }, setItem() { throw Error("quota"); }};
  assert.doesNotThrow(() => FilePresentation.write(key, {view: "head"}));
  assert.equal(FilePresentation.read(key).view, null);
});

test("textarea state restores after content, survives poll, mode/file switches, pagehide and hidden layouts", t => {
  const {hook, fields, el, display, flush} = pane(t);
  display(); flush();
  fields.text.scrollTop = 320; fields.text.scrollLeft = 17;
  fields.text.selectionStart = 2; fields.text.selectionEnd = 6;
  hook.onPresentationSave(); hook.toggleWrap();
  const key = hook.presentationKey;
  hook.switchView("head"); display(); flush();
  assert.equal(fields.text.scrollTop, 0);
  fields.text.scrollTop = 120; hook.onPresentationSave();
  hook.switchView("working"); display();
  // Pending async layout must not replace the stored working-file position.
  fields.text.scrollTop = 0; hook.onPresentationSave();
  assert.equal(FilePresentation.read(key).modes.working.scroll.top, 320);
  flush();
  assert.equal(fields.text.scrollTop, 320);
  assert.equal(fields.text.selectionEnd, 6);
  display("new content", "2"); flush();
  assert.equal(fields.text.scrollTop, 320);
  el.clientHeight = 0; hook.presentationResize.callback();
  fields.text.scrollTop = 0; hook.onPresentationSave();
  el.clientHeight = 300; hook.presentationResize.callback(); flush();
  assert.equal(fields.text.scrollTop, 320);
  fields.text.scrollTop = 450; window.listeners.pagehide();
  el.dataset.path = "b.md"; el.dataset.presentationKey = '["pane","session","b.md","working","head"]';
  hook.updated(); display(); flush();
  assert.equal(fields.text.scrollTop, 0);
  el.dataset.path = "a.md"; el.dataset.presentationKey = '["pane","session","a.md","working","head"]';
  hook.updated(); display(); flush();
  assert.equal(fields.text.scrollTop, 450);
  assert.equal(hook.wrap, false);
});

test("Monaco restore waits for diff computation, retains both sides and collapsed regions on polling", t => {
  const {hook, display, flush, fields} = pane(t);
  const {api, created} = monaco(); hook.api = api;
  hook.switchView("diff"); display();
  const first = created.at(-1);
  flush();
  assert.equal(hook.restorePending, true);
  assert.equal(fields.monaco.style.visibility, "hidden");
  first.compute(); flush();
  first.state = {original: codeState(150), modified: codeState(170), modelState: {collapsedRegions: [{range: [3, 70]}]}};
  hook.savePresentation();
  display("updated", "2");
  const second = created.at(-1);
  hook.savePresentation(); flush();
  assert.equal(second.restored, undefined);
  second.compute(); flush(); flush();
  assert.equal(second.restored.modified.viewState.firstPosition.lineNumber, 170);
  assert.deepEqual(second.restored.modelState.collapsedRegions, [{range: [3, 70]}]);
  assert.deepEqual(second.restored.original.contributionsState, {});
  assert.equal(fields.monaco.style.visibility, "");
  hook.switchView("head"); display(); flush();
  created.at(-1).state = codeState(80); hook.savePresentation();
  hook.switchView("diff"); display(); created.at(-1).compute(); flush(); flush();
  assert.equal(created.at(-1).restored.modified.viewState.firstPosition.lineNumber, 170);
});

test("reloading uses stored mode/wrap without restoring drafts or replaying writes; draft switching remains guarded", t => {
  const {hook, el, display, flush, fields} = pane(t);
  FilePresentation.write(hook.presentationKey, {view: "head", wrap: false, modes: {head: {scroll: {top: 98}}}});
  hook.loadPresentation(); hook.switchView(hook.initialView(), true); display(); flush();
  assert.equal(hook.view, "head"); assert.equal(hook.wrap, false); assert.equal(fields.text.scrollTop, 98);
  hook.pushEvent = hook.pushEventTo = () => { throw Error("must not mutate"); };
  hook.pending = true; hook.disconnected(); hook.reconnected();
  assert.equal(hook.pending, false);
  hook.dirty = true;
  hook.switchView("working");
  assert.equal(hook.view, "head");
  fields.comment.elements.note.value = "unsaved comment";
  hook.savePresentation();
  assert.ok(!JSON.stringify(FilePresentation.read(FilePresentation.key(el, "editor"))).includes("unsaved"));
});

test("Markdown restoration is targeted, deduplicated, deferred until patched/visible and fenced by file identity", t => {
  const {flush, cleanup} = environment(t);
  let markdown = null;
  const el = {...node(), dataset: {presentationKey: '["pane","s","a.md","working","head"]', representation: "source", target: "7"},
    querySelector: s => s === ".file-pane-markdown" ? markdown : {}};
  const key = FilePresentation.key(el, "representation");
  FilePresentation.write(key, {representation: "markdown", markdown: {top: 700, left: 3}});
  const requests = [];
  const hook = {...FilePanePresentation, el, pushEventTo(target, event, data) { requests.push({target, event, data}); return Promise.resolve([{status: "fulfilled"}]); }};
  hook.mounted(); cleanup.push(() => hook.destroyed());
  hook.updated(); hook.updated();
  assert.equal(requests.length, 1);
  assert.deepEqual(requests[0], {target: "7", event: "file_pane_restore_representation", data: {id: "markdown", key: el.dataset.presentationKey}});
  assert.equal(el.dataset.restoringRepresentation, "true");
  markdown = node(); markdown.clientHeight = 0; el.dataset.representation = "markdown";
  hook.updated(); flush(); hook.savePresentation();
  assert.equal(FilePresentation.read(key).markdown.top, 700);
  markdown.clientHeight = 300; hook.presentationResize.callback(); flush();
  assert.equal(markdown.scrollTop, 700);
  markdown.scrollTop = 820; document.listeners.visibilitychange();
  assert.equal(FilePresentation.read(key).markdown.top, 820);
  hook.onPresentationClick({target: {closest: () => ({getAttribute: () => "source"})}});
  markdown = null; el.dataset.representation = "source"; hook.updated();
  assert.equal(FilePresentation.read(key).representation, "source");
  assert.equal(requests.length, 1);
});

test("slow Monaco does not flash or overwrite its saved state through a temporary textarea", t => {
  const {hook, fields, display, flush} = pane(t);
  FilePresentation.write(hook.presentationKey, {view: "working", modes: {working: {editor: codeState(200), scroll: {top: 4200}}}});
  hook.loadPresentation(); display(); flush();
  assert.equal(fields.text.style.visibility, "hidden");
  assert.equal(hook.restorePending, true);
  fields.text.scrollTop = 0; hook.savePresentation();
  assert.equal(FilePresentation.read(hook.presentationKey).modes.working.scroll.top, 4200);
  const {api, created} = monaco(); hook.api = api; hook.monacoSettled = true;
  display(); flush();
  assert.equal(created.at(-1).restored.viewState.firstPosition.lineNumber, 200);
  assert.equal(fields.monaco.style.visibility, "");
});

test("preview restores outer scroll only after media load and uses separate source/base positions", t => {
  const {hook, fields, flush, events} = pane(t);
  document.createElement = () => ({...events(), setAttribute() {}});
  hook.switchView("head"); hook.switchView("preview");
  hook.presentation.modes["preview:head"] = {scroll: {top: 220, left: 14}};
  hook.current = {kind: "media", preview: "image", revision: "1"}; hook.display(hook.current);
  flush();
  assert.equal(hook.restorePending, true);
  assert.equal(fields.media.style.visibility, "hidden");
  fields.media.firstElementChild.listeners.load(); flush();
  assert.equal(fields.media.scrollTop, 220);
  assert.equal(fields.media.scrollLeft, 14);
  hook.switchView("working"); hook.switchView("preview");
  hook.current = {kind: "media", preview: "image", revision: "2"}; hook.display(hook.current);
  fields.media.firstElementChild.listeners.load(); flush();
  assert.equal(fields.media.scrollTop, 0);
});
