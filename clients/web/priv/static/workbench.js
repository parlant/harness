// Pane width is local to this browser tab, not part of a session's history.
export const PaneSplitter = {
  mounted() {
    const el = this.el, pane = el.parentElement, key = `hweb:width:${pane.id}`;
    const resize = width => {
      this.width = Math.max(200, Math.min(440, Math.round(width)));
      pane.style.setProperty("--sidebar-width", `${this.width}px`);
      el.setAttribute("aria-valuenow", this.width);
    };
    const save = () => { try { sessionStorage.setItem(key, this.width); } catch {} };
    resize(272);
    try { const saved = Number(sessionStorage.getItem(key)); if (saved) resize(saved); } catch {}
    el.onpointerdown = e => { if (e.button === 0) el.setPointerCapture(e.pointerId); };
    el.onpointermove = e => {
      if (el.hasPointerCapture(e.pointerId)) resize(e.clientX - pane.getBoundingClientRect().left);
    };
    el.onlostpointercapture = save;
    el.onkeydown = e => {
      const width = {ArrowLeft: this.width - 16, ArrowRight: this.width + 16, Home: 200, End: 440}[e.key];
      if (width) { e.preventDefault(); resize(width); save(); }
    };
    this.restore = () => resize(this.width);

    // On narrow screens the browser is a drawer, not a second scrolling row.
    const toggle = document.getElementById(el.dataset.drawer);
    if (!toggle) return;
    const sidebar = document.getElementById(toggle.getAttribute("aria-controls"));
    const narrow = matchMedia("(max-width: 860px)");
    const controller = this.drawerEvents = new AbortController();
    const {signal} = controller;
    let open = !pane.querySelector("[data-file-pane]");
    const render = () => {
      const showing = narrow.matches && open;
      pane.toggleAttribute("data-drawer-open", showing);
      toggle.setAttribute("aria-expanded", String(showing));
    };
    const setOpen = (value, returnFocus = false) => {
      open = value;
      render();
      if (value && narrow.matches) sidebar.querySelector("button")?.focus({preventScroll: true});
      else if (returnFocus) toggle.focus({preventScroll: true});
    };
    toggle.addEventListener("click", () => setOpen(!open), {signal});
    narrow.addEventListener("change", () => setOpen(false), {signal});
    pane.addEventListener("click", event => {
      if (event.target.closest("[data-open-review-browser]")) setOpen(true);
      if (narrow.matches && event.target.closest('[phx-click="review_open"]')) setOpen(false, true);
    }, {signal});
    window.addEventListener("keydown", event => {
      if (open && narrow.matches && event.key === "Escape" && !event.defaultPrevented) {
        if (document.querySelector("dialog[open], #app-menu:popover-open")) return;
        event.preventDefault();
        setOpen(false, true);
      }
    }, {signal});
    this.renderDrawer = render;
    render();
  },
  updated() { this.restore(); this.renderDrawer?.(); },
  destroyed() { this.drawerEvents?.abort(); }
};

