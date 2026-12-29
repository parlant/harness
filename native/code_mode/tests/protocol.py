#!/usr/bin/env python3
"""Black-box protocol/security regression tests. No shell/effect executor."""
import json
import os
import pathlib
import select
import subprocess
import time
import unittest

BINARY = os.environ.get("HI_CODE_MODE_BIN", str(pathlib.Path(__file__).parents[1] / "target/release/hi-code-mode"))
LIMIT = 1048576


def start():
    return subprocess.Popen([BINARY], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, bufsize=0, env={"CODE_MODE_TEST_SECRET": "not-visible"},
                            close_fds=True)


def request(source, input=None, capabilities=None):
    return dict(version=2, source=source, input=input, capabilities=capabilities or [])


def exchange(frame, host=None):
    with start() as p:
        try:
            p.stdin.write(frame + b"\n")
            p.stdin.flush()  # Deliberately leave input OPEN, as an Elixir Port does.
            while True:
                if not select.select([p.stdout], [], [], 125)[0]:
                    raise AssertionError("runner failed to produce a bounded response")
                line = p.stdout.readline(LIMIT + 1)
                assert line.endswith(b"\n"), line
                assert len(line) <= LIMIT, len(line)
                event = json.loads(line)
                if "call" not in event:
                    break
                assert set(event) == {"call", "function", "arguments"}, event
                assert isinstance(event["arguments"], dict), event
                assert host is not None, event
                reply = host(event)
                p.stdin.write(json.dumps(reply).encode() + b"\n")
                p.stdin.flush()
            assert p.wait(timeout=2) == 0
            assert p.stdout.read() == b""
            assert p.stderr.read() == b""
            return json.loads(line)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()


def execute(source, host=None, **kwargs):
    return exchange(json.dumps(request(source, **kwargs), ensure_ascii=False).encode(), host)

def success(call, value):
    return {"call": call["call"], "ok": True, "value": value}



