#!/usr/bin/env python3
"""Compare the results of tests/cases with those of the Scala version.

usage: cases.py [--check-gc[=N]] [--runner=COMMAND] MACHINE RIR_DIR TESTS_DIR TRUTH

RIR_DIR: what `rana.DumpCode --cases` wrote for the tests. TESTS_DIR: the folder that holds `cases`; the programs run
there. TRUTH: what `rana.CaseRunner` printed for a copy of the tests that expects `@@none@@` everywhere, so that each
failure shows the actual result. A test without a .rir file ended before evaluation (an error, or `mode: check`).
With --check-gc, a test that takes longer than 20 seconds is run again with a collection before each 997th allocation."""
import collections
import concurrent.futures
import os
import re
import shlex
import subprocess
import sys

flags = [a for a in sys.argv[1:] if a.startswith("--")]
machine, rirs, tests, truth = [os.path.abspath(a) for a in sys.argv[1:] if not a.startswith("--")]
runner = next((shlex.split(f[9:]) for f in flags if f.startswith("--runner=")), [])
options = [f for f in flags if not f.startswith("--runner=")]


slow = []


def unescape(s):
    named = {"n": b"\n", "r": b"\r", "t": b"\t"}
    one = lambda m: bytes([int(m[1], 16)]) if m[1] else named.get(m[2], m[2].encode())
    parts = re.split(r"(\\(?:x[0-9a-fA-F]{2}|.))", s)
    return b"".join(one(re.match(r"\\(?:x(..)|(.))", p)) if p[:1] == "\\" and len(p) > 1 else p.encode() for p in parts)


def directives(name):
    path = os.path.join(tests, "cases", name)
    path = os.path.join(path, "main.rana") if os.path.isdir(path) else path
    text = open(path, "rb").read().decode("utf-8", "replace").lstrip("\ufeff")
    return [l[1:] if l.startswith(";;; ") else l for l in text.split("\n")]


def expected():
    """name -> the actual result of the Scala version"""
    text = open(truth, encoding="utf-8").read()
    out = {}
    for m in re.finditer(r"^FAIL (\S+)\n     (.*?)(?=^(?:ok   |FAIL )\S+\n     expected|^ok   \S+\.rana$|^\d+/\d+ passed)", text, re.M | re.S):
        actual = re.search(r"(?: / actual |\nactual\n)(.*)\n", m[2], re.S)
        out[m[1]] = actual[1] if actual else m[2]
    for m in re.finditer(r"^ok   (\S+\.rana)$", text, re.M):
        lines = directives(m[1])
        want = [l[8:] for l in lines if l.startswith(";; out: ")] or [l[11:] for l in lines if l.startswith(";; expect: ")][:1]
        if m[1] not in out:
            out[m[1]] = "output " + "\n".join(want)
    return out


def one(item):
    name, want = item
    rir = os.path.join(rirs, name.removesuffix(".rana") + ".rir")
    if not os.path.exists(rir):
        return "before evaluation", name, "", ""
    lines = directives(name)
    stdin = [l[10:].encode() if l.startswith(";; stdin: ") else unescape(l[14:])
             for l in lines if l.startswith((";; stdin: ", ";; stdin-esc: "))]
    data = b"\n".join(stdin) + (b"" if not stdin or ";; stdin-noeol" in lines else b"\n")
    args = [a.decode("utf-8", "replace") for l in lines if l.startswith(";; args: ") for a in unescape(l[9:]).split()]
    mode = ["--test"] if ";; mode: test" in lines else []
    command = runner + [machine, "--capture"] + options + mode + [rir] + args
    run = lambda c, limit: subprocess.run(c, input=data, capture_output=True, cwd=tests, timeout=limit)
    try:
        r = run(command, 20 if "--check-gc" in command else 100)
    except subprocess.TimeoutExpired:
        if "--check-gc" not in command:
            return "failed", name, want, "timeout"
        slow.append(name)
        r = run([c.replace("--check-gc", "--check-gc=997") for c in command], 600)
    got = r.stdout.decode("utf-8", "replace").removesuffix("\n") or "crash: " + r.stderr.decode("utf-8", "replace")
    if got.startswith("unsupported "):
        return "unsupported", name, want, got[12:]
    return "passed" if got == want else "failed", name, want, got


with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    results = list(pool.map(one, expected().items()))
for kind, name, want, got in results:
    if kind == "failed":
        print(f"FAIL {name}\n  want {want}\n  got  {got}")
missing = collections.Counter(got for kind, _, _, got in results if kind == "unsupported")
for what, n in missing.most_common():
    print(f"unsupported {n:4} {what}")
if slow:
    print(f"collected before each 997th allocation: {len(slow)}: {' '.join(sorted(slow))}")
counts = collections.Counter(r[0] for r in results)
print(f"{len(results)} tests:", ", ".join(f"{n} {kind}" for kind, n in counts.most_common()))
sys.exit(1 if counts["failed"] else 0)
