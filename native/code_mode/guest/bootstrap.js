// Evaluated once in a fresh context, before any untrusted source runs.
(function () {
  "use strict";
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const stringify = JSON.stringify;
  const descriptors = Object.getOwnPropertyDescriptors;
  const descriptor = Object.getOwnPropertyDescriptor;
  const defineProperty = Object.defineProperty;
  const charCodeAt = Function.prototype.call.bind(String.prototype.charCodeAt);
  const slice = Function.prototype.call.bind(String.prototype.slice);
  const keys = Object.keys;
  const symbols = Object.getOwnPropertySymbols;
  const prototype = Object.getPrototypeOf;
  const objectPrototype = Object.prototype;
  const isArray = Array.isArray;
  const finite = Number.isFinite;
  const freeze = Object.freeze;
  const create = Object.create;
  const hasOwn = Function.prototype.call.bind(Object.prototype.hasOwnProperty);
  const PromiseCtor = Promise;
  const ErrorCtor = Error;
  const split = Function.prototype.call.bind(String.prototype.split);
  const push = Function.prototype.call.bind(Array.prototype.push);
  const shift = Function.prototype.call.bind(Array.prototype.shift);
  const SetCtor = Set;
  const setHas = Function.prototype.call.bind(Set.prototype.has);
  const setAdd = Function.prototype.call.bind(Set.prototype.add);
  const setDelete = Function.prototype.call.bind(Set.prototype.delete);

  // No toJSON, getters, coercion, holes, omitted undefined, or NaN -> null.
  // Proxy traps can run but remain subject to the same guest fuel/memory limits.
  function encode(value) {
    const ancestors = new SetCtor();
    let nodes = 0;
    function visit(v, depth) {
      if (++nodes > 100000 || depth > 64) throw null;
      if (v === null) return "null";
      switch (typeof v) {
        case "boolean": return v ? "true" : "false";
        case "number": if (!finite(v)) throw null; return stringify(v);
        case "string": if (v.length > 1048576) throw null; return stringify(v);
        case "object": break;
        default: throw null;
      }
      if (setHas(ancestors, v) || symbols(v).length) throw null;
      setAdd(ancestors, v);
      const ds = descriptors(v);
      const names = keys(ds);
      let out;
      if (isArray(v)) {
        const n = ds.length.value;
        if (n > 100000 || names.length !== n + 1) throw null;
        out = "[";
        for (let i = 0; i < n; i++) {
          const d = ds[i];
          if (!hasOwn(ds, i) || !d || !hasOwn(d, "value") || !d.enumerable) throw null;
          out += (i ? "," : "") + visit(d.value, depth + 1);
          if (out.length > 1048576) throw null;
        }
        out += "]";
      } else {
        const p = prototype(v);
        if (p !== objectPrototype && p !== null) throw null;
        out = "{";
        for (let i = 0; i < names.length; i++) {
          const name = names[i], d = ds[name];
          if (!hasOwn(d, "value") || !d.enumerable) throw null;
          out += (i ? "," : "") + stringify(name) + ":" + visit(d.value, depth + 1);
          if (out.length > 1048576) throw null;
        }
        out += "}";
      }
      setDelete(ancestors, v);
      return out;
    }
    return visit(value, 0);
  }
  const fail = code => '{"ok":false,"error":{"code":"' + code + '","message":"Code Mode ' + code + '"}}';
  // Only primitive strings or own data properties are public diagnostics. Never
  // read stack/cause, invoke accessors, coerce objects, or traverse prototypes.
  // Proxy descriptor traps remain guest-bounded and run with the bridge closed.
  function bounded(text, limit) {
    let out = "", bytes = 0;
    for (let i = 0; i < text.length; i++) {
      const c = charCodeAt(text, i);
      let piece = text[i], size;
      if (c >= 0xd800 && c <= 0xdbff) {
        const next = charCodeAt(text, i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          piece = slice(text, i, i + 2); i++; size = 4;
        } else { piece = "\ufffd"; size = 3; }
      } else if (c >= 0xdc00 && c <= 0xdfff) { piece = "\ufffd"; size = 3; }
      else size = c < 0x80 ? 1 : c < 0x800 ? 2 : 3;
      if (bytes + size > limit) break;
      out += piece; bytes += size;
    }
    return out;
  }
  function ownString(value, key) {
    try {
      const d = descriptor(value, key);
      if (d && hasOwn(d, "value") && typeof d.value === "string") return d.value;
    } catch (_) {}
    return undefined;
  }
  function diagnostic(reason, fallback) {
    let code = fallback, message = "Code Mode " + fallback;
    if (typeof reason === "string") message = reason;
    else if (reason !== null && (typeof reason === "object" || typeof reason === "function")) {
      const c = ownString(reason, "code"), m = ownString(reason, "message");
      if (c !== undefined && c.length) code = c;
      if (m !== undefined) message = m;
    }
    return '{"ok":false,"error":{"code":' + stringify(bounded(code, 80)) +
      ',"message":' + stringify(bounded(message, 8192)) + '}}';
  }
  return function (request) {
    const allowed = new SetCtor(request.capabilities);
    const queue = [];
    const pending = create(null);
    let total = 0, active = 0, outstanding = 0, closed = false;
    let outcome;
    function error(code, message) {
      const e = new ErrorCtor(message);
      const d = create(null);
      d.value = code; d.enumerable = true; d.configurable = true; d.writable = true;
      defineProperty(e, "code", d);
      return e;
    }
    function call(name, args) {
      return new PromiseCtor((resolve, reject) => {
        if (closed) return reject(error("bridge_closed", "Bridge is closed"));
        if (typeof name !== "string" || (name !== "$discover" && !setHas(allowed, name)))
          return reject(error("capability_denied", "Capability not declared"));
        if (total >= 256) return reject(error("call_limit", "Call limit exceeded"));
        let encoded;
        try {
          if (args === null || typeof args !== "object" || isArray(args)) throw null;
          encoded = encode(args);
        } catch (_) { return reject(error("invalid_arguments", "Arguments must be a JSON object")); }
        // Proxy traps during encode can reenter call(), consuming the remaining
        // budget. Recheck before allocating a resolver/queue entry or ID.
        if (total >= 256) return reject(error("call_limit", "Call limit exceeded"));
        // Snapshot arguments at invocation, not when a queued call is dispatched.
        const id = ++total;
        pending[id] = {resolve, reject};
        outstanding++;
        push(queue, '{"call":' + id + ',"function":' + stringify(name) + ',"arguments":' + encoded + '}');
      });
    }
    const namespaceNodes = [];
    const tools = create(null);
    tools.call = call;
    // Namespace nodes are callable too, so both a.b and a.b.c can be IDs.
    // Reserved root `call` is always the escape hatch for conflicting IDs.
    for (let i = 0; i < request.capabilities.length; i++) {
      const id = request.capabilities[i];
      const parts = split(id, ".");
      if (parts[0] === "call") continue;
      let node = tools, prefix = "";
      for (let j = 0; j < parts.length; j++) {
        const part = parts[j];
        prefix += (j ? "." : "") + part;
        if (!hasOwn(node, part)) {
          const name = prefix;
          const fn = args => call(name, args);
          Object.setPrototypeOf(fn, null);
          delete fn.name;
          delete fn.length;
          node[part] = fn;
          push(namespaceNodes, fn);
        }
        node = node[part];
      }
    }
    // Freeze exactly the nodes we created, not recursively reachable functions
    // or generic Function.prototype/Object.prototype objects.
    for (let i = 0; i < namespaceNodes.length; i++) freeze(namespaceNodes[i]);
    freeze(call);
    freeze(tools);
    const api = query => call("$discover", query);
    let fn;
    try { fn = new AsyncFunction("input", "tools", "api", '"use strict";\n' + request.source); }
    catch (reason) { closed = true; outcome = {failure: "syntax_error", reason}; }
    if (fn) {
      // Captured async wrapper awaits genuine promises, including host replies.
      (async () => {
        try { outcome = {failure: null, value: await fn(request.input, tools, api)}; }
        catch (reason) {
          // Only the root's uncaught failure terminates ownership. Individual
          // rejections may still be caught while siblings and queued calls drain.
          closed = true;
          outcome = {failure: "javascript_error", reason};
        }
      })();
    }
    return {
      next(hasUnhandled, unhandledReason) {
        // A failed root never waits for host replies or dispatches queued work.
        // The bridge is already closed before diagnostic reflection can run.
        if (outcome && outcome.failure) return diagnostic(outcome.reason, outcome.failure);
        if (queue.length && active < 32) {
          active++;
          return shift(queue);
        }
        if (outstanding) return undefined;
        if (!outcome) return null;
        closed = true;
        if (hasUnhandled) return diagnostic(unhandledReason, "javascript_error");
        try { return '{"ok":true,"value":' + encode(outcome.value) + '}'; }
        catch (_) { return fail("invalid_result"); }
      },
      reply(reply) {
        const p = pending[reply.call];
        delete pending[reply.call];
        active--;
        outstanding--;
        if (reply.ok) p.resolve(reply.value);
        else p.reject(error(reply.error.code, reply.error.message));
      }
    };
  };
})()