// Follow streaming output only while the reader is at the end.
export const FollowTranscript = {
  mounted() {
    const scroller = this.el;
    const button =
      scroller.parentElement?.querySelector("[data-jump-latest], #jump-latest") ||
      document.getElementById("jump-latest");
    let follow = true, liveDisclosure = null, liveActivityKey = null;
    const conversation = () => `${scroller.dataset.sessionId}:${scroller.dataset.conversationId}`;
    let scope = conversation();
    const updateButton = () => { if (button) button.hidden = follow; };
    const atEnd = () => scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop < 32;
    const sync = () => { if (follow) scroller.scrollTop = scroller.scrollHeight; updateButton(); };
    if (button) button.onclick = () => { follow = true; sync(); };
    scroller.onscroll = () => {
      follow = atEnd() && (follow || !scroller.querySelector(".activity-line > details[open], .entry-compaction > details[open]"));
      updateButton();
    };

    // Opening tools or a compaction summary pauses following while reading.
    this.onActivityClick = event => {
      const details = event.target.closest(".activity-line > details > summary, .entry-compaction > details > summary")?.parentElement;
      if (!details || details.open || event.defaultPrevented) return;
      follow = false;
      if (details.parentElement.id === "live-activity") {
        liveDisclosure = details;
        liveActivityKey = details.parentElement.dataset.activityKey;
      }
      updateButton();
    };
    scroller.addEventListener("click", this.onActivityClick);

    // Carry the live group's disclosure over when the row moves into the stream.
    this.activityObserver = new MutationObserver(() => {
      const nextScope = conversation();
      if (scope !== nextScope) {
        scope = nextScope;
        liveDisclosure = null;
        liveActivityKey = null;
      } else if (liveDisclosure) {
        const retained = scroller.contains(liveDisclosure);
        const nextKey = retained ? liveDisclosure.parentElement.dataset.activityKey : null;
        const replacement = liveActivityKey &&
          document.getElementById(`entry-activity-${liveActivityKey}-details`);
        const moved = replacement && scroller.contains(replacement);
        if (retained && (nextKey === liveActivityKey || !moved)) {
          // Ephemeral calls may acquire a durable key without closing the group.
          liveActivityKey = nextKey;
        } else if (liveDisclosure.open && liveActivityKey) {
          if (moved) {
            replacement.open = true;
            // LiveView can reuse this node for the next group in the same patch.
            if (retained) liveDisclosure.open = false;
            const row = replacement.getBoundingClientRect();
            const viewport = scroller.getBoundingClientRect();
            if (!follow && row.top >= viewport.top && row.top < viewport.bottom &&
                row.bottom > viewport.bottom && row.height < viewport.height) {
              scroller.scrollTop += Math.ceil(row.bottom - viewport.bottom);
            }
            liveDisclosure = null;
          }
        } else {
          liveDisclosure = null;
        }
      }
    });
    this.activityObserver.observe(scroller, {
      childList: true, subtree: true, attributes: true,
      attributeFilter: ["data-activity-key", "data-session-id", "data-conversation-id"]
    });

    // Changes to the composer, viewport, transcript or images can move the end.
    this.observer = new ResizeObserver(sync);
    this.observer.observe(scroller);
    this.observer.observe(scroller.firstElementChild);
    sync();
  },
  destroyed() {
    this.el.removeEventListener("click", this.onActivityClick);
    this.activityObserver.disconnect();
    this.observer.disconnect();
  }
};

// Desktop keyboard navigation for /inbox: j/k/arrows move across rows,
// n/p cycle through attention rows without intercepting Tab between controls.
export const InboxBrowser = {
  mounted() {
    this.selectedRowId = null;

    const rowSelector = "a[data-inbox-row='true']";
    const getRows = () => Array.from(this.el.querySelectorAll(rowSelector));

    const isEditable = target => {
      if (!target) return false;
      const tag = target.tagName;
      return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || target.isContentEditable;
    };

    this.applySelection = (rows, scrollIntoView = false) => {
      let activeRow = null;
      if (this.selectedRowId) {
        activeRow = rows.find(r => r.dataset.inboxRowId === this.selectedRowId) || null;
      }
      if (!activeRow && rows.length > 0) {
        activeRow = rows[0];
        this.selectedRowId = activeRow.dataset.inboxRowId;
      }
      for (const row of rows) {
        const selected = row === activeRow;
        row.classList.toggle("is-selected", selected);
        row.setAttribute("aria-current", selected ? "true" : "false");
      }
      if (activeRow && scrollIntoView) {
        activeRow.scrollIntoView({block: "nearest"});
      }
      return activeRow;
    };

    const move = (rows, delta, target) => {
      if (rows.length === 0) return;
      const currentIdx = rows.findIndex(r => r.dataset.inboxRowId === this.selectedRowId);
      const nextIdx =
        currentIdx === -1
          ? (delta > 0 ? 0 : rows.length - 1)
          : (currentIdx + delta + rows.length) % rows.length;
      this.selectedRowId = rows[nextIdx].dataset.inboxRowId;
      const selected = this.applySelection(getRows(), true);
      if (target?.matches?.(rowSelector)) selected?.focus({preventScroll: true});
    };

    this.onKeydown = event => {
      if (event.defaultPrevented || event.metaKey || event.ctrlKey || event.altKey) return;
      if (document.querySelector("dialog[open], .app-menu:popover-open") || isEditable(event.target)) return;

      if (event.key === "j" || event.key === "ArrowDown") {
        event.preventDefault();
        move(getRows(), 1, event.target);
      } else if (event.key === "k" || event.key === "ArrowUp") {
        event.preventDefault();
        move(getRows(), -1, event.target);
      } else if (event.key === "n" || event.key === "p") {
        const attentionRows = getRows().filter(r => r.dataset.attentionTarget === "true");
        if (attentionRows.length > 0) {
          event.preventDefault();
          move(attentionRows, event.key === "p" ? -1 : 1, event.target);
        }
      } else if (event.key === "Enter") {
        if (event.target?.closest?.("button, a")) return;
        const rows = getRows();
        const selected = this.applySelection(rows, false);
        if (selected && event.target !== selected) {
          event.preventDefault();
          selected.click();
        }
      }
    };

    this.onRowInteraction = event => {
      const row = event.target?.closest?.(rowSelector);
      if (row && this.el.contains(row)) {
        this.selectedRowId = row.dataset.inboxRowId;
        this.applySelection(getRows(), false);
      }
    };

    window.addEventListener("keydown", this.onKeydown);
    this.el.addEventListener("pointerover", this.onRowInteraction);
    this.el.addEventListener("focusin", this.onRowInteraction);
    this.applySelection(getRows(), false);
  },

  updated() {
    const rows = Array.from(this.el.querySelectorAll("a[data-inbox-row='true']"));
    this.applySelection(rows, false);
  },

  destroyed() {
    if (this.onKeydown) window.removeEventListener("keydown", this.onKeydown);
    if (this.onRowInteraction) {
      this.el.removeEventListener("pointerover", this.onRowInteraction);
      this.el.removeEventListener("focusin", this.onRowInteraction);
    }
  }
};

