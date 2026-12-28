const asset = (name) => new URL(`./monaco/${name}`, import.meta.url);
let monacoPromise;

function loadMonaco() {
  if (!monacoPromise) {
    const css = document.createElement("link");
    css.rel = "stylesheet";
    css.href = asset("editor.css");
    const styled = new Promise((resolve, reject) => {
      css.onload = resolve;
      css.onerror = reject;
    });
    document.head.append(css);
    globalThis.MonacoEnvironment = {
      getWorker(_module, label) {
        const worker = {json: "json", css: "css", less: "css", scss: "css", html: "html",
          handlebars: "html", razor: "html", typescript: "ts", javascript: "ts"}[label] || "editor";
        return new Worker(asset(`${worker}.worker.js`), {type: "module"});
      }
    };
    monacoPromise = Promise.all([styled, import(asset("editor.js"))]).then(([, api]) => api);
  }
  return monacoPromise;
}

const lineColumn = (text, offset) => {
  const lines = text.slice(0, offset).split("\n");
  return [lines.length, lines.at(-1).length + 1];
};
const normalize = (text) => text.replace(/^\uFEFF/, "").replace(/\r\n?|\n/g, "\n");
const POLL_MS = 1500;
const MAX_PAGE_HISTORY = 256;

// Presentation only: one bounded, versioned tab-local bucket. Never serialize
// editor models, contributions, drafts, comments, or arbitrary plugin state.
const PRESENTATION_STORE = "h:file-presentation:v1";
const MAX_PRESENTATIONS = 64;
const MAX_METADATA = 24 * 1024;
const MAX_STORE = 512 * 1024;
const MODES = ["working", "head", "diff", "preview:working", "preview:head"];
// A non-security change hint for the displayed chunk, not a file revision.
// Page responses have no snapshot/revision; never persist their text.
const chunkStamp = text => {
  let stamp = 2166136261;
  for (let i = 0; i < text.length; i++) stamp = Math.imul(stamp ^ text.charCodeAt(i), 16777619);
  return stamp >>> 0;
};
const byteOffset = n => Number.isSafeInteger(n) && n >= 0;
const number = (n, fallback = 0) => Number.isFinite(n) && Math.abs(n) <= 1e9 ? n : fallback;
const position = (p) => ({lineNumber: Math.max(1, number(p?.lineNumber, 1)), column: Math.max(1, number(p?.column, 1))});
const scroll = (p) => ({top: Math.max(0, number(p?.top)), left: Math.max(0, number(p?.left))});
function codeState(s) {
  if (!s?.viewState || !Array.isArray(s.cursorState)) return null;
  const v = s.viewState;
  return {
    cursorState: s.cursorState.slice(0, 16).map(c => ({inSelectionMode: c.inSelectionMode === true,
      selectionStart: position(c.selectionStart), position: position(c.position)})),
    viewState: {scrollLeft: number(v.scrollLeft), firstPosition: position(v.firstPosition),
      firstPositionDeltaTop: number(v.firstPositionDeltaTop),
      ...(Number.isFinite(v.scrollTop) ? {scrollTop: number(v.scrollTop)} : {})},
    contributionsState: {}
  };
}
function editorState(s) {
  if (!s) return null;
  if (!s.original || !s.modified) return codeState(s);
  return {original: codeState(s.original), modified: codeState(s.modified), modelState: {
    collapsedRegions: (Array.isArray(s.modelState?.collapsedRegions) ? s.modelState.collapsedRegions : [])
      .slice(0, 128).filter(r => Array.isArray(r?.range) && r.range.length === 2 &&
        r.range[0] <= r.range[1] && r.range.every(n => Number.isInteger(n) && n > 0 && n <= 1e9))
      .map(r => ({range: [...r.range]}))
  }};
}
function metadata(s = {}) {
  const modes = {};
  for (const mode of MODES) {
    if (!s.modes?.[mode]) continue;
    const m = s.modes[mode];
    modes[mode] = {scroll: scroll(m.scroll), editor: editorState(m.editor),
      start: Math.max(0, number(m.start)), end: Math.max(0, number(m.end)),
      ...(byteOffset(m.offset) ? {offset: m.offset,
        pageHistory: (Array.isArray(m.pageHistory) ? m.pageHistory : [])
          .filter(byteOffset).filter(n => n <= m.offset).slice(-MAX_PAGE_HISTORY),
        ...(byteOffset(m.totalBytes) ? {totalBytes: m.totalBytes} : {}),
        ...(Number.isInteger(m.chunkStamp) && m.chunkStamp >= 0 && m.chunkStamp <= 0xffffffff
          ? {chunkStamp: m.chunkStamp} : {})} : {})};
  }
  return {view: ["working", "head", "diff", "preview"].includes(s.view) ? s.view : null,
    wrap: s.wrap !== false, previewSide: s.previewSide === "head" ? "head" : "working", modes,
    representation: s.representation === "markdown" ? "markdown" : "source", markdown: scroll(s.markdown)};
}
function readBucket() {
  const raw = sessionStorage.getItem(PRESENTATION_STORE);
  if (!raw || raw.length > MAX_STORE) return [];
  const entries = JSON.parse(raw);
  return Array.isArray(entries) ? entries.filter(e => Array.isArray(e) && typeof e[0] === "string" &&
    e[0].length <= 4096 && e[1] && typeof e[1] === "object").slice(-MAX_PRESENTATIONS) : [];
}
export const FilePresentation = {
  key(el, role) { return `${el.dataset.presentationKey || el.id}:${role}`; },
  read(key) {
    try { return metadata(readBucket().find(e => e[0] === key)?.[1]); }
    catch { return metadata(); }
  },
  write(key, state) {
    try {
      if (key.length > 4096) return;
      const clean = metadata(state);
      if (JSON.stringify(clean).length > MAX_METADATA) return;
      let bucket;
      try { bucket = readBucket(); } catch { bucket = []; }
      const entries = bucket.filter(e => e[0] !== key).map(([k, v]) => [k, metadata(v)]);
      entries.push([key, clean]);
      while (entries.length > MAX_PRESENTATIONS || JSON.stringify(entries).length > MAX_STORE) entries.shift();
      sessionStorage.setItem(PRESENTATION_STORE, JSON.stringify(entries));
    } catch { /* Private mode, quota and corrupt storage must not block review. */ }
  }
};
const visible = el => !!el && el.getClientRects().length > 0 && el.clientHeight > 0;

