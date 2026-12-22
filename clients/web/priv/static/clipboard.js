async function writeClipboard(doc, clipboard, text) {
  if (clipboard?.writeText) {
    try {
      await clipboard.writeText(text);
      return true;
    } catch {
      // Fall back for non-HTTPS or restricted contexts.
    }
  }

  const focus = doc.activeElement;
  const input = doc.createElement("textarea");
  input.value = text;
  input.readOnly = true;
  Object.assign(input.style, {position: "fixed", opacity: "0", pointerEvents: "none"});
  // The fallback must stay inside the active dialog so it can receive focus.
  const scope = focus?.closest("dialog[open]") || doc.body;
  scope.appendChild(input);
  try {
    input.select();
    return doc.execCommand("copy");
  } catch {
    return false;
  } finally {
    input.remove();
    focus?.focus({preventScroll: true});
  }
}

// Delegate to the document so streamed or replaced LiveView content also works.
export function installCopyButtons(doc = document, win = window) {
  const pending = new WeakMap();

  doc.addEventListener("click", async event => {
    if (event.defaultPrevented || !(event.target instanceof win.Element)) return;
    const button = event.target.closest("[data-copy-btn]");
    if (!button) return;
    const text = button.dataset.copyText ??
      button.closest("[data-inline-code]")?.querySelector(":scope > code")?.textContent ??
      button.closest("[data-code-block]")?.querySelector(":scope > pre > code")?.textContent;
    if (typeof text !== "string") return;
    event.preventDefault();

    const sibling = button.nextElementSibling;
    const feedback = sibling?.matches("[data-copy-status]") ? sibling : null;
    const previous = pending.get(button);
    if (previous?.timer) win.clearTimeout(previous.timer);
    delete button.dataset.copied;
    delete button.dataset.copyError;
    if (feedback) feedback.textContent = "";
    const attempt = {};
    pending.set(button, attempt);

    const ok = await writeClipboard(doc, win.navigator.clipboard, text);
    if (pending.get(button) !== attempt || !button.isConnected) return;
    if (ok) {
      button.dataset.copied = "true";
      if (feedback) feedback.textContent = "Copied";
    } else if (feedback) {
      button.dataset.copyError = "true";
      feedback.textContent = "Couldn’t copy";
    }

    attempt.timer = win.setTimeout(() => {
      delete button.dataset.copied;
      delete button.dataset.copyError;
      if (feedback) feedback.textContent = "";
      pending.delete(button);
    }, 1800);
  });
}
