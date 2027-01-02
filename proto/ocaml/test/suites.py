#!/usr/bin/env python3
"""Runs test suites with the OCaml version. The failures listed in known-failures.txt are expected; any other failure
makes the exit code 1.

usage: suites.py --host HOST --rana COMMAND [--reference COMMAND] SUITE...

HOST names the part of known-failures.txt that applies. COMMAND is one shell-quoted argument, such as
"node dist/rana-node.js". Suites that the Scala version has too run its scripts in tools/, which take the path of one
executable: cli (with the tests of `rana lsp`, `rana serve` and Http.send) adversarial programs platform json wasi (with
test/wasi.py; on Node.js, that extensions have no files) workers (`rana bundle` in `wrangler dev`, with test/workers.py; WRANGLER is its command). The others:
  cases    `rana cases` on tests/cases and tests/scala-cases, and `rana fmt-cases` on every source of the tests
  lazy     `rana cases` on proto/ocaml/test/lazy
  traps    test/traps.py
  browser  the browser version, for which COMMAND is its directory: browser/test and test/browser.mjs, in Chrome and
           Firefox too if the variables CHROME and FIREFOX are their commands. With --host browser, `compare` is
           test/browser_compare.mjs
  compare  every case and program as a process of its own, and `rana fmt` and `doc` on some sources, with the same results as the
           --reference command; with the Scala version as the reference, `rana repl` and `rana lsp` too;
           on Node.js test/http.py too"""
import argparse, glob, os, re, shlex, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
import lsp_compare
from compare import ROOT, differences, prepare

HERE = os.path.dirname(os.path.abspath(__file__))


def known(host, suite):
    """name -> reason"""
    found = {}
    for line in open(os.path.join(HERE, "known-failures.txt")):
        if line.strip() and not line.startswith("#"):
            h, s, name, reason = line.rstrip("\n").split("\t")
            if (h, s) == (host, suite):
                found[name] = reason
    return found


def results(log):
    """The names after `ok` and `FAIL`, without what the scripts add: (exit ...), (rc=...), the output"""
    ok, bad = [], []
    for line in log.splitlines():
        m = re.match(r"(ok|FAIL) +(.*)", line)
        if m:
            name = re.sub(r" \((exit |exit code |rc=)\d+\b.*| \([\d.]+ m?s\)$| came -?\d+ ms before the end.*", "", m[2])
            (ok if m[1] == "ok" else bad).append((name, line))
    counts = [(int(a), int(b)) for a, b in re.findall(r"^(\d+)/(\d+) passed$", log, re.M)]
    if counts:  # these suites print what the programs write, which may look like a result (rana test)
        missing = sum(b - a for a, b in counts)
        if len(bad) != missing:
            bad = [(n, l) for n, l in bad if "(exit code " in l]
        if len(bad) != missing:
            bad.append(("the count", f"{missing} failures counted, {len(bad)} found in the log"))
    return ok, bad