// Owns only the server-selected Markdown presentation, not navigation or edits.
export const FilePanePresentation = {
  mounted() {
    this.loadPresentation();
    this.onPresentationClick = event => {
      const button = event.target.closest('[phx-click="file_pane_representation"]');
      if (!button) return;
      this.savePresentation();
      const id = button.getAttribute("phx-value-id");
      this.presentation.representation = id === "markdown" ? "markdown" : "source";
      FilePresentation.write(this.presentationKey, this.presentation);
      // Other registered representations retain their existing server contract.
      this.restoringRepresentation = id === "markdown" || id === "source";
      this.requestedRepresentation = null;
    };
    this.onPresentationScroll = () => this.savePresentation();
    this.onPresentationHide = () => this.savePresentation();
    this.el.addEventListener("click", this.onPresentationClick, true);
    this.el.addEventListener("scroll", this.onPresentationScroll, true);
    window.addEventListener("pagehide", this.onPresentationHide);
    document.addEventListener("visibilitychange", this.onPresentationHide);
    this.presentationTimer = setInterval(() => this.savePresentation(), 2000);
    this.presentationResize = new ResizeObserver(() => {
      if (!visible(this.el)) this.restoringRepresentation = true;
      else this.restoreRepresentationScroll();
    });
    this.presentationResize.observe(this.el);
    this.syncRepresentation();
  },
  loadPresentation() {
    this.presentationKey = FilePresentation.key(this.el, "representation");
    this.presentation = FilePresentation.read(this.presentationKey);
    this.restoringRepresentation = true;
    this.requestedRepresentation = null;
  },
  beforeUpdate() { this.savePresentation(); },
  updated() {
    if (this.presentationKey !== FilePresentation.key(this.el, "representation")) this.loadPresentation();
    if (this.restoringRepresentation) this.syncRepresentation();
    else this.restoreRepresentationScroll();
  },
  disconnected() { this.savePresentation(); this.requestedRepresentation = null; },
  reconnected() { this.restoringRepresentation = true; this.syncRepresentation(); },
  syncRepresentation() {
    const wanted = this.presentation.representation;
    if (wanted !== this.el.dataset.representation &&
        (wanted === "source" || this.el.querySelector('[phx-value-id="markdown"]'))) {
      this.el.dataset.restoringRepresentation = "true";
      const request = `${this.presentationKey}:${wanted}`;
      if (this.requestedRepresentation === request) return;
      this.requestedRepresentation = request;
      // A stale event cannot select a representation for a different file.
      this.pushEventTo(this.el.dataset.target, "file_pane_restore_representation", {
        id: wanted, key: this.el.dataset.presentationKey
      }).then(results => {
        if (!results.some(result => result.status === "fulfilled")) throw new Error("disconnected");
      }).catch(() => {
        if (this.requestedRepresentation !== request) return;
        this.requestedRepresentation = null;
        delete this.el.dataset.restoringRepresentation;
      });
    } else {
      this.requestedRepresentation = null;
      delete this.el.dataset.restoringRepresentation;
      if (wanted === "source") this.restoringRepresentation = false;
      this.restoreRepresentationScroll();
    }
  },
  restoreRepresentationScroll() {
    const node = this.el.querySelector(".file-pane-markdown");
    if (!node || !visible(node)) return;
    if (this.markdownNode !== node) {
      if (this.markdownNode) this.presentationResize?.unobserve(this.markdownNode);
      this.markdownNode = node;
      this.presentationResize?.observe(node);
      this.restoringRepresentation = true;
    }
    if (!this.restoringRepresentation || this.representationFrame) return;
    node.style.visibility = "hidden";
    this.representationFrame = requestAnimationFrame(() => {
      this.representationFrame = null;
      if (this.dead || node !== this.el.querySelector(".file-pane-markdown") || !visible(node)) return;
      node.scrollTop = this.presentation.markdown.top;
      node.scrollLeft = this.presentation.markdown.left;
      node.style.visibility = "";
      this.restoringRepresentation = false;
    });
  },
  savePresentation() {
    const node = this.el.querySelector(".file-pane-markdown");
    if (this.restoringRepresentation || !visible(node) ||
        this.presentationKey !== FilePresentation.key(this.el, "representation")) return;
    this.presentation.markdown = {top: node.scrollTop, left: node.scrollLeft};
    FilePresentation.write(this.presentationKey, this.presentation);
  },
  destroyed() {
    this.savePresentation();
    this.dead = true;
    clearInterval(this.presentationTimer);
    cancelAnimationFrame(this.representationFrame);
    this.presentationResize.disconnect();
    this.el.removeEventListener("click", this.onPresentationClick, true);
    this.el.removeEventListener("scroll", this.onPresentationScroll, true);
    window.removeEventListener("pagehide", this.onPresentationHide);
    document.removeEventListener("visibilitychange", this.onPresentationHide);
  }
};