export const WORKBENCH_MIN_RATIO = 0.15;
export const WORKBENCH_MAX_RATIO = 0.85;
export const WORKBENCH_MIN_FLOAT_W = 240;
export const WORKBENCH_MIN_FLOAT_H = 180;
export const WORKBENCH_MAX_FLOAT_W = 4000;
export const WORKBENCH_MAX_FLOAT_H = 4000;

export function computeRectProximity(clientX, clientY, rect, radius = 10) {
  if (!Number.isFinite(clientX) || !Number.isFinite(clientY) || !rect) return 0;
  if (rect.width <= 0 || rect.height <= 0) return 0;
  const dx = Math.max(rect.left - clientX, 0, clientX - rect.right);
  const dy = Math.max(rect.top - clientY, 0, clientY - rect.bottom);
  const dist = Math.hypot(dx, dy);
  if (dist === 0) return 1;
  if (dist >= radius) return 0;
  return Math.round(((radius - dist) / radius) * 1000) / 1000;
}

export const WorkbenchHeaderProximity = {
  mounted() {
    const el = this.el;
    let rafId = null;
    let lastX = Infinity;
    let lastY = Infinity;

    const getHeaders = () => Array.from(el.querySelectorAll?.(".wb-pane-header") || []);

    const applyHeader = (header, p) => {
      header.style?.setProperty?.("--header-proximity", String(p));
      header.toggleAttribute?.("data-header-interactive", p > 0.05);
    };

    const measureAndApply = () => {
      rafId = null;
      for (const header of getHeaders()) {
        const rect = header.getBoundingClientRect?.();
        applyHeader(header, computeRectProximity(lastX, lastY, rect, 10));
      }
    };

    const schedule = () => {
      if (rafId !== null) return;
      if (typeof globalThis.requestAnimationFrame === "function") {
        let ranSync = false;
        const id = globalThis.requestAnimationFrame(() => {
          ranSync = true;
          rafId = null;
          measureAndApply();
        });
        rafId = ranSync ? null : id;
      } else {
        measureAndApply();
      }
    };

    this.onPointerMove = (e) => {
      if (e.pointerType === "touch") return;
      lastX = e.clientX;
      lastY = e.clientY;
      schedule();
    };

    this.onPointerLeave = () => {
      if (rafId !== null && typeof globalThis.cancelAnimationFrame === "function") {
        globalThis.cancelAnimationFrame(rafId);
        rafId = null;
      }
      lastX = Infinity;
      lastY = Infinity;
      for (const header of getHeaders()) {
        applyHeader(header, 0);
      }
    };

    this.cancelPendingRaf = () => {
      if (rafId !== null && typeof globalThis.cancelAnimationFrame === "function") {
        globalThis.cancelAnimationFrame(rafId);
        rafId = null;
      }
    };

    this.refreshHeaders = () => {
      if (Number.isFinite(lastX) && Number.isFinite(lastY)) schedule();
    };

    globalThis.window?.addEventListener?.("pointermove", this.onPointerMove, { passive: true });
    globalThis.document?.documentElement?.addEventListener?.("pointerleave", this.onPointerLeave);
  },

  updated() {
    this.refreshHeaders?.();
  },

  destroyed() {
    this.cancelPendingRaf?.();
    globalThis.window?.removeEventListener?.("pointermove", this.onPointerMove);
    globalThis.document?.documentElement?.removeEventListener?.("pointerleave", this.onPointerLeave);
  }
};