def execute(command, cwd=ROOT, env={}):
    r = subprocess.run(command, cwd=cwd, env={**os.environ, **env}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return r.returncode, r.stdout.decode(errors="replace")


def rana_cases(rana, folder, *dirs):
    code, log = 0, ""
    for d in dirs:
        c, text = counted([*rana, "cases", d], folder)
        code |= c
        log += text
    return code, log


def counted(command, folder):
    code, log = execute(command, folder, {"LC_ALL": "C.UTF-8"})
    if not re.search(r"^\d+/\d+ passed$", log, re.M):
        log += f"FAIL {command[1]} {command[2]} stopped before its end (exit {code})\n"
    return code, log


def fmt_cases(rana):
    sources = [os.path.relpath(p, ROOT) for d in ("tests", "examples")
               for p in glob.glob(f"{ROOT}/{d}/**/*.rana", recursive=True)]
    return counted([*rana, "fmt-cases", *sorted(sources), "docs/reference.typ", "proto/ocaml/src/prelude.rana"], ROOT)


def parallel(commands):
    with ThreadPoolExecutor(3) as pool:
        done = list(pool.map(lambda c: execute(["node", "--stack-size=984", *c]), commands))
    names = [os.path.basename(c[0]) for c in commands]
    return max(c for c, _ in done), "".join(
        log + (f"FAIL {n}: exit code {c}\n" if c and "FAIL" not in log else "") for n, (c, log) in zip(names, done))


def run(suite, a):
    if a.host == "browser":
        rana = a.rana[0]
        if suite == "compare":
            return parallel([[f"{HERE}/browser_compare.mjs", a.reference[0], rana, f"{i}/3"] for i in (1, 2, 3)])
        real = [f"{b}={os.environ[b.upper()]}" for b in ("Chrome", "Firefox") if b.upper() in os.environ]
        return parallel([[f"{ROOT}/browser/test/{name}.mjs", rana, *args] for name, *args in (
            ["large"], ["run_tests", "tests/cases"], ["tokenize"], ["exit_codes"], ["diagnostics"], ["sample", "examples/sample"])]
            + [[f"{HERE}/browser.mjs", rana, *real]])
    script = {"RANA": a.rana[0], "RANA_JVM": a.rana[0], "RANA_TARGETS": "jvm"}
    tool = lambda name, *args: execute([f"{ROOT}/tools/test-{name}.sh", *args], env=script)
    if suite == "cases":
        with tempfile.TemporaryDirectory() as t:
            os.environb[b"RANA_TEST_BAD_UTF8"] = b"a\xffb"
            tests = prepare(t)
            code, log = rana_cases(a.rana, tests, "cases", "scala-cases")
            del os.environb[b"RANA_TEST_BAD_UTF8"]
            code2, log2 = fmt_cases(a.rana)
            return code | code2, log + log2
    if suite == "traps":
        return execute([f"{HERE}/traps.py", *a.rana])
    if suite == "lazy":
        return rana_cases(a.rana, HERE, "lazy")
    if suite == "compare":
        total, diffs = differences(a.reference, a.rana, os.cpu_count(), repl=a.host == "scala")
        log = [f"{total - len(diffs)}/{total} passed"]
        for path, (c1, o1, e1), (c2, o2, e2) in diffs:
            log += [f"FAIL {path}", *(f"  {w} {c} {(o + e)[:300]!r}" for w, c, o, e in
                                     (("reference", c1, o1, e1), ("this", c2, o2, e2)))]
        if a.host == "scala":
            total, bad = lsp_compare.compare(a.reference, a.rana)
            log += [f"{total - len(bad)}/{total} passed"]
            for name, (x, y) in bad.items():
                log += [f"FAIL lsp {name}", f"  reference {x}", f"  this {y}"]
            diffs += list(bad)
        if a.host == "node":
            code, text = execute([f"{HERE}/http.py", "--fetch", *a.rana])
            log += [text]
            diffs += [text] * code
        return int(bool(diffs)), "\n".join(log)
    if suite == "cli":
        code, log = tool("ocaml-tools", "cli", "lsp")
        own = lambda name: execute([f"{HERE}/{name}", *a.rana])
        for name, (c, l) in (("tools/test-http.sh", tool("http")), ("test/http.py", own("http.py")),
                             ("tools/test-serve.sh", tool("serve")), ("test/serve.py", own("serve.py"))):
            code |= c
            log += l + (f"FAIL {name}: exit code {c}\n" if c else "")
        return code, log
    if suite == "wasi" and a.host == "node":
        # the other program for Node.js too
        both = [a.rana, [re.sub(r"rana-node\.js$", "rana-wasi.js", w) for w in a.rana]]
        got = [execute([f"{HERE}/wasi.py", "--no-files", *c]) for c in both]
        return got[0][0] | got[1][0], got[0][1] + got[1][1]
    if suite == "wasi":
        with tempfile.TemporaryDirectory() as t:
            # the script takes one executable
            with open(f"{t}/rana", "w") as f:
                f.write(f'#!/bin/sh\nexec {shlex.join(a.rana)} "$@"\n')
            os.chmod(f"{t}/rana", 0o755)
            script["RANA_JVM"] = f"{t}/rana"
            (code, log), (code2, log2) = tool(suite), execute([f"{HERE}/wasi.py", *a.rana])
        return code | code2, log + log2
    if suite == "adversarial":
        return tool("ocaml-tools", suite)
    if suite == "workers":
        code, log = tool(suite)
        code2, log2 = execute([f"{HERE}/workers.py", *a.rana])
        for name, c in (("tools/test-workers.sh", code), ("test/workers.py", code2)):
            log2 += f"FAIL {name}: exit code {c}\n" if c else ""
        return code | code2, log + log2
    return tool({"json": "json-suite"}.get(suite, suite))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", required=True)
    ap.add_argument("--rana", required=True)
    ap.add_argument("--reference")
    ap.add_argument("suites", nargs="+")
    a = ap.parse_args()
    command = lambda c: [os.path.abspath(w) if "/" in w and os.path.exists(w) else w for w in shlex.split(c)]
    a.rana = command(a.rana)
    a.reference = a.reference and command(a.reference)
    failed = False
    for suite in a.suites:
        code, log = run(suite, a)
        ok, bad = results(log)
        expected = known(a.host, suite)
        new = [l for n, l in bad if n not in expected]
        if code != 0 and not bad or not (ok or re.search(r"passed$", log, re.M)):
            new.append(f"the suite ended with exit code {code} and no list of failures")
        if new:
            print(log)
            failed = True
        print(f"== {a.host} {suite}: {len(new)} new failures, {len(bad) - sum(n not in expected for n, _ in bad)} known")
        for line in new:
            print("  " + line[:300])
        names = {n for n, _ in bad}
        for n in expected:
            if n not in names:
                print(f"  passes now, or is gone; take it out of known-failures.txt: {n}")
        sys.stdout.flush()
    sys.exit(failed)


main()
