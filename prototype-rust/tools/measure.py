#!/usr/bin/env python3
"""Measure the Rust version against the released Rana and check that all hosts give the same results.

usage: measure.py RANA WASMTIME [REPEAT] [PROGRAMS]
  RANA      bin/rana of the unpacked release (the JVM version)
  WASMTIME  the wasmtime command
  PROGRAMS  letters: A to D (built in programs.rs), F and R (programs/fib32.rana and resume100k.rana,
            from their sources)
Needs GNU time (/usr/bin/time) for the peak memory, Node.js with Playwright for the browser, and these builds:
  cargo build --release --workspace
  cargo build --release -p rana-machine-wasm --target wasm32-unknown-unknown
Times are wall-clock times of whole processes, median (min-max); in the browser, of instantiation and the run.
"""
import hashlib, json, os, statistics, subprocess, sys, tempfile, time

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
rana, wasmtime = sys.argv[1:3]
repeat = int(sys.argv[3]) if len(sys.argv) > 3 else 5
letters = sys.argv[4] if len(sys.argv) > 4 else "FRABCD"
compiled = {"F": "fib32", "R": "resume100k"}
native = f"{here}/target/release/rana-machine"
sources = f"{here}/target/release/rana"
wasm = f"{here}/target/wasm32-unknown-unknown/release/rana_machine_wasm.wasm"
# the settings of this machine for Java would add messages and time
env = {k: v for k, v in os.environ.items() if k not in ("JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS")}
env["WASMTIME_LOG"] = "error"
tmp = tempfile.mkdtemp()
cwasm = f"{tmp}/m.cwasm"
subprocess.run([wasmtime, "compile", wasm, "-o", cwasm], check=True)


def once(cmd):
    log = f"{tmp}/time"
    t = time.perf_counter()
    r = subprocess.run(["/usr/bin/time", "-q", "-f", "%M", "-o", log] + cmd, env=env, capture_output=True, text=True)
    ms = (time.perf_counter() - t) * 1000
    assert r.returncode == 0, (cmd, r.stderr)
    return ms, int(open(log).read()), r.stdout.strip()


def on_wasmtime(letter, n, check=0, module=None):
    pre = ["--allow-precompiled", cwasm] if module == cwasm else [wasm]
    if letter in compiled:
        return [wasmtime, "run", "--invoke", "run_program"] + pre + [str("FR".index(letter)), str(check)]
    return [wasmtime, "run", "--invoke", "run_int"] + pre + [str(ord(letter)), str(n), str(check)]


def on_native(letter, n, check=0):
    options = [f"--check-gc={check}"] if check else []
    if letter in compiled:
        # the command `rana` has no checking mode
        return [native] + options + [f"{here}/programs/{compiled[letter]}.rir"] if check else [sources, f"{here}/programs/{compiled[letter]}.rana"]
    return [native] + options + [letter, str(n)]


def on_rana(letter, n):
    """the program of programs/ with this n"""
    if letter in compiled:
        return [rana, f"{here}/programs/{compiled[letter]}.rana"]
    name, full = {"A": ("fib32", 32), "B": ("sum", 1000000), "C": ("cycle", 1000000), "D": ("deep", 1000000)}[letter]
    text = open(f"{here}/programs/{name}.rana").read()
    path = f"{tmp}/{letter}{n}.rana"
    head, main = text.split("\nmain:")
    assert main.count(str(full)) == 1
    open(path, "w").write(head + "\nmain:" + main.replace(str(full), str(n)))
    return [rana, path]


hosts = {
    "released Rana (JVM)": on_rana,
    "native": on_native,
    "Wasmtime": on_wasmtime,
    "Wasmtime, precompiled": lambda l, n: on_wasmtime(l, n, 0, cwasm),
}
programs = [("F", 0), ("R", 0), ("A", 1), ("A", 32), ("B", 1000000), ("C", 100000), ("C", 1000000), ("D", 1000000)]
programs = [p for p in programs if p[0] in letters]
# the program, n and the interval of the checking mode
checked = [("R", 0, 9973), ("A", 12, 1), ("B", 500, 1), ("C", 500, 1), ("D", 500, 1)]
checked = [c for c in checked if c[0] in letters]

runs = {}
for _ in range(repeat):  # in turns, so that a slow phase of the machine meets all hosts
    for p in programs:
        for h, cmd in hosts.items():
            runs.setdefault((h, p), []).append(once(cmd(*p)))
jobs = [[l, n, 0] for l, n in programs] + [[l, n, c] for l, n, every in checked for c in (0, every)]
browser = json.loads(subprocess.run(["node", f"{here}/tools/browser.cjs", wasm, str(repeat)], input=json.dumps(jobs),
                                    capture_output=True, text=True, check=True).stdout)
name = f"Chromium {browser['version']}"
for p, rs in zip(programs, browser["runs"]):
    runs[(name, p)] = [(r["ms"], r["memoryKiB"], r["text"]) for r in rs]

for p in programs:
    results = {x[2] for h in [*hosts, name] for x in runs[(h, p)]}
    print(f"\n{p[0]} {p[1]} -> {' / '.join(results)}{'' if len(results) == 1 else '   DIFFERENT RESULTS'}")
    base = statistics.median(x[0] for x in runs[("released Rana (JVM)", p)])
    for h in [*hosts, name]:
        ts, mem = [x[0] for x in runs[(h, p)]], max(x[1] for x in runs[(h, p)])
        t = statistics.median(ts)
        print(f"  {h:28} {t:8.1f} ms ({min(ts):.1f}-{max(ts):.1f})  {t / base:5.2f}x  {mem / 1024:7.1f} MB")

print("\nchecking mode of the garbage collector (results without / with)")
ok = True
for i, (l, n, every) in enumerate(checked):
    in_browser = [{r["text"] for r in browser["runs"][len(programs) + 2 * i + c]} for c in (0, 1)]
    others = [{once(on_native(l, n, c))[2], once(on_wasmtime(l, n, c))[2]} for c in (0, every)]
    same = len(set().union(*in_browser, *others)) == 1
    ok = ok and same
    print(f"  {l} {n}: {others[0]} {others[1]} {'same in all hosts' if same else 'DIFFERENT'}")
sha = hashlib.sha256(open(wasm, "rb").read()).hexdigest()
print(f"\nwasm {sha[:16]}, the same file in the browser: {sha == browser['sha256']}; "
      f"compile in the browser {statistics.median(browser['compileMs']):.1f} ms")
for letter, n in programs:
    rest = [f"{here}/programs/{compiled[letter]}.rir"] if letter in compiled else [letter, str(n)]
    r = subprocess.run([native, "--stats"] + rest, capture_output=True, text=True)
    print(f"native {letter} {n}: {r.stderr.strip()}")
sys.exit(not ok)