export function clampSplitRatio(ratio) {
  const num = Number(ratio);
  if (!Number.isFinite(num)) return 0.5;
  const clamped = Math.max(WORKBENCH_MIN_RATIO, Math.min(WORKBENCH_MAX_RATIO, num));
  return Math.round(clamped * 10000) / 10000;
}

export function detectDropZone(clientX, clientY, rect, headerBottom = null) {
  if (!rect || rect.width <= 0 || rect.height <= 0) return "tab";
  if ((headerBottom !== null && clientY <= headerBottom) || clientY - rect.top <= 34) {
    return "tab";
  }
  const relX = (clientX - rect.left) / rect.width;
  const relY = (clientY - rect.top) / rect.height;
  if (relX < 0.22) return "left";
  if (relX > 0.78) return "right";
  if (relY < 0.22) return "top";
  if (relY > 0.78) return "bottom";
  return "tab";
}

export function clampFloatingGeometry(geom, viewport) {
  const vw = Math.max(WORKBENCH_MIN_FLOAT_W, Number(viewport?.width) || 1280);
  const vh = Math.max(WORKBENCH_MIN_FLOAT_H, Number(viewport?.height) || 800);
  const w = Math.max(
    WORKBENCH_MIN_FLOAT_W,
    Math.min(Math.min(WORKBENCH_MAX_FLOAT_W, vw), Math.round(Number(geom?.w) || 640))
  );
  const h = Math.max(
    WORKBENCH_MIN_FLOAT_H,
    Math.min(Math.min(WORKBENCH_MAX_FLOAT_H, vh), Math.round(Number(geom?.h) || 480))
  );
  const maxX = Math.max(0, vw - Math.min(w, 120));
  const maxY = Math.max(0, vh - Math.min(h, 64));
  const x = Math.max(0, Math.min(maxX, Math.round(Number(geom?.x) || 0)));
  const y = Math.max(0, Math.min(maxY, Math.round(Number(geom?.y) || 0)));
  return { x, y, w, h };
}

// 2D dynamic split-tree splitter: pointer-capture drag + keyboard resize.
export const WorkbenchSplitter = {
  mounted() {
    const el = this.el;
    const splitId = () => el.dataset.splitId;
    const direction = () => (el.dataset.direction === "col" ? "col" : "row");
    const container = () => el.parentElement;

    this.ratio = clampSplitRatio(el.dataset.ratio ?? 0.5);
    let dragging = false;

    const applyRatio = (nextRatio) => {
      this.ratio = clampSplitRatio(nextRatio);
      const box = container();
      if (box?.style?.setProperty) {
        box.style.setProperty("--split-ratio", String(this.ratio));
      }
      el.setAttribute("aria-valuenow", String(Math.round(this.ratio * 100)));
      el.dataset.ratio = String(this.ratio);
    };

    const commitRatio = () => {
      if (typeof this.pushEvent === "function" && splitId()) {
        this.pushEvent("wb_resize_split", { split_id: splitId(), ratio: this.ratio });
      }
    };

    this.onPointerDown = (e) => {
      if (e.button !== 0) return;
      dragging = true;
      el.classList?.add("is-dragging");
      el.setPointerCapture?.(e.pointerId);
    };

    this.onPointerMove = (e) => {
      if (!dragging) return;
      if (typeof el.hasPointerCapture === "function" && !el.hasPointerCapture(e.pointerId)) return;
      const box = container();
      const rect = box?.getBoundingClientRect?.();
      if (!rect) return;
      const nextRatio =
        direction() === "row"
          ? rect.width > 0 ? (e.clientX - rect.left) / rect.width : this.ratio
          : rect.height > 0 ? (e.clientY - rect.top) / rect.height : this.ratio;
      applyRatio(nextRatio);
    };

    this.onLostPointerCapture = () => {
      if (!dragging) return;
      dragging = false;
      el.classList?.remove("is-dragging");
      commitRatio();
    };

    this.onKeydown = (e) => {
      const dir = direction();
      const step = 0.05;
      let next = null;
      if ((dir === "row" && e.key === "ArrowLeft") || (dir === "col" && e.key === "ArrowUp")) {
        next = this.ratio - step;
      } else if ((dir === "row" && e.key === "ArrowRight") || (dir === "col" && e.key === "ArrowDown")) {
        next = this.ratio + step;
      } else if (e.key === "Home") {
        next = 0.2;
      } else if (e.key === "End") {
        next = 0.8;
      }
      if (next !== null) {
        e.preventDefault?.();
        applyRatio(next);
        commitRatio();
      }
    };

    el.addEventListener("pointerdown", this.onPointerDown);
    el.addEventListener("pointermove", this.onPointerMove);
    el.addEventListener("lostpointercapture", this.onLostPointerCapture);
    el.addEventListener("keydown", this.onKeydown);
  },

  updated() {
    this.ratio = clampSplitRatio(this.el.dataset.ratio ?? this.ratio);
  },

  destroyed() {
    const el = this.el;
    el.removeEventListener("pointerdown", this.onPointerDown);
    el.removeEventListener("pointermove", this.onPointerMove);
    el.removeEventListener("lostpointercapture", this.onLostPointerCapture);
    el.removeEventListener("keydown", this.onKeydown);
  }
};

