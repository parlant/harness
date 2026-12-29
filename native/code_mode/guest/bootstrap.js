// Evaluated once in a fresh context, before any untrusted source runs.
(function () {
  "use strict";
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const stringify = JSON.stringify;
  const descriptors = Object.getOwnPropertyDescriptors;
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
  return function (request) {
    const allowed = new SetCtor(request.capabilities);
    const queue = [];
    const pending = create(null);
    let total = 0, active = 0, outstanding = 0, closed = false;
    let outcome;
    function error(code, message) {
      const e = new ErrorCtor(message);
      e.code = code;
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
        // Snapshot arguments at invocation, not when a queued call is dispatched.
        const id = ++total;
        pending[id] = {resolve, reject};
        outstanding++;
        push(queue, '{"call":' + id + ',"function":' + stringify(name) + ',"arguments":' + encoded + '}');
      });
    }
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
        }
        node = node[part];
      }
    }
    // Freeze only our namespace properties; generic call remains available for
    // unusual IDs that cannot be represented using property access.
    function seal(node) {
      const names = keys(node);
      for (let i = 0; i < names.length; i++) seal(node[names[i]]);
      freeze(node);
    }
    seal(tools);
    const api = query => call("$discover", query);
    let fn;
    try { fn = new AsyncFunction("input", "tools", "api", '"use strict";\n' + request.source); }
    catch (_) { outcome = {failure: "syntax_error"}; }
    if (fn) {
      // Captured async wrapper awaits genuine promises, including host replies.
      (async () => {
        try { outcome = {failure: null, value: await fn(request.input, tools, api)}; }
        catch (_) { outcome = {failure: "javascript_error"}; }
      })();
    }
    return {
      next() {
        if (queue.length && active < 32) {
          active++;
          return shift(queue);
        }
        if (outstanding) return undefined;
        if (!outcome) return null;
        closed = true;
        if (outcome.failure) return fail(outcome.failure);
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
