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
    const scroller = this.el, button = document.getElementById("jump-latest");
    let follow = true, liveDisclosure = null, liveActivityKey = null;
    const conversation = () => `${scroller.dataset.sessionId}:${scroller.dataset.conversationId}`;
    let scope = conversation();
    const updateButton = () => { button.hidden = follow; };
    const atEnd = () => scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop < 32;
    const sync = () => { if (follow) scroller.scrollTop = scroller.scrollHeight; updateButton(); };
    button.onclick = () => { follow = true; sync(); };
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