export const ReviewEditor = {
  mounted() {
    const find = (attr) => this.el.querySelector(`[data-review-${attr}]`);
    this.fields = {
      path: find("path"), status: find("status"), text: find("text"), monaco: find("monaco"),
      media: find("media"), comment: find("comment"), range: find("range"),
      pages: find("pages"), page: find("page")
    };
    this.buttons = Object.fromEntries([...this.el.querySelectorAll("[data-review]")]
      .map((button) => [button.dataset.review, button]));
    this.fields.comment.addEventListener("submit", (event) => this.submitComment(event));
    this.fields.text.addEventListener("input", () => this.changed());
    this.el.addEventListener("click", (event) => {
      const action = event.target.closest("[data-review]")?.dataset.review;
      if (action === "save") this.save();
      else if (action === "select") this.captureSelection();
      else if (action === "reload") this.switchView(this.view, true);
      else if (action === "wrap") this.toggleWrap();
      else if (action === "page-prev") this.page(-1);
      else if (action === "page-next") this.page(1);
      else if (["working", "head", "diff", "preview"].includes(action)) this.switchView(action);
    });
    this.beforeUnload = (event) => {
      if (this.dirty) event.preventDefault();
    };
    window.addEventListener("beforeunload", this.beforeUnload);
    // A working-tree write must not be retried automatically on reconnect.
    this.onNavigate = (event) => {
      const link = event.target.closest("[data-phx-link], [data-review-context]");
      if (link && (this.dirty || this.fields.comment.elements.note.value.trim()) &&
          !window.confirm("Leave this file and discard the unsaved draft?")) {
        event.preventDefault();
        event.stopImmediatePropagation();
      }
    };
    window.addEventListener("click", this.onNavigate, true);
    this.files = {};
    this.pageHistory = [];
    this.wrap = true;
    this.generation = 0;
    this.configure();
    this.loadPresentation();
    this.switchView(this.initialView(), true);
    this.onPresentationSave = () => this.savePresentation();
    this.el.addEventListener("scroll", this.onPresentationSave, true);
    window.addEventListener("pagehide", this.onPresentationSave);
    document.addEventListener("visibilitychange", this.onPresentationSave);
    this.presentationTimer = setInterval(this.onPresentationSave, 2000);
    this.presentationResize = new ResizeObserver(() => {
      if (!visible(this.el)) this.restorePending = true;
      else this.restorePresentation();
    });
    this.presentationResize.observe(this.el);
    loadMonaco().then((api) => {
      if (this.dead) return;
      this.api = api;
      this.monacoSettled = true;
      // Don't replace a textarea the user has already started editing in.
      if (!this.dirty && !this.anchor && this.current) this.display(this.current);
    }).catch(() => {
      // Text review remains available without built assets.
      this.monacoSettled = true;
      this.restorePresentation();
    });
  },

  updated() {
    const nextPath = this.el.dataset.path;
    const nextSource = this.el.dataset.source;
    const changedFile = this.path !== nextPath || this.sources.working !== nextSource ||
      this.presentationKey !== FilePresentation.key(this.el, "editor");

    if (changedFile) {
      if (this.dirty || this.fields.comment.elements.note.value.trim()) {
        // LiveView tracks which file is authoritative for mutations. If the
        // browser retains the old draft, it must first re-select that file.
        if (!window.confirm("Discard the unsaved file or comment draft and open the selected file?")) {
          this.pushEvent("review_open", {path: this.path, deleted: String(this.deleted), changed: String(this.fromChanges)});
          this.updateControls();
          return;
        }
      }
      this.savePresentation();
      this.disposeEditor();
      this.current = null;
      this.view = null;
      this.pending = false;
      this.configure();
      this.loadPresentation();
      this.files = {};
      this.pageHistory = [];
      this.fields.comment.reset();
      this.switchView(this.initialView(), true);
    } else {
      this.configure();
    }
    this.updateControls();
  },

  disconnected() {
    this.savePresentation();
    if (!this.pending) return;
    this.pending = false;
    this.message("Connection lost. Check the file or session before retrying.");
    this.updateControls();
  },

  reconnected() {
    // Only resume reads. Never replay a save or a comment.
    this.restorePresentation();
    if (!this.pending) this.poll(this.generation);
  },

  destroyed() {
    this.savePresentation();
    clearInterval(this.presentationTimer);
    this.presentationResize?.disconnect();
    this.el.removeEventListener("scroll", this.onPresentationSave, true);
    window.removeEventListener("pagehide", this.onPresentationSave);
    document.removeEventListener("visibilitychange", this.onPresentationSave);
    this.dead = true;
    clearTimeout(this.timer);
    this.fetchController?.abort();
    this.disposeEditor();
    window.removeEventListener("beforeunload", this.beforeUnload);
    window.removeEventListener("click", this.onNavigate, true);
  },

  configure() {
    this.path = this.el.dataset.path;
    this.url = this.el.dataset.url;
    this.target = this.el.dataset.target;
    this.sources = {working: this.el.dataset.source, head: this.el.dataset.alternate || null};
    this.pinned = this.sources.working !== "working";
    this.polling = this.el.dataset.poll === "true";
    this.buttons.working.textContent = this.el.dataset.sourceLabel || "Source";
    this.buttons.head.textContent = this.el.dataset.alternateLabel || "Base";
  },

  message(text) { this.fields.status.textContent = text; },

  initialView() {
    this.deleted = this.el.dataset.deleted === "true";
    this.fromChanges = this.el.dataset.changed === "true";
    const saved = this.presentation?.view;
    if (saved && (saved === "working" || saved === "preview" ||
        this.sources.head && (saved !== "head" || this.sources.head !== "empty"))) return saved;
    if (this.deleted && this.sources.head) return "head";
    return this.pinned && this.sources.head && this.fromChanges ? "diff" : "working";
  },

  async switchView(view, discard = false) {
    if (this.pending || (this.dirty && !discard)) {
      this.message("Save or discard your edits before switching views.");
      return;
    }
    this.savePresentation();
    if (view === "preview" && this.view && this.view !== "preview") this.previewSide = this.view === "head" ? "head" : "working";
    this.fetchController?.abort();
    this.view = view;
    this.presentation.view = view;
    this.presentation.previewSide = this.previewSide;
    FilePresentation.write(this.presentationKey, this.presentation);
    this.generation++;
    this.dirty = false;
    this.conflict = false;
    this.anchor = null;
    this.current = null;
    this.displayedFile = null;
    this.files = {};
    this.pageHistory = [];
    this.fields.path.textContent = this.path;
    this.disposeEditor();
    this.hideDocument();
    this.message("Loading file…");
    this.updateControls();
    await this.poll(this.generation);
  },

  async fetchFile(side, signal) {
    const source = this.sources[side];
    if (source === "empty") return {code: "missing", error: "The initial commit has no parent file."};
    const url = new URL(this.url, location.href);
    url.searchParams.set("source", source);
    const previous = this.files[side];
    const headers = previous?.revision ? {"If-None-Match": `"${previous.revision}"`} : {};
    const response = await fetch(url, {headers, signal, credentials: "same-origin", cache: "no-store"});
    if (response.status === 304) return previous;
    if (response.redirected) throw new Error("Sign in again to continue reviewing files.");
    let file = await response.json();
    if (file.code === "too_large" && this.view !== "diff" && this.view !== "preview") {
      // Capture the mode before awaiting; late responses never update metadata.
      const saved = this.presentation.modes[this.modeKey()];
      const offset = byteOffset(saved?.offset) ? saved.offset : 0;
      const readPage = async requested => {
        url.searchParams.set("offset", String(requested));
        const response = await fetch(url, {signal, credentials: "same-origin", cache: "no-store"});
        if (response.redirected) throw new Error("Sign in again to continue reviewing files.");
        return response.json();
      };
      let paged = await readPage(offset);
      if (offset > 0 && (paged.kind !== "text_page" || paged.offset !== offset || !paged.text ||
          byteOffset(saved?.totalBytes) && byteOffset(paged.total_bytes) && saved.totalBytes !== paged.total_bytes ||
          Number.isInteger(saved?.chunkStamp) && saved.chunkStamp !== chunkStamp(paged.text))) {
        paged = {...await readPage(0), resetPagePresentation: true};
      }
      if (paged.kind === "text_page") file = paged;
    }
    return file;
  },

  async poll(generation) {
    clearTimeout(this.timer);
    const controller = new AbortController();
    this.fetchController = controller;
    try {
      if (this.pending || document.hidden && this.current) return;
      const sources = this.view === "diff" ? ["head", "working"] : [this.fileSide()];
      const files = await Promise.all(sources.map((source) => this.fetchFile(source, controller.signal)));
      if (generation !== this.generation || this.dead || this.pending) return;
      const [first, second] = files;
      const current = second || first;
      const key = JSON.stringify(files.map((file) => file.revision || `${file.kind}:${file.offset}:${file.next_offset}` || file.error));
      const changed = this.currentKey !== key || !this.current;
      if (this.dirty) {
        const conflict = current.revision !== this.base?.revision;
        if (conflict !== this.conflict) {
          this.conflict = conflict;
          this.message(conflict ? "File changed on disk. Your draft was kept; discard it to reload." : "Unsaved edits.");
          this.updateControls();
        }
        return;
      }
      if (!changed) return;
      this.currentKey = key;
      this.current = current;
      sources.forEach((source, i) => { this.files[source] = files[i]; });
      this.anchor = null;
      this.display(current);
    } catch (error) {
      if (error.name !== "AbortError" && generation === this.generation && !this.dead) {
        this.message(error.message || "Could not load file. Retrying…");
      }
    } finally {
      if (generation === this.generation && !this.dead && this.polling && this.current?.kind !== "text_page" && !this.current?.error) {
        this.timer = setTimeout(() => this.poll(generation), POLL_MS);
      }
    }
  },

  disposeEditor() {
    cancelAnimationFrame(this.restoreFrame);
    this.restoreFrame = null;
    this.restorePending = false;
    this.diffReady = false;
    this.editorSubscriptions?.forEach(subscription => subscription.dispose());
    this.editorSubscriptions = [];
    this.editor?.dispose();
    this.editor = null;
    this.highlight = null;
    this.models?.forEach((model) => model.dispose());
    this.models = [];
  },

  hideDocument() {
    this.mediaWaiting = false;
    this.fields.text.hidden = true;
    this.fields.monaco.hidden = true;
    this.fields.media.hidden = true;
    this.fields.media.replaceChildren();
  },

  display(file) {
    const openDiff = this.view === "diff";
    // `current` may already be the incoming response. Capture the old viewport
    // against the document actually on screen, then reconcile the new chunk.
    this.savePresentation();
    const mode = this.modeKey();
    const saved = this.presentation.modes[mode];
    const paged = file.kind === "text_page";
    const stamp = paged ? chunkStamp(file.text) : null;
    const samePage = paged && saved?.offset === file.offset && !file.resetPagePresentation &&
      !(byteOffset(saved.totalBytes) && byteOffset(file.total_bytes) && saved.totalBytes !== file.total_bytes) &&
      !(Number.isInteger(saved.chunkStamp) && saved.chunkStamp !== stamp);
    if (paged && !samePage || !paged && byteOffset(saved?.offset)) {
      delete this.presentation.modes[mode];
      if (file.resetPagePresentation || !paged) this.pageHistory = [];
      FilePresentation.write(this.presentationKey, this.presentation);
    }
    if (samePage && !this.pageHistory.length) this.pageHistory = [...(saved.pageHistory || [])];
    this.displayedFile = file;
    this.displayedChunkStamp = stamp;
    const hadFocus = !openDiff && this.editor?.hasTextFocus();
    this.disposeEditor();
    this.hideDocument();
    this.base = null;
    this.message("");
    // Missing HEAD for new files; missing worktree version for deletions.
    if (openDiff) {
      const head = this.files.head;
      if ((head.kind === "text" && (file.kind === "text" || file.code === "missing")) ||
          (head.code === "missing" && file.kind === "text")) this.displayDiff(file);
      else this.message(head.code === "unavailable" || head.code === "too_large" ? head.error :
        file.code === "unavailable" || file.code === "too_large" ? file.error : "Diffs are available for text files only.");
    } else if (file.error) {
      this.message(file.error);
    } else if (this.view === "preview" || file.kind === "media") {
      if (file.preview) this.preview(file);
      else this.message("No preview is available for this file.");
    } else if (file.kind === "text" || file.kind === "text_page") {
      const paged = file.kind === "text_page";
      this.base = paged ? null : file;
      if (paged) {
        this.recordPageOffset(file.offset);
        this.presentation.modes[mode] = {...this.presentation.modes[mode], offset: file.offset,
          pageHistory: [...this.pageHistory], totalBytes: file.total_bytes, chunkStamp: stamp};
        FilePresentation.write(this.presentationKey, this.presentation);
        this.message("Large file shown in read-only chunks.");
      }
      if (this.api) {
        this.fields.monaco.hidden = false;
        const model = this.model(file.text);
        this.editor = this.api.editor.create(this.fields.monaco, {
          model, readOnly: !this.editable(), automaticLayout: true, minimap: {enabled: false},
          wordWrap: this.wrap ? "on" : "off",
          theme: this.theme(), ariaLabel: `File text: ${this.path}`, links: false
        });

        if (hadFocus) this.editor.focus();
        this.highlight = this.editor.createDecorationsCollection();
        this.editor.onDidChangeModelContent(() => this.changed());
      } else {
        const text = this.fields.text;
        text.value = normalize(file.text);
        text.readOnly = !this.editable();
        text.wrap = this.wrap ? "soft" : "off";
        text.hidden = false;

      }
    }
    this.restorePending = true;
    if (this.editor) {
      const editors = openDiff ? [this.editor.getOriginalEditor(), this.editor.getModifiedEditor()] : [this.editor];
      for (const editor of editors) {
        this.editorSubscriptions.push(editor.onDidScrollChange(() => this.savePresentation()));
        this.editorSubscriptions.push(editor.onDidChangeCursorSelection(() => this.savePresentation()));
      }
    }
    this.restorePresentation();
    this.updateControls();
  },

  loadPresentation() {
    this.presentationKey = FilePresentation.key(this.el, "editor");
    this.presentation = FilePresentation.read(this.presentationKey);
    this.wrap = this.presentation.wrap;
    this.previewSide = this.presentation.previewSide;
  },

  modeKey() { return this.view === "preview" ? `preview:${this.fileSide()}` : this.view; },

  savePresentation() {
    if (!this.presentation || !this.view) return;
    this.presentation.view = this.view;
    this.presentation.wrap = this.wrap;
    this.presentation.previewSide = this.previewSide;
    // Hidden/zero-sized layouts and pending renders must never replace a good
    // position with the temporary origin (including slow diff computation).
    if (this.current && !this.restorePending && visible(this.el)) {
      const mode = this.modeKey();
      const old = {...this.presentation.modes[mode]};
      if (this.displayedFile?.kind === "text_page") {
        old.offset = this.displayedFile.offset;
        old.pageHistory = [...this.pageHistory];
        old.totalBytes = this.displayedFile.total_bytes;
        old.chunkStamp = this.displayedChunkStamp;
      }
      if (this.editor && visible(this.fields.monaco) && (this.view !== "diff" || this.diffReady)) {
        const scroller = this.view === "diff" ? this.editor.getModifiedEditor() : this.editor;
        this.presentation.modes[mode] = {...old, editor: editorState(this.editor.saveViewState()),
          scroll: {top: scroller.getScrollTop?.() || 0, left: scroller.getScrollLeft?.() || 0}};
      } else {
        const node = !this.fields.text.hidden ? this.fields.text : this.fields.media;
        if (visible(node)) this.presentation.modes[mode] = {...old,
          scroll: {top: node.scrollTop, left: node.scrollLeft},
          start: node.selectionStart, end: node.selectionEnd};
      }
    }
    FilePresentation.write(this.presentationKey, this.presentation);
  },

  restorePresentation() {
    if (!this.restorePending || this.restoreFrame || this.dead || !visible(this.el)) return;
    const node = this.editor ? this.fields.monaco : !this.fields.text.hidden ? this.fields.text : this.fields.media;
    if (!visible(node)) return;
    node.style.visibility = "hidden";
    if (this.view === "diff" && !this.diffReady || this.mediaWaiting ||
        !this.api && !this.monacoSettled && this.presentation.modes[this.modeKey()]?.editor) return;
    this.restoreFrame = requestAnimationFrame(() => {
      this.restoreFrame = null;
      if (this.dead || !visible(node)) return;
      const saved = this.presentation.modes[this.modeKey()];
      try {
        if (this.editor) {
          this.editor.layout();
          if (saved?.editor) this.editor.restoreViewState(saved.editor);
          else if (saved?.scroll && this.view !== "diff") {
            this.editor.setScrollPosition({scrollTop: saved.scroll.top, scrollLeft: saved.scroll.left});
          }
        } else {
          if (node === this.fields.text) node.setSelectionRange(saved?.start || 0, saved?.end || 0);
          node.scrollTop = saved?.scroll?.top || 0;
          node.scrollLeft = saved?.scroll?.left || 0;
        }
      } catch { /* Old or incompatible Monaco state is optional presentation. */ }
      if (this.view === "diff" && saved?.editor) {
        // Restoring collapsed regions changes view zones. Let that layout settle
        // before restoring the two scroll anchors again and revealing the diff.
        this.restoreFrame = requestAnimationFrame(() => {
          this.restoreFrame = null;
          if (this.dead || !visible(node)) return;
          try { this.editor.restoreViewState(saved.editor); } catch { /* Optional state. */ }
          node.style.visibility = "";
          this.restorePending = false;
        });
      } else {
        node.style.visibility = "";
        this.restorePending = false;
      }
    });
  },

  recordPageOffset(offset) {
    if (typeof offset !== "number") return;
    const index = this.pageHistory.indexOf(offset);
    if (index >= 0) {
      this.pageHistory = this.pageHistory.slice(0, index + 1);
      return;
    }
    this.pageHistory.push(offset);
    if (this.pageHistory.length > MAX_PAGE_HISTORY) {
      this.pageHistory = this.pageHistory.slice(-MAX_PAGE_HISTORY);
    }
  },

  model(text, name = this.path) {
    const model = this.api.editor.createModel(text, undefined, this.api.Uri.from({scheme: "review", path: `/${name}`}));
    this.models.push(model);
    return model;
  },

  theme() { return matchMedia("(prefers-color-scheme: dark)").matches ? "vs-dark" : "vs"; },

  displayDiff(file) {
    const head = this.files.head;
    const original = head?.text || "";
    const modified = file.text || "";
    if (!this.api) {
      this.message(this.pinned ? "The diff viewer needs Monaco. Open Source or Base instead." :
        "The diff viewer needs Monaco. Working file and HEAD can still be viewed separately.");
      return;
    }
    this.fields.monaco.hidden = false;
    this.fields.monaco.style.visibility = "hidden";
    this.editor = this.api.editor.createDiffEditor(this.fields.monaco, {
      renderSideBySide: false,
      hideUnchangedRegions: {enabled: true, contextLineCount: 3},
      ignoreTrimWhitespace: false,
      wordWrap: this.wrap ? "on" : "off",
      diffWordWrap: this.wrap ? "on" : "off",
      readOnly: true, originalEditable: false, automaticLayout: true,
      minimap: {enabled: false}, theme: this.theme(), links: false
    });
    this.editorSubscriptions.push(this.editor.onDidUpdateDiff(() => {
      this.diffReady = true;
      this.restorePresentation();
    }));
    this.editor.setModel({original: this.model(original, `base/${this.path}`), modified: this.model(modified)});
    const comparison = this.sources.head === "empty" ? "Compare empty tree → initial commit." :
      this.pinned ? "Compare first parent → selected commit." : "Compare HEAD → working file.";
    this.message(`${comparison} To comment, select text in ${this.pinned ? "a file view" : "Working file or HEAD"}.`);
  },

  fileSide() {
    return this.view === "head" || this.view === "preview" && this.previewSide === "head" ? "head" : "working";
  },

  preview(file) {
    const url = new URL(this.url, location.href);
    url.searchParams.set("source", this.sources[this.fileSide()]);
    url.searchParams.set("preview", "1");
    url.searchParams.set("rev", file.revision);
    const tag = {html: "iframe", image: "img", audio: "audio", video: "video"}[file.preview];
    if (!tag) return;
    const media = document.createElement(tag);
    const generation = this.generation;
    this.mediaWaiting = true;
    const ready = () => {
      if (this.dead || generation !== this.generation || this.fields.media.firstElementChild !== media) return;
      this.mediaWaiting = false;
      this.restorePresentation();
    };
    media.addEventListener(tag === "audio" || tag === "video" ? "loadedmetadata" : "load", ready, {once: true});
    media.addEventListener("error", ready, {once: true});
    if (tag === "iframe") {
      media.title = "Sandboxed HTML preview";
      media.setAttribute("sandbox", "");
    } else if (tag === "img") media.alt = this.path;
    else media.controls = true;
    media.src = url.href;
    this.fields.media.replaceChildren(media);
    this.fields.media.hidden = false;
  },

  editable() {
    return this.view === "working" && !this.pinned && this.el.dataset.readonly !== "true" &&
      this.base?.kind === "text";
  },

  text() {
    if (this.editor) return this.editor.getModel().getValue(undefined, true);
    const raw = this.base.text;
    const eol = raw.includes("\r\n") ? "\r\n" : raw.includes("\r") && !raw.includes("\n") ? "\r" : "\n";
    return (raw.startsWith("\uFEFF") ? "\uFEFF" : "") + this.fields.text.value.replaceAll("\n", eol);
  },

  changed() {
    if (!this.base) return;
    this.dirty = normalize(this.text()) !== normalize(this.base.text);
    if (this.dirty) {
      this.anchor = null;
      this.highlight?.clear();
    }
    if (!this.dirty && this.conflict) return this.switchView(this.view, true);
    this.message(this.conflict ? "File changed on disk. Your draft was kept; discard it to reload." : this.dirty ? "Unsaved edits." : "");
    this.updateControls();
  },

  toggleWrap() {
    this.wrap = !this.wrap;
    const mode = this.wrap ? "on" : "off";
    this.editor?.updateOptions({wordWrap: mode, diffWordWrap: mode});
    this.fields.text.wrap = this.wrap ? "soft" : "off";
    this.savePresentation();
    this.updateControls();
  },

  async page(direction) {
    if (this.pending || this.restorePending || this.current?.kind !== "text_page") return;
    const currentIndex = this.pageHistory.indexOf(this.current.offset);
    const offset = direction > 0
      ? this.current.next_offset
      : (currentIndex > 0 ? this.pageHistory[currentIndex - 1] : null);
    if (offset == null) return;
    const generation = this.generation;
    this.savePresentation();
    this.pending = true;
    this.updateControls();
    const controller = new AbortController();
    this.fetchController?.abort();
    this.fetchController = controller;
    try {
      const url = new URL(this.url, location.href);
      url.searchParams.set("source", this.sources[this.fileSide()]);
      url.searchParams.set("offset", String(offset));
      const response = await fetch(url, {signal: controller.signal, credentials: "same-origin", cache: "no-store"});
      if (response.redirected) throw new Error("Sign in again to continue reviewing files.");
      const file = await response.json();
      if (generation !== this.generation || this.dead) return;
      if (file.kind !== "text_page") throw new Error(file.error || "Could not load this chunk.");
      this.current = file;
      this.currentKey = JSON.stringify([`${file.kind}:${file.offset}:${file.next_offset}`]);
      this.display(file);
    } catch (error) {
      if (error.name !== "AbortError" && generation === this.generation && !this.dead) {
        this.message(error.message || "Could not load this chunk.");
      }
    } finally {
      if (generation === this.generation && !this.dead) {
        this.pending = false;
        this.updateControls();
      }
    }
  },

  updateControls() {
    const matched = this.path === this.el.dataset.path;
    if (this.base && !this.pending) {
      if (this.editor) this.editor.updateOptions({readOnly: !this.editable()});
      else this.fields.text.readOnly = !this.editable();
    }
    this.buttons.working.hidden = !this.sources.head || this.el.dataset.git === "false";
    this.buttons.save.disabled = !matched || !this.editable() || !this.dirty || this.conflict || this.pending;
    this.buttons.save.hidden = this.pinned || this.el.dataset.readonly === "true";
    this.buttons.reload.hidden = !this.dirty;
    this.buttons.head.hidden = this.el.dataset.git === "false" || !this.sources.head || this.sources.head === "empty";
    this.buttons.diff.hidden = this.el.dataset.git === "false" || !this.sources.head;
    this.buttons.preview.hidden = this.view === "diff" || !this.current?.preview;
    this.buttons.wrap.hidden = this.view === "preview" || this.current?.kind === "media";
    this.buttons.wrap.setAttribute("aria-pressed", String(this.wrap));

    const paged = this.current?.kind === "text_page";
    this.fields.pages.hidden = !paged;
    if (paged) {
      const length = new TextEncoder().encode(this.current.text).length;
      const start = length > 0 ? this.current.offset + 1 : this.current.offset;
      const finish = this.current.offset + length;
      const total = typeof this.current.total_bytes === "number" ? ` / ${this.current.total_bytes}` : "";
      this.fields.page.textContent = `Bytes ${start}–${finish}${total}`;
      const currentIndex = this.pageHistory.indexOf(this.current.offset);
      this.buttons["page-prev"].disabled = currentIndex <= 0 || this.pending;
      this.buttons["page-next"].disabled = this.current.next_offset == null || this.pending;
    }

    const comment = this.fields.comment;
    comment.hidden = !this.base || this.el.dataset.readonly === "true";
    comment.classList.toggle("has-selection", Boolean(this.anchor || comment.elements.note.value.trim()));
    this.buttons.select.disabled = this.dirty || this.pending;
    this.fields.range.textContent = this.anchor ? `Lines ${this.anchor.range[0]}–${this.anchor.range[2]}` : "Select a passage in the saved file.";
    for (const button of this.fields.comment.querySelectorAll('[type="submit"]')) {
      button.disabled = !matched || !this.anchor || this.pending;
    }
    for (const tab of ["working", "head", "diff", "preview"]) {
      this.buttons[tab].setAttribute("aria-pressed", String(this.view === tab));
    }
  },

  captureSelection() {
    if (!this.base || this.dirty) return;
    let range;
    if (this.editor) {
      const r = this.editor.getSelection();
      if (r && !r.isEmpty()) range = [r.startLineNumber, r.startColumn, r.endLineNumber, r.endColumn];
    } else {
      const {value, selectionStart, selectionEnd} = this.fields.text;
      if (selectionStart !== selectionEnd) range = [...lineColumn(value, selectionStart), ...lineColumn(value, selectionEnd)];
    }
    if (!range) {
      this.message("Select text in the editor first.");
      return;
    }
    this.anchor = {range, revision: this.base.revision, source: this.sources[this.view], request_id: crypto.randomUUID()};
    if (this.editor) {
      this.highlight.set([{
        range: new this.api.Range(...range), options: {className: "review-highlight"}
      }]);
    }
    this.updateControls();
    this.fields.comment.elements.note.focus();
  },

  send(event, data, onSuccess) {
    const path = this.path;
    const generation = this.generation;
    this.pending = true;
    this.updateControls();
    const request = this.target
      ? this.pushEventTo(this.target, event, {...data, path}).then((results) => {
          const settled = results.find((result) => result.status === "fulfilled");
          if (!settled) throw new Error("disconnected");
          return settled.value.reply;
        })
      : this.pushEvent(event, {...data, path});

    request.then((reply) => {
      if (this.dead || generation !== this.generation || this.path !== path) return;
      this.pending = false;
      if (reply?.ok) onSuccess(reply.result);
      else {
        if (reply?.code === "file_changed" && this.dirty) this.conflict = true;
        this.message(reply?.error || "The request failed. Check the file or session before retrying.");
      }
      this.updateControls();
    }, () => {
      if (generation === this.generation) this.disconnected();
    });
  },

  save() {
    if (this.buttons.save.disabled) return;
    const text = this.text();
    if (new TextEncoder().encode(text).length > 512 * 1024) {
      this.message("File exceeds the 512 KiB edit limit.");
      return;
    }
    this.send("file_pane_save", {revision: this.base.revision, text}, (revision) => {
      this.base = {...this.base, text, revision};
      this.files.working = this.base;
      this.current = this.base;
      this.currentKey = JSON.stringify([revision]);
      this.dirty = normalize(this.text()) !== normalize(text);
      this.message(this.dirty ? "File saved; there are newer unsaved edits." : "File saved.");
    });
  },

  submitComment(event) {
    event.preventDefault();
    if (!this.anchor || this.dirty || this.pending || this.path !== this.el.dataset.path) return;
    const action = event.submitter?.value || "save";
    this.send("file_pane_comment", {...this.anchor, note: this.fields.comment.elements.note.value, action}, () => {
      this.fields.comment.reset();
      this.anchor = null;
      this.highlight?.clear();
      this.message(action === "ask" ? "Comment sent to the agent." : "Comment saved to the session.");
    });
  }
};