const PANE_DRAG_MIME = "application/x-hweb-pane";
const VALID_PANE_ID_RE = /^[a-zA-Z0-9][a-zA-Z0-9:._-]{0,63}$/;
let activeDraggedPaneId = null;

// HTML5 drag-to-dock & drag-to-tab for tiled panes and internal pane tabs.
export const WorkbenchPaneDock = {
  mounted() {
    const el = this.el;

    const clearDropZone = () => {
      delete el.dataset.dropZone;
    };

    const hasPaneDragPayload = (dataTransfer) => {
      if (activeDraggedPaneId && VALID_PANE_ID_RE.test(activeDraggedPaneId)) return true;
      const types = Array.from(dataTransfer?.types || []);
      return types.includes(PANE_DRAG_MIME);
    };

    const readDraggedPaneId = (dataTransfer) => {
      const fromTransfer = dataTransfer?.getData?.(PANE_DRAG_MIME);
      const candidate = fromTransfer || activeDraggedPaneId || "";
      return VALID_PANE_ID_RE.test(candidate) ? candidate : null;
    };

    const resolveZone = (e) => {
      const rect = el.getBoundingClientRect?.();
      const header = el.querySelector?.(".wb-pane-header");
      const headerRect = header?.getBoundingClientRect?.();
      const headerBottom = headerRect && headerRect.height > 0 ? headerRect.bottom : null;
      return detectDropZone(e.clientX, e.clientY, rect, headerBottom);
    };

    const resolveTabIndex = (e) => {
      const rawTarget = e.target;
      const targetEl =
        typeof Element !== "undefined" && rawTarget && !(rawTarget instanceof Element)
          ? rawTarget.parentElement
          : rawTarget;
      const tabEl = targetEl?.closest?.(".wb-tab[data-tab-pane-id]");
      if (!tabEl || !el.contains?.(tabEl)) return null;
      const tabs = Array.from(el.querySelectorAll?.(".wb-pane-tabs .wb-tab[data-tab-pane-id]") || []);
      const idx = tabs.indexOf(tabEl);
      return idx >= 0 ? idx : null;
    };

    const currentTabCount = () => {
      const attrCount = Number(el.dataset.tabCount);
      if (Number.isFinite(attrCount) && attrCount > 0) return attrCount;
      return el.querySelectorAll?.(".wb-pane-tabs .wb-tab[data-tab-pane-id]")?.length || 1;
    };

    this.onDragStart = (e) => {
      const rawTarget = e.target;
      const targetEl =
        typeof Element !== "undefined" && rawTarget && !(rawTarget instanceof Element)
          ? rawTarget.parentElement
          : rawTarget;
      const handle = targetEl?.closest?.(".wb-tab[data-drag-pane-id], .wb-pane-drag-handle");
      if (!handle || !el.contains(handle)) {
        activeDraggedPaneId = null;
        return;
      }
      const paneId = handle.dataset?.dragPaneId || el.dataset.paneId;
      if (!paneId || !VALID_PANE_ID_RE.test(paneId)) return;
      activeDraggedPaneId = paneId;
      e.dataTransfer?.setData?.(PANE_DRAG_MIME, paneId);
      if (e.dataTransfer) e.dataTransfer.effectAllowed = "move";
      el.dataset.dragging = "true";
    };

    this.onDragEnd = () => {
      activeDraggedPaneId = null;
      delete el.dataset.dragging;
      clearDropZone();
    };

    this.onDragOver = (e) => {
      if (!hasPaneDragPayload(e.dataTransfer)) {
        clearDropZone();
        return;
      }
      e.preventDefault?.();
      if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
      el.dataset.dropZone = resolveZone(e);
    };

    this.onDragLeave = (e) => {
      if (e.relatedTarget && el.contains?.(e.relatedTarget)) return;
      clearDropZone();
    };

    this.onDrop = (e) => {
      const hasPayload = hasPaneDragPayload(e.dataTransfer);
      const zone = el.dataset.dropZone || resolveZone(e);
      clearDropZone();
      const draggedId = hasPayload ? readDraggedPaneId(e.dataTransfer) : null;
      activeDraggedPaneId = null;
      const targetId = el.dataset.paneId;
      if (!draggedId || !targetId) return;
      const tabCount = currentTabCount();
      if (draggedId === targetId && tabCount <= 1) return;
      e.preventDefault?.();
      if (typeof this.pushEvent !== "function") return;
      if (zone === "tab") {
        const index = resolveTabIndex(e);
        const payload = { pane_id: draggedId, target_pane_id: targetId };
        if (index !== null) payload.index = index;
        this.pushEvent("wb_tab_pane", payload);
      } else {
        this.pushEvent("wb_move_pane", {
          pane_id: draggedId,
          target_pane_id: targetId,
          side: zone
        });
      }
    };

    this.onPointerDown = (e) => {
      if (e.button !== 0 || el.dataset.active === "true") return;
      if (e.target?.closest?.(".wb-pane-header, button, a")) return;
      const paneId = el.dataset.paneId;
      if (paneId && typeof this.pushEvent === "function") {
        this.pushEvent("wb_focus_pane", { pane_id: paneId });
      }
    };

    el.addEventListener("pointerdown", this.onPointerDown);
    el.addEventListener("dragstart", this.onDragStart);
    el.addEventListener("dragend", this.onDragEnd);
    el.addEventListener("dragover", this.onDragOver);
    el.addEventListener("dragleave", this.onDragLeave);
    el.addEventListener("drop", this.onDrop);
  },

  destroyed() {
    const el = this.el;
    if (el.dataset?.dragging === "true") {
      activeDraggedPaneId = null;
    }
    el.removeEventListener("pointerdown", this.onPointerDown);
    el.removeEventListener("dragstart", this.onDragStart);
    el.removeEventListener("dragend", this.onDragEnd);
    el.removeEventListener("dragover", this.onDragOver);
    el.removeEventListener("dragleave", this.onDragLeave);
    el.removeEventListener("drop", this.onDrop);
  }
};

