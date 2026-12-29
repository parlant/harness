#!/usr/bin/env python3
"""Exercise the installed/signed runner with fake callbacks and no H store."""
import json
import os
import select
import subprocess
import sys


def smoke(runner, source, value, capabilities, frames, expected):
    request = {"version": 2, "source": source, "input": value, "capabilities": capabilities}
    proc = subprocess.Popen([runner], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env={}, close_fds=True)
    try:
        def send(frame):
            proc.stdin.write((json.dumps(frame) + "\n").encode())
            proc.stdin.flush()  # EOF is cancellation: keep stdin open until final.

        def receive():
            if not select.select([proc.stdout], [], [], 12)[0]:
                raise AssertionError("Code Mode runner did not reply")
            line = proc.stdout.readline(1048577)
            if not line.endswith(b"\n") or len(line) > 1048576:
                raise AssertionError(f"Invalid runner frame: {line[:100]!r}")
            return json.loads(line)

        send(request)
        for call, reply in frames:
            actual = receive()
            assert actual == call, actual
            send(reply)
        actual = receive()
        assert actual == expected, actual
        assert proc.wait(timeout=3) == 0
        assert proc.stdout.read(1) == b"", "Output after final frame"
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        proc.stdin.close()
        proc.stdout.close()


def main():
    runner = os.path.abspath(sys.argv[1])
    smoke(runner, "return input.map(x => x * 2);", [2, 3], [], [],
          {"ok": True, "value": [4, 6]})
    smoke(runner,
          'const r = await tools.fs.read({path: input}); '
          'return r.value === "fixture" ? {live: true} : {live: false};',
          "fixture.txt", ["fs.read"],
          [({"call": 1, "function": "fs.read", "arguments": {"path": "fixture.txt"}},
            {"call": 1, "ok": True, "value": {"value": "fixture"}})],
          {"ok": True, "value": {"live": True}})
    smoke(runner,
          'try { await tools.fs.read({path: "fixture.txt"}); } '
          'catch (e) { return {code: e.code}; } return null;',
          None, ["fs.read"],
          [({"call": 1, "function": "fs.read", "arguments": {"path": "fixture.txt"}},
            {"call": 1, "ok": False, "error": {"code": "fixture_error", "message": "Fixture"}})],
          {"ok": True, "value": {"code": "fixture_error"}})
    print("Code Mode runner passed pure-JS, live callback and caught-error signed-runtime smoke")


if __name__ == "__main__":
    main()
