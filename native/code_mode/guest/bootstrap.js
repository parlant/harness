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
  const includes = Function.prototype.call.bind(Array.prototype.includes);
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
  return async function (request) {
    const call = (name, args, label) => {
      if (typeof name !== "string" || !includes(request.capabilities, name))
        throw new TypeError("capability not declared");
      // Validate now as well as at the final output boundary; no effects occur.
      encode(args);
      const op = create(null);
      op.function = name;
      op.arguments = args;
      if (label !== undefined) {
        if (typeof label !== "string") throw new TypeError("label must be a string");
        op.label = label;
      }
      return op;
    };
    const h = create(null);
    h.call = call;
    h.plan = (operations, options = {}) => {
      if (!isArray(operations) || operations.length > 128) throw new TypeError("invalid operations");
      const plan = create(null);
      plan.type = "h.code.plan";
      plan.version = 1;
      plan.operations = operations;
      plan.on_error = options.on_error || "stop";
      if (options.reduce !== undefined) plan.reduce = options.reduce;
      return plan;
    };
    for (const [group, methods] of [
      ["fs", ["read", "write", "edit"]], ["exec", ["bash"]],
      ["history", ["search"]], ["agents", ["wait"]], ["signals", ["wait"]]
    ]) {
      const api = create(null);
      for (const method of methods) api[method] = (args, label) => call(group + "." + method, args, label);
      h[group] = freeze(api);
    }
    freeze(h);
    let fn;
    try { fn = new AsyncFunction("input", "h", "results", '"use strict";\n' + request.source); }
    catch (_) { return fail("syntax_error"); }
    let value;
    try { value = await fn(request.input, h, request.results); }
    catch (_) { return fail("javascript_error"); }
    try { return '{"ok":true,"value":' + encode(value) + '}'; }
    catch (_) { return fail("invalid_result"); }
  };
})()
