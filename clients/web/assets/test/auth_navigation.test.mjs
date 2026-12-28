import assert from "node:assert/strict";
import {test} from "node:test";

test("LiveSocket return destination follows current navigation on every reconnect", async t => {
  const originals = {window: globalThis.window, document: globalThis.document};
  t.after(() => {
    for (const [key, value] of Object.entries(originals)) {
      if (value === undefined) delete globalThis[key];
      else globalThis[key] = value;
    }
  });
  let options;
  globalThis.document = {
    querySelector: selector => selector.includes("csrf-token") ? {getAttribute: () => "csrf"} : null,
    getElementById: () => null,
    addEventListener() {}
  };
  globalThis.window = {
    location: new URL("http://localhost/inbox?workspace=%2Ftmp#recent"),
    addEventListener() {},
    Phoenix: {Socket: class {}},
    LiveView: {LiveSocket: class {
      constructor(_path, _socket, opts) { options = opts; }
      connect() {}
    }}
  };
  await import("../../priv/static/app.js");
  assert.deepEqual(options.params(), {
    _csrf_token: "csrf", return_to: "/inbox?workspace=%2Ftmp#recent"
  });
  window.location = new URL("http://localhost/sessions/demo/conversations/7?file=a%2Fb.ex");
  assert.deepEqual(options.params(), {
    _csrf_token: "csrf", return_to: "/sessions/demo/conversations/7?file=a%2Fb.ex"
  });
});
