#!/usr/bin/env python3
"""Compare the results of tests/cases with those of the Scala version.

usage: cases.py [--check-gc[=N]] [--runner=COMMAND] MACHINE RIR_DIR TESTS_DIR TRUTH
       cases.py [--check-gc[=N]] [--runner=COMMAND] RANA_CASE --sources TESTS_DIR TRUTH

RIR_DIR: what `rana.DumpCode --cases` wrote for the tests; with --sources, the tests run from their sources. TESTS_DIR: the folder that holds `cases`; the programs run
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

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from directives import arguments, directives, standard_input

flags = [a for a in sys.argv[1:] if a.startswith("--")]
from_sources = "--sources" in flags
paths = [os.path.abspath(a) for a in sys.argv[1:] if not a.startswith("--")]
machine, tests, truth = paths[0], *paths[-2:]
runner = next((shlex.split(f[9:]) for f in flags if f.startswith("--runner=")), [])
options = [f for f in flags if f.startswith("--check-gc")]


slow = []


def expected():
    """name -> the actual result of the Scala version"""
    text = open(truth, encoding="utf-8").read()
    out = {}
    for m in re.finditer(r"^FAIL (\S+)\n     (.*?)(?=^(?:ok   |FAIL )\S+\n     expected|^ok   \S+\.rana$|^\d+/\d+ passed)", text, re.M | re.S):
        actual = re.search(r"(?: / actual |\nactual\n)(.*)\n", m[2], re.S)
        out[m[1]] = actual[1] if actual else m[2]
    for m in re.finditer(r"^ok   (\S+\.rana)$", text, re.M):
        lines = directives(os.path.join(tests, "cases", m[1]))
        want = [l[8:] for l in lines if l.startswith(";; out: ")] or [l[11:] for l in lines if l.startswith(";; expect: ")][:1]
        error = next((l[10:] for l in lines if l.startswith(";; error: ")), None)
        if m[1] not in out:
            out[m[1]] = "output " + "\n".join(want) if want or error is None else "error " + error
    return out


def one(item):
    name, want = item
    rir = None if from_sources else os.path.join(paths[1], name.removesuffix(".rana") + ".rir")
    if rir and not os.path.exists(rir):
        return "before evaluation", name, "", ""
    lines = directives(os.path.join(tests, "cases", name))
    data = standard_input(lines)
    args = [a.decode("utf-8", "replace") for a in arguments(lines)]
    mode = ["--test"] if ";; mode: test" in lines else []
    if from_sources:
        command = runner + [machine] + options + [f"cases/{name}"] + args
    else:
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
    # a test that did not become `@@none@@` in TRUTH names only a part of its error
    same = got == want or want.startswith("error ") and got.startswith("error ") and want[6:] in got
    return "passed" if same else "failed", name, want, got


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