class RunnerTests(unittest.TestCase):
    def assert_error(self, result, code=None):
        self.assertEqual(set(result), {"ok", "error"})
        self.assertIs(result["ok"], False)
        self.assertEqual(set(result["error"]), {"code", "message"})
        if code:
            self.assertEqual(result["error"]["code"], code)

    def test_pure_async_transform(self):
        self.assertEqual(execute("return (await Promise.resolve(input)).map(x => x * 2);", input=[2, 3]),
                         {"ok": True, "value": [4, 6]})
        self.assertEqual(execute("return input;", input={"emoji": "☃️", "escaped": "\u0000\n"})["value"],
                         {"emoji": "☃️", "escaped": "\u0000\n"})

    def test_live_branch_discovery_and_catch(self):
        calls = []
        def host(call):
            calls.append(call)
            if call["function"] == "$discover":
                return success(call, ["fs.read"])
            if call["function"] == "fs.read":
                return success(call, {"branch": "yes", "contents": "host data"})
            return {"call": call["call"], "ok": False,
                    "error": {"code": "denied", "message": "fake denial"}}
        result = execute("""
          const ids = await api({query: 'read'});
          const read = await tools.fs.read({path: input});
          if (read.branch !== 'yes') return 'wrong';
          try { await tools.call('editor.action', {text: read.contents}); }
          catch (e) { return {ids, code:e.code, message:e.message, isError:e instanceof Error}; }
        """, input="fake", capabilities=["fs.read", "editor.action"], host=host)
        self.assertEqual(result["value"], {"ids":["fs.read"], "code":"denied",
                                        "message":"fake denial", "isError":True})
        self.assertEqual([x["function"] for x in calls], ["$discover", "fs.read", "editor.action"])
        self.assertEqual(calls[-1]["arguments"], {"text":"host data"})

    def test_pending_calls_drain_including_continuations(self):
        calls = []
        def host(call):
            calls.append(call)
            return success(call, call["call"])
        result = execute("""
          tools.fs.read({n:1}).then(n => tools.fs.read({n:n+1}));
          return 'early';
        """, capabilities=["fs.read"], host=host)
        self.assertEqual(result, {"ok":True, "value":"early"})
        self.assertEqual([c["arguments"]["n"] for c in calls], [1,2])
        def fail(call):
            return {"call":call["call"], "ok":False, "error":{"code":"oops", "message":"no"}}
        self.assert_error(execute("tools.fs.read({}); return 1;", capabilities=["fs.read"], host=fail),
                          "oops")

    def test_snapshot_and_final_serialization_cannot_dispatch(self):
        calls = []
        def host(call):
            calls.append(call)
            return success(call, call["arguments"])
        result = execute("""
          const args = {text:'before'};
          const work = tools.fs.read(args);
          args.text = 'after';
          const value = await work;
          return new Proxy(value, {ownKeys(target) {
            tools.fs.read({text:'must not emit'}).catch(() => {});
            return Reflect.ownKeys(target);
          }});
        """, capabilities=["fs.read"], host=host)
        self.assertEqual(result, {"ok":True, "value":{"text":"before"}})
        self.assertEqual(len(calls), 1)

    def test_caught_promise_all_rejection_drains_all_64_calls(self):
        calls = []
        def host(call):
            calls.append(call)
            if call["call"] == 1:
                return {"call":1, "ok":False, "error":{"code":"denied", "message":"no"}}
            return success(call, call["call"])
        result = execute("""
          const work = Promise.all(Array.from({length:64}, (_,n) => tools.fs.read({n})));
          try { await work; } catch(e) { return e.code; }
        """, capabilities=["fs.read"], host=host)
        self.assertEqual(result, {"ok":True, "value":"denied"})
        self.assertEqual([c["call"] for c in calls], list(range(1,65)))

    def assert_early_error(self, source, functions, reply_id, diagnostic):
        # Leave siblings unanswered and stdin open. Final must arrive promptly,
        # not at the 120s deadline, and no queued calls may follow the failure.
        with start() as p:
            try:
                p.stdin.write(json.dumps(request(source, capabilities=["fs.read", "signals.wait"])).encode() + b"\n")
                for call_id, function in enumerate(functions, 1):
                    self.assertTrue(select.select([p.stdout], [], [], 10)[0])
                    call = json.loads(p.stdout.readline())
                    self.assertEqual(call["call"], call_id)
                    self.assertEqual(call["function"], function)
                self.assertFalse(select.select([p.stdout], [], [], .05)[0])
                p.stdin.write(json.dumps({"call":reply_id, "ok":False,
                                         "error":diagnostic}).encode() + b"\n")
                self.assertTrue(select.select([p.stdout], [], [], 3)[0])
                self.assertEqual(json.loads(p.stdout.readline()), {"ok":False, "error":diagnostic})
                self.assertEqual(p.wait(timeout=2), 0)
                self.assertEqual(p.stdout.read(), b"")
                self.assertEqual(p.stderr.read(), b"")
            finally:
                if p.poll() is None: p.kill(); p.wait()

    def test_uncaught_promise_all_rejection_stops_queued_and_active_calls(self):
        self.assert_early_error("""
          return await Promise.all(Array.from({length:64}, (_,n) => tools.fs.read({n})));
        """, ["fs.read"] * 32, 1, {"code":"denied", "message":"root failed"})

    def test_pending_wait_does_not_hide_root_diagnostic(self):
        self.assert_early_error("""
          tools.signals.wait({topic:'never-replied'}).then(() => tools.fs.read({late:true}));
          await tools.fs.read({});
        """, ["signals.wait", "fs.read"], 2,
            {"code":"missing_path", "message":"Supply input.path"})

    def test_root_throw_stops_before_queued_dispatch(self):
        self.assertEqual(execute("""
          tools.signals.wait({topic:'never-dispatched'});
          throw Error('root failed');
        """, capabilities=["signals.wait"]),
            {"ok":False, "error":{"code":"javascript_error", "message":"root failed"}})

    def test_root_failure_closes_bridge_before_later_microtasks(self):
        self.assertEqual(execute("""
          const reason = Error('root failed');
          Promise.resolve().then(() => {}).then(() => {}).then(() => {
            tools.fs.read(new Proxy({}, {ownKeys() {
              reason.message = 'bridge remained open';
              return [];
            }})).catch(() => {});
          });
          throw reason;
        """, capabilities=["fs.read"]),
            {"ok":False, "error":{"code":"javascript_error", "message":"root failed"}})

    def test_detached_rejection_tracker_does_not_stop_draining(self):
        calls = []
        def host(call):
            calls.append(call)
            return success(call, None)
        self.assertEqual(execute("""
          Promise.reject('detached failure');
          for (let n=0; n<64; n++) tools.fs.read({n});
          return 'root succeeded';
        """, capabilities=["fs.read"], host=host),
            {"ok":False, "error":{"code":"javascript_error", "message":"detached failure"}})
        self.assertEqual([c["call"] for c in calls], list(range(1,65)))

    def test_root_diagnostic_extraction_closes_bridge_with_pending_calls(self):
        self.assert_early_error("""
          tools.signals.wait({topic:'never-replied'});
          try { await tools.fs.read({}); }
          catch (reason) {
            throw new Proxy(reason, {getOwnPropertyDescriptor(target, key) {
              tools.fs.read(new Proxy({}, {ownKeys() {
                target.message = 'diagnostic dispatched work';
                return [];
              }})).catch(() => {});
              return Reflect.getOwnPropertyDescriptor(target, key);
            }});
          }
        """, ["signals.wait", "fs.read"], 2,
            {"code":"root_error", "message":"original diagnostic"})

    def test_bridge_handles_and_intrinsics_are_private(self):
        source = """
          globalThis.bridge = {next(){throw 'bad'}, reply(){throw 'bad'}};
          globalThis.pending = {}; globalThis.outcome = {value:'fake'};
          globalThis.run = globalThis.step = globalThis.reply = () => 'fake';
          globalThis.Promise = function(){throw 'bad'};
          JSON.stringify = JSON.parse = () => {throw 'bad'};
          Object.keys = Object.getOwnPropertyDescriptors = () => {throw 'bad'};
          Array.prototype.push = Array.prototype.shift = () => {throw 'bad'};
          Set.prototype.has = Set.prototype.add = Set.prototype.delete = () => {throw 'bad'};
          try { tools.fs.read = () => 'fake'; } catch (_) {}
          const a = await tools.fs.read({n:1});
          try { await tools.call('fs.read', {n:2}); }
          catch(e) { return {a, code:e.code, message:e.message}; }
        """
        def host(call):
            if call["call"] == 1: return success(call, "real")
            return {"call":call["call"], "ok":False, "error":{"code":"real_error", "message":"real message"}}
        self.assertEqual(execute(source, capabilities=["fs.read"], host=host),
                         {"ok":True, "value":{"a":"real", "code":"real_error", "message":"real message"}})

    def test_queue_concurrency_out_of_order_and_total_limit(self):
        with start() as p:
            try:
                source = """
                  const values = await Promise.all(Array.from({length:256}, (_,n) => tools.fs.read({n})));
                  try { await tools.fs.read({}); } catch (e) { return {values, code:e.code}; }
                """
                p.stdin.write(json.dumps(request(source, capabilities=["fs.read"])).encode() + b"\n")
                pending, count = [], 0
                for batch in range(8):
                    for _ in range(32):
                        self.assertTrue(select.select([p.stdout], [], [], 10)[0])
                        call = json.loads(p.stdout.readline())
                        self.assertEqual(set(call), {"call", "function", "arguments"})
                        pending.append(call)
                        count += 1
                    # No 33rd call until a host reply releases a slot.
                    self.assertFalse(select.select([p.stdout], [], [], .05)[0])
                    for call in reversed(pending):
                        p.stdin.write(json.dumps(success(call, call["arguments"]["n"])).encode() + b"\n")
                    pending.clear()
                final = json.loads(p.stdout.readline())
                self.assertEqual(final, {"ok":True, "value":{"values":list(range(256)), "code":"call_limit"}})
                self.assertEqual(count, 256)
                self.assertEqual(p.wait(timeout=3), 0)
                self.assertEqual(p.stdout.read(), b"")
            finally:
                if p.poll() is None: p.kill(); p.wait()

    def test_capabilities_arguments_and_namespace_collisions(self):
        self.assertEqual(execute("try { await tools.call('fs.read', {}); } catch(e) { return e.code; }")["value"],
                         "capability_denied")
        for args in ["null", "[]", "undefined", "{x:undefined}"]:
            self.assertEqual(execute(f"try {{ await tools.call('fs.read', {args}); }} catch(e) {{ return e.code; }}",
                                    capabilities=["fs.read"])["value"], "invalid_arguments")
        names = ["fs.read", "fs.write", "fs.edit", "exec.bash", "history.search", "agents.wait", "signals.wait",
                 "custom.name", "custom.name.child", "custom.length", "__proto__.constructor", "call.child"]
        for name in names:
            source = f"return await tools.{name}({{}});" if not name.startswith("call.") else f"return await tools.call('{name}', {{}});"
            self.assertEqual(execute(source, capabilities=names, host=lambda c: success(c, c["function"]))["value"], name)
        self.assertEqual(execute("return [typeof h, typeof results, typeof tools.plan];")["value"],
                         ["undefined", "undefined", "undefined"])

    def test_malformed_unknown_and_duplicate_replies(self):
        for reply in [
            {"call":99,"ok":True,"value":1},
            {"call":1,"ok":True},
            {"call":1,"ok":False,"error":{"code":"x"}},
            {"call":1,"ok":True,"value":1,"extra":0},
        ]:
            self.assert_error(execute("return await tools.fs.read({});", capabilities=["fs.read"],
                                      host=lambda c: reply), "protocol_error")
        self.assert_error(execute("await tools.fs.read({}); return await tools.fs.read({});",
                                 capabilities=["fs.read"], host=lambda c: {"call":1,"ok":True,"value":1}),
                          "protocol_error")

    def test_delayed_host_reply_exceeds_old_deadline(self):
        def host(call):
            time.sleep(9)
            return success(call, "delayed")
        self.assertEqual(execute("return await tools.fs.read({});", capabilities=["fs.read"], host=host),
                         {"ok":True, "value":"delayed"})

    def test_pending_host_disconnect(self):
        with start() as p:
            p.stdin.write(json.dumps(request("await tools.fs.read({}); await tools.fs.write({});",
                                            capabilities=["fs.read", "fs.write"])).encode() + b"\n")
            self.assertTrue(select.select([p.stdout], [], [], 10)[0])
            self.assertEqual(json.loads(p.stdout.readline())["function"], "fs.read")
            p.stdin.close()
            self.assertEqual(p.wait(timeout=2), 0)
            self.assertEqual(p.stdout.read(), b"")

    @unittest.skipUnless(os.environ.get("CODE_MODE_SLOW_TESTS"), "120s host deadline")
    def test_pending_host_deadline_no_late_calls(self):
        with start() as p:
            p.stdin.write(json.dumps(request("await tools.fs.read({}); await tools.fs.write({});",
                                            capabilities=["fs.read", "fs.write"])).encode() + b"\n")
            self.assertTrue(select.select([p.stdout], [], [], 10)[0])
            self.assertEqual(json.loads(p.stdout.readline())["function"], "fs.read")
            self.assertTrue(select.select([p.stdout], [], [], 123)[0])
            self.assert_error(json.loads(p.stdout.readline()), "timeout")
            self.assertEqual(p.wait(timeout=2), 0)
            self.assertEqual(p.stdout.read(), b"")

    def test_public_error_diagnostics(self):
        for source, code, message in [
            ("throw new Error('missing required path');", "javascript_error", "missing required path"),
            ("throw 'please supply a query';", "javascript_error", "please supply a query"),
            ("throw {code:'bad_path',message:'Use a relative path',stack:'private',cause:'private'};",
             "bad_path", "Use a relative path"),
            ("throw {code:'x'.repeat(100),message:'☃'.repeat(4000)};", "x"*80, "☃"*2730),
            ("throw '😀'.repeat(3000);", "javascript_error", "😀"*2048),
            ("throw '\\ud800';", "javascript_error", "�"),
        ]:
            self.assertEqual(execute(source), {"ok":False,"error":{"code":code,"message":message}})
        for source in ["return await tools.fs.read({});", "tools.fs.read({}); return 1;"]:
            self.assertEqual(execute(source, capabilities=["fs.read"], host=lambda c: {
                "call":c["call"], "ok":False, "error":{"code":"missing_file", "message":"Check input.path"}}),
                {"ok":False,"error":{"code":"missing_file", "message":"Check input.path"}})
        self.assertNotEqual(execute("return (;")["error"]["message"], "Code Mode syntax_error")
        self.assertEqual(execute("return await tools.fs.read({});", capabilities=["fs.read"], host=lambda c: {
            "call":c["call"], "ok":False, "error":{"code":"z"*100,"message":"m"*9000}}),
            {"ok":False,"error":{"code":"z"*80,"message":"m"*8192}})
        # A handled rejection must not mask a different unhandled diagnostic.
        self.assertEqual(execute("const p=Promise.reject('handled'); Promise.reject('unhandled'); p.catch(()=>{}); return 1;")["error"]["message"],
                         "unhandled")

    def test_hostile_error_inspection_never_coerces_or_emits(self):
        sources = [
            "throw {get code(){throw 'getter'},get message(){throw 'getter'},toString(){throw 'coerce'},toJSON(){throw 'serialize'}};",
            "throw Object.create({code:'inherited',message:'inherited'});",
            "throw {code:{toString(){throw 'coerce'}}, message:{toString(){throw 'coerce'}}};",
            "throw new Proxy({}, {getOwnPropertyDescriptor(){throw 'trap'}});",
            "throw new Proxy({}, {getOwnPropertyDescriptor(){tools.fs.read({}).catch(()=>{}); return undefined}});",
        ]
        for source in sources:
            self.assertEqual(execute(source, capabilities=["fs.read"]),
                             {"ok":False,"error":{"code":"javascript_error","message":"Code Mode javascript_error"}})
        self.assertEqual(execute("throw {get code(){throw 'getter invoked'}, message:'own data'};")["error"],
                         {"code":"javascript_error","message":"own data"})
        self.assertEqual(execute("Object.defineProperty(Error.prototype,'code',{set(){throw Error('setter invoked')}}); return await tools.fs.read({});",
                                capabilities=["fs.read"], host=lambda c: {"call":c["call"],"ok":False,
                                "error":{"code":"real_code","message":"real message"}})["error"],
                         {"code":"real_code","message":"real message"})
        self.assertEqual(execute("Object.getOwnPropertyDescriptor=()=>({value:'fake'}); String.prototype.slice=()=> 'fake'; JSON.stringify=()=> 'fake'; throw Error('real');")["error"]["message"], "real")

    def test_burst_limit_reentrancy_and_namespace_freezing(self):
        calls = []
        def host(call):
            calls.append(call)
            return success(call, None)
        result = execute("""
          const pending = [];
          let inspected = false;
          const args = new Proxy({}, {ownKeys() {
            if (inspected) return [];
            inspected = true;
            for(let i=0;i<257;i++) pending.push(tools.fs.read({}).catch(e=>e.code));
            return [];
          }});
          let code;
          try { await tools.fs.read(args); } catch(e) { code=e.code; }
          const values = await Promise.all(pending);
          return {code, rejected:values.filter(x=>x==='call_limit').length};
        """, capabilities=["fs.read"], host=host)
        self.assertEqual(result, {"ok":True,"value":{"code":"call_limit","rejected":1}})
        self.assertEqual([c["call"] for c in calls], list(range(1,257)))
        self.assertEqual(execute("""
          return [Object.isFrozen(tools), Object.isFrozen(tools.fs), Object.isFrozen(tools.fs.read),
                  Object.isFrozen(tools.call), Object.isFrozen(Function.prototype),
                  Object.isFrozen(Object.prototype), Object.getPrototypeOf(tools.fs)===null];
        """, capabilities=["fs.read"])["value"], [True,True,True,True,False,False,True])

    def test_syntax_and_rejection(self):
        self.assert_error(execute("return (;"), "syntax_error")
        self.assert_error(execute("throw new Error('secret');"), "javascript_error")
        self.assert_error(execute("await Promise.reject('secret');"), "javascript_error")
        self.assert_error(execute("await new Promise(()=>{});"), "pending_promise")

    def test_infinite_and_jobs(self):
        self.assert_error(execute("while(true) {}"), "guest_limit")
        self.assert_error(execute("while(true) { await Promise.resolve(); }"))
        self.assert_error(execute("function f(){ return f(); } return f();"))

    def test_allocation(self):
        self.assert_error(execute("let xs=[]; while(true) xs.push(new Uint8Array(1024*1024));"))
        self.assert_error(execute("return new ArrayBuffer(100*1024*1024);"))

    def test_no_ambient_apis(self):
        names = ["process", "require", "fetch", "WebSocket", "Deno", "Bun", "std", "os",
                 "console", "print", "setTimeout", "Date", "Atomics", "WebAssembly", "load", "readFile"]
        src = "return [" + ",".join("typeof " + name for name in names) + "];"
        self.assertEqual(execute(src)["value"], ["undefined"] * len(names))
        self.assert_error(execute("return await import('std');"))
        self.assert_error(execute("return (new Function('return process'))();"))

    def test_strict_serialization(self):
        sources = ["return;", "return NaN;", "return Infinity;", "return 1n;",
                   "return {x:undefined};", "return [undefined];", "return new Array(2);",
                   "return ()=>1;", "return Symbol('x');", "let x={}; x.x=x; return x;",
                   "return {get x(){return 1;}};", "return {toJSON(){return 1;}};",
                   "return new Map();", "let x={}; Object.defineProperty(x,'secret',{value:1}); return x;",
                   "return {[Symbol('x')]:1};", "let x=[]; x.extra=1; return x;"]
        for source in sources:
            with self.subTest(source=source):
                self.assert_error(execute(source), "invalid_result")
        # Captured serializer intrinsics survive mutation of global/prototype APIs.
        self.assert_error(execute("JSON.stringify=()=> 'null'; Number.isFinite=()=>true; return NaN;"), "invalid_result")
        self.assert_error(execute("Object.prototype.toJSON=()=>0; return {x:undefined};"), "invalid_result")
        self.assertEqual(execute("JSON.stringify=()=> 'null'; return {x:1};")["value"], {"x":1})
        self.assertEqual(execute("Object.prototype.failure='corrupt'; return 1;")["value"], 1)

    def test_output_limits(self):
        self.assert_error(execute("return 'x'.repeat(1048576);"))
        self.assert_error(execute("return '☃'.repeat(400000);"), "output_limit")
        # Exactly 1 MiB including the envelope and LF is accepted; one more is not.
        self.assertEqual(len(execute("return 'x'.repeat(1048553);")["value"]), 1048553)
        self.assert_error(execute("return 'x'.repeat(1048554);"), "output_limit")
        self.assert_error(execute("return '\\u0000'.repeat(200000);"))
        self.assertEqual(len(execute("return 'x'.repeat(10000);")["value"]), 10000)
        self.assert_error(execute("let x={}; for(let i=0;i<100;i++) x={x}; return x;"), "invalid_result")

    def test_bad_requests(self):
        for frame in [b"{}", b"not json", b"[]", b"\xff", b"{} {}", b'{"version":1,"version":1}']:
            with self.subTest(frame=frame):
                self.assert_error(exchange(frame), "invalid_request")
        for field in ["version", "source", "input", "capabilities"]:
            r = request("return 1;")
            del r[field]
            self.assert_error(exchange(json.dumps(r).encode()), "invalid_request")
        r = request("return 1;")
        r["version"] = 1
        self.assert_error(exchange(json.dumps(r).encode()), "invalid_request")
        r = request("return 1;")
        r["results"] = []
        self.assert_error(exchange(json.dumps(r).encode()), "invalid_request")
        r = request("return 1;")
        r["extra"] = 1
        self.assert_error(exchange(json.dumps(r).encode()), "invalid_request")
        self.assert_error(execute(" " * 32769), "source_limit")
        self.assert_error(execute("return 1;", input="x" * LIMIT), "input_limit")
        self.assert_error(exchange(b'{"version":1,"source":"return 1;","input":' + b'['*200 + b'0' + b']'*200 + b',"capabilities":[]}'), "invalid_request")

    def test_disconnect_cancels(self):
        with start() as p:
            p.stdin.write(json.dumps(request("while(true){}")).encode() + b"\n")
            p.stdin.flush()
            t = time.monotonic()
            p.stdin.close()
            self.assertEqual(p.wait(timeout=2), 0)
            self.assertLess(time.monotonic() - t, 2)

    @unittest.skipUnless(os.environ.get("CODE_MODE_SLOW_TESTS"), "121s watchdog")
    def test_watchdog_blocked_output(self):
        with start() as p:
            p.stdin.write(json.dumps(request("return 'x'.repeat(900000);")).encode() + b"\n")
            p.stdin.flush()
            # Intentionally do not drain stdout. The independent watchdog must
            # stop even the main thread blocked writing the single response.
            self.assertEqual(p.wait(timeout=124), 124)

    @unittest.skipUnless(os.environ.get("CODE_MODE_SLOW_TESTS"), "120s deadline")
    def test_watchdog_incomplete_frame(self):
        with start() as p:
            p.stdin.write(b'{"version":')
            p.stdin.flush()
            self.assertTrue(select.select([p.stdout], [], [], 123)[0])
            self.assert_error(json.loads(p.stdout.readline()), "timeout")
            self.assertEqual(p.wait(timeout=2), 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
