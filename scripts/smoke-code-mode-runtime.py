#!/usr/bin/env python3
"""Exercise the installed/signed runner without model calls or an H store."""
import json
import os
import select
import subprocess
import sys

runner = os.path.abspath(sys.argv[1])
request = {"version": 1, "source": "return input.map(x => x * 2);",
           "input": [2, 3], "results": [], "capabilities": []}
proc = subprocess.Popen([runner], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL, env={}, close_fds=True)
try:
    proc.stdin.write((json.dumps(request) + "\n").encode())
    proc.stdin.flush()  # EOF is cancellation: keep stdin open until the reply.
    if not select.select([proc.stdout], [], [], 12)[0]:
        raise AssertionError("Code Mode runner did not reply")
    line = proc.stdout.readline(1048577)
    assert json.loads(line) == {"ok": True, "value": [4, 6]}, line
    assert proc.wait(timeout=3) == 0
finally:
    if proc.poll() is None:
        proc.kill()
    proc.wait()
    proc.stdin.close()
    proc.stdout.close()
