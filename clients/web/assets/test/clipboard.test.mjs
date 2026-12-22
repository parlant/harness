import assert from "node:assert/strict";
import {test} from "node:test";
import {installCopyButtons} from "../../priv/static/clipboard.js";

function setup(clipboard, fallback) {
  const timers = new Map();
  const focusCalls = [];
  const dialog = {appendChild(input) { this.input = input; }};
  const focus = {
    closest: selector => selector === "dialog[open]" ? dialog : null,
    focus: options => focusCalls.push(options)
  };
  const doc = {
    activeElement: focus,
    createElement: tag => {
      assert.equal(tag, "textarea");
      return {style: {}, select() { this.selected = true; }, remove() { this.removed = true; }};
    },
    execCommand: method => {
      assert.equal(method, "copy");
      assert.equal(dialog.input.selected, true);
      return fallback(dialog.input.value);
    },
    addEventListener: (name, handler) => {
      assert.equal(name, "click");
      doc.click = handler;
    }
  };
  class Element {
    closest(selector) {
      assert.equal(selector, "[data-copy-btn]");
      return this.button;
    }
  }
  const win = {
    Element,
    navigator: {clipboard},
    setTimeout(fn) {
      const id = Symbol();
      timers.set(id, fn);
      return id;
    },
    clearTimeout(id) { timers.delete(id); }
  };
  installCopyButtons(doc, win);

  function click(button) {
    const icon = new Element();
    icon.button = button;
    let prevented = false;
    const copied = doc.click({target: icon, preventDefault() { prevented = true; }});
    assert.equal(prevented, true);
    return copied;
  }
  return {click, timers, dialog, focusCalls};
}

function codeButton(code) {
  return {
    dataset: {},
    isConnected: true,
    nextElementSibling: {textContent: "", matches: selector => selector === "[data-copy-status]"},
    closest(selector) {
      if (selector === "[data-inline-code]") return null;
      assert.equal(selector, "[data-code-block]");
      return {querySelector(selector) {
        assert.equal(selector, ":scope > pre > code");
        return code;
      }};
    }
  };
}

test("copies the current code text only and preserves message copy", async () => {
  const written = [];
  const {click, timers} = setup({writeText: async text => written.push(text)});
  const code = {textContent: "  x < y & z\n\tpass\n"};
  const button = codeButton(code);
  await click(button);
  assert.equal(button.dataset.copied, "true");
  assert.equal(button.nextElementSibling.textContent, "Copied");

  // A streaming update can change the DOM after the listener was installed.
  code.textContent += "done";
  await click(button);
  assert.equal(timers.size, 1);
  [...timers.values()][0]();
  assert.equal(button.dataset.copied, undefined);
  assert.equal(button.nextElementSibling.textContent, "");

  const message = {dataset: {copyText: "```elixir\n1 + 1\n```"}, isConnected: true};
  await click(message);
  assert.deepEqual(written, ["  x < y & z\n\tpass\n", code.textContent, message.dataset.copyText]);
  assert.equal(message.dataset.copied, "true");
});

test("copies inline code without picking up neighboring text or controls", async () => {
  const written = [];
  const {click} = setup({writeText: async text => written.push(text)});
  const code = {textContent: "<a & b>"};
  const button = {
    dataset: {}, isConnected: true,
    nextElementSibling: {textContent: "", matches: selector => selector === "[data-copy-status]"},
    closest(selector) {
      assert.equal(selector, "[data-inline-code]");
      return {querySelector(selector) {
        assert.equal(selector, ":scope > code");
        return code;
      }};
    }
  };
  await click(button);
  assert.deepEqual(written, ["<a & b>"]);
  assert.equal(button.nextElementSibling.textContent, "Copied");
});

test("falls back inside the dialog and restores focus on success and failure", async () => {
  const clipboard = {async writeText() { throw new Error("clipboard denied"); }};
  let canCopy = true;
  const {click, dialog, focusCalls, timers} = setup(clipboard, text => {
    assert.equal(text, "\tmove\n");
    return canCopy;
  });
  const button = codeButton({textContent: "\tmove\n"});

  await click(button);
  assert.equal(dialog.input.removed, true);
  assert.equal(button.dataset.copied, "true");

  canCopy = false;
  await click(button);
  assert.equal(dialog.input.removed, true);
  assert.equal(button.dataset.copied, undefined);
  assert.equal(button.dataset.copyError, "true");
  assert.equal(button.nextElementSibling.textContent, "Couldn’t copy");
  assert.deepEqual(focusCalls, [{preventScroll: true}, {preventScroll: true}]);
  assert.equal(timers.size, 1);
});
