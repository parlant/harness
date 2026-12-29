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
                            stderr=subprocess.PIPE, env={"CODE_MODE_TEST_SECRET": "not-visible"},
                            close_fds=True)


def request(source, input=None, results=None, capabilities=None):
    return dict(version=1, source=source, input=input, results=results or [], capabilities=capabilities or [])


def exchange(frame):
    with start() as p:
        try:
            p.stdin.write(frame + b"\n")
            p.stdin.flush()  # Deliberately leave input OPEN, as an Elixir Port does.
            if not select.select([p.stdout], [], [], 11)[0]:
                raise AssertionError("runner failed to produce a bounded response")
            line = p.stdout.readline(LIMIT + 1)
            assert line.endswith(b"\n"), line
            assert len(line) <= LIMIT, len(line)
            assert p.wait(timeout=2) == 0
            assert p.stdout.read() == b""
            assert p.stderr.read() == b""
            return json.loads(line)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()


def execute(source, **kwargs):
    return exchange(json.dumps(request(source, **kwargs), ensure_ascii=False).encode())


class RunnerTests(unittest.TestCase):
    def assert_error(self, result, code=None):
        self.assertEqual(set(result), {"ok", "error"})
        self.assertIs(result["ok"], False)
        self.assertEqual(set(result["error"]), {"code", "message"})
        if code:
            self.assertEqual(result["error"]["code"], code)

    def test_pure_async_transform_and_reducer(self):
        self.assertEqual(execute("return (await Promise.resolve(input)).map(x => x * 2);", input=[2, 3]),
                         {"ok": True, "value": [4, 6]})
        self.assertEqual(execute("return results.map(x=>x.value).join(',');", results=[{"value":"a"},{"value":"b"}]),
                         {"ok": True, "value": "a,b"})
        self.assertEqual(execute("return input;", input={"emoji": "☃️", "escaped": "\u0000\n"})["value"],
                         {"emoji": "☃️", "escaped": "\u0000\n"})

    def test_descriptors_never_effects(self):
        value = execute("return h.plan([await h.fs.read({path: '/never-read'}, 'a'), h.call('exec.bash', {command:'not executed'})], {on_error:'continue', reduce:'return results;'});",
                        capabilities=["fs.read", "exec.bash"])
        self.assertEqual(value, {"ok": True, "value": {
            "type": "h.code.plan", "version": 1, "operations": [
                {"function":"fs.read", "arguments":{"path":"/never-read"}, "label":"a"},
                {"function":"exec.bash", "arguments":{"command":"not executed"}}],
            "on_error":"continue", "reduce":"return results;"}})
        names = ["fs.read", "fs.write", "fs.edit", "exec.bash", "history.search", "agents.wait", "signals.wait"]
        for name in names:
            with self.subTest(name=name):
                self.assertEqual(execute(f"return h.{name}({{}});", capabilities=names)["value"],
                                 {"function": name, "arguments": {}})
        self.assert_error(execute("return h.fs.read({path:'x'});"), "javascript_error")
        plan_source = "return h.plan(Array.from({length: input}, () => h.fs.read({path: 'x'})));"
        self.assertEqual(len(execute(plan_source, input=64, capabilities=["fs.read"])["value"]["operations"]), 64)
        self.assert_error(execute(plan_source, input=65, capabilities=["fs.read"]), "javascript_error")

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
        r = request("return 1;")
        r["extra"] = 1
        self.assert_error(exchange(json.dumps(r).encode()), "invalid_request")
        self.assert_error(execute(" " * 32769), "source_limit")
        self.assert_error(execute("return 1;", input="x" * LIMIT), "input_limit")
        self.assert_error(exchange(b'{"version":1,"source":"return 1;","input":' + b'['*200 + b'0' + b']'*200 + b',"results":[],"capabilities":[]}'), "invalid_request")

    def test_disconnect_cancels(self):
        with start() as p:
            p.stdin.write(json.dumps(request("while(true){}")).encode() + b"\n")
            p.stdin.flush()
            t = time.monotonic()
            p.stdin.close()
            self.assertEqual(p.wait(timeout=2), 0)
            self.assertLess(time.monotonic() - t, 2)

    def test_watchdog_blocked_output(self):
        with start() as p:
            p.stdin.write(json.dumps(request("return 'x'.repeat(900000);")).encode() + b"\n")
            p.stdin.flush()
            # Intentionally do not drain stdout. The independent watchdog must
            # stop even the main thread blocked writing the single response.
            self.assertEqual(p.wait(timeout=11), 124)

    def test_watchdog_incomplete_frame(self):
        with start() as p:
            p.stdin.write(b'{"version":')
            p.stdin.flush()
            self.assertTrue(select.select([p.stdout], [], [], 10)[0])
            self.assert_error(json.loads(p.stdout.readline()), "timeout")
            self.assertEqual(p.wait(timeout=2), 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