// Pointer drag & resize for floating workbench windows.
export const WorkbenchFloating = {
  mounted() {
    const el = this.el;
    const readGeom = () => ({
      x: Number(el.dataset.x) || 80,
      y: Number(el.dataset.y) || 80,
      w: Number(el.dataset.w) || 640,
      h: Number(el.dataset.h) || 480
    });

    this.geom = readGeom();
    let mode = null;
    let startX = 0;
    let startY = 0;
    let startGeom = null;
    let activeTarget = null;

    const viewportSize = () => ({
      width: globalThis.window?.innerWidth || 1280,
      height: globalThis.window?.innerHeight || 800
    });

    const applyGeom = (next) => {
      this.geom = clampFloatingGeometry(next, viewportSize());
      el.style.left = `${this.geom.x}px`;
      el.style.top = `${this.geom.y}px`;
      el.style.width = `${this.geom.w}px`;
      el.style.height = `${this.geom.h}px`;
      el.dataset.x = String(this.geom.x);
      el.dataset.y = String(this.geom.y);
      el.dataset.w = String(this.geom.w);
      el.dataset.h = String(this.geom.h);
    };

    const commitGeom = () => {
      const paneId = el.dataset.paneId;
      if (typeof this.pushEvent === "function" && paneId) {
        this.pushEvent("wb_float_geometry", {
          pane_id: paneId,
          x: this.geom.x,
          y: this.geom.y,
          w: this.geom.w,
          h: this.geom.h
        });
      }
    };

    this.onPointerDown = (e) => {
      if (e.button !== 0) return;
      const resizeHandle = e.target?.closest?.("[data-resize]");
      const dragHandle = e.target?.closest?.(".wb-float-drag-handle");
      if (resizeHandle && el.contains(resizeHandle)) {
        mode = `resize:${resizeHandle.dataset.resize}`;
        activeTarget = resizeHandle;
      } else if (dragHandle && el.contains(dragHandle) && !e.target?.closest?.("button, a")) {
        mode = "drag";
        activeTarget = dragHandle;
      } else {
        if (el.dataset.active !== "true" && typeof this.pushEvent === "function" && el.dataset.paneId) {
          this.pushEvent("wb_focus_pane", { pane_id: el.dataset.paneId });
        }
        return;
      }
      startX = e.clientX;
      startY = e.clientY;
      startGeom = { ...this.geom };
      activeTarget.setPointerCapture?.(e.pointerId);
    };

    this.onPointerMove = (e) => {
      if (!mode || !startGeom) return;
      const dx = e.clientX - startX;
      const dy = e.clientY - startY;
      if (mode === "drag") {
        applyGeom({ ...startGeom, x: startGeom.x + dx, y: startGeom.y + dy });
      } else if (mode === "resize:e") {
        applyGeom({ ...startGeom, w: startGeom.w + dx });
      } else if (mode === "resize:s") {
        applyGeom({ ...startGeom, h: startGeom.h + dy });
      } else if (mode === "resize:se") {
        applyGeom({ ...startGeom, w: startGeom.w + dx, h: startGeom.h + dy });
      }
    };

    this.onLostPointerCapture = () => {
      if (!mode) return;
      mode = null;
      startGeom = null;
      activeTarget = null;
      commitGeom();
    };

    el.addEventListener("pointerdown", this.onPointerDown);
    el.addEventListener("pointermove", this.onPointerMove);
    el.addEventListener("lostpointercapture", this.onLostPointerCapture);
  },

  updated() {
    this.geom = {
      x: Number(this.el.dataset.x) || this.geom.x,
      y: Number(this.el.dataset.y) || this.geom.y,
      w: Number(this.el.dataset.w) || this.geom.w,
      h: Number(this.el.dataset.h) || this.geom.h
    };
  },

  destroyed() {
    const el = this.el;
    el.removeEventListener("pointerdown", this.onPointerDown);
    el.removeEventListener("pointermove", this.onPointerMove);
    el.removeEventListener("lostpointercapture", this.onLostPointerCapture);
  }
};

