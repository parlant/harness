import {
  PaneSplitter,
  FollowTranscript,
  InboxBrowser,
  WorkbenchSplitter,
  WorkbenchPaneDock,
  WorkbenchFloating
} from "./workbench.js";
import {ReviewEditor, FilePanePresentation} from "./review.js";
import {Inspector} from "./inspector.js";
import {Completer, DirectoryComplete} from "./completion.js";
import {installCopyButtons} from "./clipboard.js";

(() => {
  const csrfMeta = document.querySelector("meta[name='csrf-token']");
  const csrfToken = csrfMeta ? csrfMeta.getAttribute("content") : "";

  installCopyButtons();

  // Global LiveView panel open/close events (works even when the composer is hidden, e.g. archived sessions).
  window.addEventListener("phx:open_panel", event => {
    const id = event.detail?.id;
    if (!id) return;
    const panel = document.getElementById(id);
    if (panel && typeof panel.showModal === "function" && !panel.open) {
      panel.showModal();
    }
  });

  window.addEventListener("phx:close_panel", event => {
    const id = event.detail?.id;
    if (!id) return;
    const panel = document.getElementById(id);
    if (panel && typeof panel.close === "function" && panel.open) {
      panel.close();
    }
  });

  // Position row action popovers relative to their 3-dot trigger button.
  document.addEventListener("toggle", event => {
    const menu = event.target;
    if (!(menu instanceof Element) || !menu.matches(".row-actions-popover[popover]")) return;
    if (event.newState !== "open") return;
    const trigger = document.querySelector(`[popovertarget="${CSS.escape(menu.id)}"]`);
    if (!trigger) return;
    const rect = trigger.getBoundingClientRect();
    const gap = 4;
    const menuWidth = menu.offsetWidth || 176;
    const menuHeight = menu.offsetHeight || 160;
    const left = Math.max(8, Math.min(rect.right - menuWidth, window.innerWidth - menuWidth - 8));
    const spaceBelow = window.innerHeight - rect.bottom - gap - 8;
    const top = spaceBelow >= menuHeight || rect.top < menuHeight + gap + 8
      ? Math.min(rect.bottom + gap, window.innerHeight - menuHeight - 8)
      : Math.max(8, rect.top - menuHeight - gap);
    menu.style.left = `${Math.round(left)}px`;
    menu.style.top = `${Math.round(top)}px`;
  }, true);

  // Native popovers and modal dialogs keep chrome out of the page's scroll flow.
  document.addEventListener("click", event => {
    if (event.defaultPrevented || !(event.target instanceof Element)) return;
    const target = event.target;
    const opener = target.closest("[data-open-panel]");
    const closer = target.closest("[data-close-panel]");
    const inspector = target.closest("[data-open-inspector]");
    if (opener) {
      const panel = document.getElementById(opener.dataset.openPanel);
      if (panel && !panel.open) panel.showModal();
    } else if (closer) {
      closer.closest("dialog")?.close();
    } else if (target.matches(".app-panel[open]")) {
      target.close();
    } else if (inspector) {
      document.getElementById("inspector-toggle")?.click();
    }
    const menu = target.closest("[popover].app-menu");
    if (menu && target.closest("a, [data-dismiss-menu], [data-open-inspector]")) menu.hidePopover();
    target.closest("[data-panel-navigate]")?.closest("dialog")?.close();
  });

  function draftKey(el) {
    const sid = el.dataset.sessionId;
    const cid = el.dataset.conversationId;
    return sid && cid ? `hweb:draft:${sid}:${cid}` : null;
  }

  const Hooks = {
    PaneSplitter,
    FollowTranscript,
    InboxBrowser,
    WorkbenchSplitter,
    WorkbenchPaneDock,
    WorkbenchFloating,
    Inspector,
    ReviewEditor,
    FilePanePresentation,
    DirectoryComplete,
    SessionSidebar: {
      mounted() {
        const key = "hweb:session-sidebar";
        this.sidebarEvents = new AbortController();
        const {signal} = this.sidebarEvents;
        let open = false;
        try { open = localStorage.getItem(key) === "open"; } catch {}

        const narrow = matchMedia("(max-width: 860px)");
        const trigger = () => this.el.querySelector("#session-details-button");
        let currentFile, reviewOpener;
        this.renderSidebar = () => {
          const pane = this.el.querySelector("#session-file-review.is-url-review");
          const details = this.el.querySelector("#session-details");
          const docked = details?.dataset?.paneDocked === "true";
          const detailsOpen = !docked && open && !pane;
          this.el.toggleAttribute("data-sidebar-open", detailsOpen);
          if (details && !docked) details.hidden = !detailsOpen;
          trigger()?.setAttribute("aria-expanded", String(docked || detailsOpen));

          const file = pane?.dataset.reviewFile;
          if (file && file !== currentFile) {
            pane.querySelector("h2")?.focus({preventScroll: true});
          } else if (!file && currentFile && !this.el.contains(document.activeElement)) {
            const restore = reviewOpener?.isConnected ? reviewOpener : this.el.querySelector("#transcript-scroll");
            restore?.focus({preventScroll: true});
            reviewOpener = null;
          }
          currentFile = file;
        };
        const setOpen = (value, returnFocus = true) => {
          open = value;
          this.renderSidebar();
          try { localStorage.setItem(key, open ? "open" : "closed"); } catch {}
          if (!open && returnFocus) trigger().focus({preventScroll: true});
        };
        this.el.addEventListener("click", event => {
          const reviewLink = event.target.closest("[data-review-link]");
          if (reviewLink && event.button === 0 &&
              !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey) {
            reviewOpener = reviewLink;
          }
          if (event.target.closest("[data-session-sidebar-toggle]")) {
            setOpen(!open);
          } else if (open && narrow.matches && event.button === 0 &&
              !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey &&
              event.target.closest("#session-sidebar-inbox-tree a[data-session-id], #sidebar-parent-lineage a")) {
            setOpen(false, false);
          }
        }, {signal});
        this.el.addEventListener("keydown", event => {
          if (event.key === "Escape" && !event.defaultPrevented && event.target.closest("#session-file-review")) {
            event.preventDefault();
            this.el.querySelector("#close-session-file-review").click();
          } else if (event.key === "Escape" && !event.defaultPrevented && open &&
              event.target.closest("#session-details, #session-details-button") &&
              !this.el.querySelector(".app-menu:popover-open")) {
            event.preventDefault();
            setOpen(false);
          }
        }, {signal});
        this.renderSidebar();
      },
      updated() { this.renderSidebar(); },
      destroyed() { this.sidebarEvents.abort(); }
    },
    SessionTags: {
      mounted() {
        const input = this.el.elements.tags;
        this.onTagKeydown = event => {
          if (event.key === "," && !event.isComposing && event.keyCode !== 229) {
            event.preventDefault();
            if (input.value.trim()) this.el.requestSubmit();
          }
        };
        input.addEventListener("keydown", this.onTagKeydown);
        this.handleEvent("session_tags_added", ({value}) => {
          if (input.value === value) input.value = "";
        });
      },
      destroyed() { this.el.elements.tags.removeEventListener("keydown", this.onTagKeydown); }
    },
    ComposerDraft: {
      mounted() {
        const reply = this.el.closest("details");
        this.reply = reply;
        this.completer = new Completer(this, this.el);
        this.onToggle = () => {
          if (reply.open) {
            this.scheduleAutogrow?.();
            if (!reply.contains(document.activeElement) || document.activeElement.closest("summary")) {
              this.el.focus({ preventScroll: true });
            }
          } else {
            this.completer?.dismiss();
          }
        };
        reply.addEventListener("toggle", this.onToggle);
        this.preserveBlank = false;
        const readSaved = (k) => {
          if (!k) return "";
          try { return window.localStorage.getItem(k) || ""; } catch (_err) { return ""; }
        };
        const writeSaved = (k, value) => {
          if (!k) return;
          try {
            if (value) window.localStorage.setItem(k, value);
            else window.localStorage.removeItem(k);
          } catch (_err) {
            // Ignore storage errors.
          }
        };
        this.syncDraftToServer = (text) => {
          if (typeof this.pushEvent === "function") {
            const payload = { content: text };
            const dest = this.el.form?.elements?.destination?.value;
            if (typeof dest === "string") payload.destination = dest;
            this.pushEvent("composer_change", payload);
          } else {
            this.el.dispatchEvent(new Event("input", { bubbles: true }));
          }
        };
        this.restoreSavedDraft = ({ syncServer = false } = {}) => {
          const k = draftKey(this.el);
          this.key = k;
          if (!k || this.el.dataset.forkEdit === "true" || this.preserveBlank) return;
          const saved = readSaved(k);
          if (this.el.value === "" && saved) {
            this.el.value = saved;
            if (reply && !reply.open) reply.open = true;
            if (syncServer) this.syncDraftToServer(saved);
          } else if (this.el.value !== "") {
            writeSaved(k, this.el.value);
            if (syncServer) this.syncDraftToServer(this.el.value);
          }
        };
        this.restoreSavedDraft({ syncServer: true });

        // Older browsers need a measurement pass instead of CSS field-sizing.
        if (!CSS.supports("field-sizing", "content")) {
          const { el } = this;
          this.growFrame = null;
          this.scheduleAutogrow = () => {
            if (this.growFrame !== null) return;
            this.growFrame = window.requestAnimationFrame(() => {
              this.growFrame = null;
              const scrollTop = el.scrollTop;
              el.style.overflowY = "hidden";
              el.style.height = "0px";
              // Leave room for fractional line heights when the content exceeds the minimum.
              const height = el.scrollHeight;
              el.style.height = `${height > el.clientHeight ? height + 1 : height}px`;
              el.style.overflowY = "";
              el.scrollTop = scrollTop;
            });
          };

          let width = el.clientWidth;
          this.resizeObserver = new ResizeObserver(([entry]) => {
            const nextWidth = entry.contentRect.width;
            if (nextWidth !== width) {
              width = nextWidth;
              this.scheduleAutogrow();
            }
          });
          this.resizeObserver.observe(el.form);
        }

        this.onInput = () => {
          this.preserveBlank = false;
          this.scheduleAutogrow?.();
          const k = draftKey(this.el);
          if (!k || this.el.dataset.forkEdit === "true") return;
          writeSaved(k, this.el.value);
        };

        this.onKeydown = (event) => {
          if (event.defaultPrevented || this.completer.composing || event.isComposing || event.keyCode === 229) return;
          if (event.key === "Enter" && (event.shiftKey || event.metaKey || event.ctrlKey)) {
            event.preventDefault();
            this.completer?.dismiss();
            if (this.el.form) {
              this.el.form.requestSubmit(document.getElementById("send-btn"));
            }
          } else if (event.key === "Escape") {
            event.preventDefault();
            const cancelFork = document.getElementById("cancel-fork-edit-btn");
            const stop = reply.querySelector("#composer-stop-btn");
            if (cancelFork) cancelFork.click();
            else if (stop) stop.click();
            else {
              reply.open = false;
              reply.querySelector("summary")?.focus({preventScroll: true});
            }
          }
        };

        this.el.addEventListener("input", this.onInput);
        this.el.addEventListener("keydown", this.onKeydown);
        this.scheduleAutogrow?.();

        this.handleEvent("clear_draft", ({ session_id, conversation_id, preserve_saved }) => {
          if (session_id && conversation_id && !preserve_saved) {
            writeSaved(`hweb:draft:${session_id}:${conversation_id}`, "");
            this.preserveBlank = false;
          } else if (preserve_saved) {
            this.preserveBlank = true;
          }
          this.el.value = "";
          this.completer?.dismiss();
          this.scheduleAutogrow?.();
        });

        this.handleEvent("set_draft", ({ session_id, conversation_id, text, open_reply, fork_edit }) => {
          const nextText = typeof text === "string" ? text : "";
          this.preserveBlank = false;
          if (open_reply && reply && !reply.open) {
            reply.open = true;
          }
          this.el.value = nextText;
          if (session_id && conversation_id && !fork_edit) {
            writeSaved(`hweb:draft:${session_id}:${conversation_id}`, nextText);
          }
          this.completer?.dismiss();
          this.scheduleAutogrow?.();
          if (open_reply) {
            this.el.focus({ preventScroll: true });
            this.el.setSelectionRange(nextText.length, nextText.length);
          }
        });

        this.handleEvent("open_panel", ({ id }) => {
          if (!id) return;
          const panel = document.getElementById(id);
          if (panel && typeof panel.showModal === "function" && !panel.open) {
            panel.showModal();
          }
        });

        this.handleEvent("close_panel", ({ id }) => {
          if (!id) return;
          const panel = document.getElementById(id);
          if (panel && typeof panel.close === "function" && panel.open) {
            panel.close();
          }
        });
      },

      updated() {
        const key = draftKey(this.el);
        if (key !== this.key) {
          this.preserveBlank = false;
          this.key = key;
          this.el.value = "";
          this.restoreSavedDraft({ syncServer: true });
          this.completer?.dismiss();
        } else {
          this.restoreSavedDraft({ syncServer: false });
        }
        this.completer?.refresh();
        this.scheduleAutogrow?.();
      },

      disconnected() {
        const k = draftKey(this.el);
        if (k && this.el.dataset.forkEdit !== "true" && this.el.value !== "") {
          try { window.localStorage.setItem(k, this.el.value); } catch (_err) {}
        }
        this.completer?.dismiss();
      },

      reconnected() {
        this.restoreSavedDraft({ syncServer: true });
        this.scheduleAutogrow?.();
      },

      destroyed() {
        this.completer?.destroy();
        this.reply.removeEventListener("toggle", this.onToggle);
        this.resizeObserver?.disconnect();
        if (this.growFrame != null) window.cancelAnimationFrame(this.growFrame);
        if (this.onInput) this.el.removeEventListener("input", this.onInput);
        if (this.onKeydown) this.el.removeEventListener("keydown", this.onKeydown);
      }
    }
  };

  window.HWebExtensionHooks = window.HWebExtensionHooks || {};
  window.registerHWebHooks = (hooks) => Object.assign(window.HWebExtensionHooks, hooks);

  function connectLiveSocket(hooks) {
    if (window.Phoenix && window.LiveView) {
      const liveSocket = new window.LiveView.LiveSocket(
        "/live",
        window.Phoenix.Socket,
        {
          // Re-evaluate on every mount/reconnect, including after live patches.
          params: () => ({
            _csrf_token: csrfToken,
            return_to: window.location.pathname + window.location.search + window.location.hash
          }),
          hooks
        }
      );
      liveSocket.connect();
      window.liveSocket = liveSocket;
    }
  }

  async function bootLiveSocket() {
    const extMeta = document.querySelector("meta[name='h-ext-scripts']");
    let srcs = [];
    if (extMeta) {
      try {
        const parsed = JSON.parse(extMeta.getAttribute("content") || "[]");
        if (Array.isArray(parsed)) srcs = parsed;
      } catch (err) {
        console.error("Failed to parse extension scripts metadata", err);
      }
    }

    if (srcs.length === 0) {
      connectLiveSocket({ ...window.HWebExtensionHooks, ...Hooks });
      return;
    }

    const extHooks = {};
    await Promise.all(
      srcs.map(async src => {
        if (typeof src === "string" && src.startsWith("/ext-assets/")) {
          try {
            const mod = await import(src);
            if (mod?.hooks) Object.assign(extHooks, mod.hooks);
            if (mod?.default?.hooks) Object.assign(extHooks, mod.default.hooks);
          } catch (err) {
            console.error("Failed to load extension script", src, err);
          }
        }
      })
    );

    connectLiveSocket({ ...window.HWebExtensionHooks, ...extHooks, ...Hooks });
  }

  // Global navigation loading indicator (delayed slightly to avoid flicker on instant hops).
  // Phoenix LiveView can emit unmatched `phx:page-loading-start` events (e.g. a superseded
  // redirect, a cancelled navigation, or a `kind: "error"` disconnect before rejoin), so do not
  // reference-count starts against stops: any `phx:page-loading-stop` ends loading.
  (() => {
    const bar = document.getElementById("app-loading-bar");
    if (!bar) return;
    let showTimer = null;
    let hideTimer = null;
    let loading = false;

    const showBar = () => {
      bar.hidden = false;
      bar.dataset.loading = "true";
      document.documentElement.dataset.navLoading = "true";
    };

    const startLoading = () => {
      loading = true;
      if (hideTimer) {
        window.clearTimeout(hideTimer);
        hideTimer = null;
      }
      if (!bar.hidden) {
        showBar();
        return;
      }
      if (showTimer) return;
      showTimer = window.setTimeout(() => {
        showTimer = null;
        if (loading) showBar();
      }, 120);
    };

    const stopLoading = () => {
      loading = false;
      if (showTimer) {
        window.clearTimeout(showTimer);
        showTimer = null;
      }
      if (!bar.hidden) {
        bar.dataset.loading = "done";
        document.documentElement.removeAttribute("data-nav-loading");
        hideTimer = window.setTimeout(() => {
          bar.hidden = true;
          delete bar.dataset.loading;
          hideTimer = null;
        }, 160);
      }
    };

    window.addEventListener("phx:page-loading-start", startLoading);
    window.addEventListener("phx:page-loading-stop", stopLoading);
  })();

  bootLiveSocket();
})();