// Intercept internal /ext/* links inside an embedded extension-page LiveView
// so tab/filter navigation patches in-memory instead of pushing to root_pid.
export const WorkbenchExtensionPage = {
  mounted() {
    const el = this.el;
    this.onClick = (e) => {
      if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey || e.button !== 0) return;
      const link = e.target?.closest?.("a[href]");
      if (!link || !el.contains(link)) return;
      const href = link.getAttribute("href") || "";
      if (href.startsWith("/ext/")) {
        e.preventDefault();
        e.stopPropagation();
        this.pushEvent("ext_embedded_patch", { to: href });
      }
    };
    el.addEventListener("click", this.onClick, true);
  },
  destroyed() {
    this.el.removeEventListener("click", this.onClick, true);
  }
};

// Keeps the "Layout presets" <details> group collapsed by default on mobile
// viewports (<= 860px) so it only expands when tapped, while remaining
// expanded by default on desktop.
export const WorkbenchPresetsDisclosure = {
  mounted() {
    const el = this.el;
    const mql = globalThis.window?.matchMedia?.("(max-width: 860px)") ?? null;
    this.mql = mql;

    if (mql?.matches) {
      el.open = false;
    }

    this.onMediaChange = (e) => {
      el.open = !e.matches;
    };

    const menu = el.closest?.("#app-menu") ?? null;
    this.menu = menu;
    this.onMenuToggle = (e) => {
      if (e?.newState === "closed" && mql?.matches) {
        el.open = false;
      }
    };

    mql?.addEventListener?.("change", this.onMediaChange);
    menu?.addEventListener?.("toggle", this.onMenuToggle);
  },
  destroyed() {
    this.mql?.removeEventListener?.("change", this.onMediaChange);
    this.menu?.removeEventListener?.("toggle", this.onMenuToggle);
  }
};
