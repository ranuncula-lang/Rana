#!/usr/bin/env python3
"""Run all tests from their sources with the same .wasm file in Wasmtime and in Chromium, and compare the results.

usage: hosts.py WASM RANA_CASE TESTS_DIR
Needs the Python package `wasmtime`, and Node.js with Playwright. RANA_CASE is the native command; tests that read files
(libraries, `extern`, `Io.read-file`) differ from it, because the .wasm file has no imports."""
import base64, concurrent.futures, json, os, struct, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from directives import read_case
import wasmtime

wasm, native, tests = map(os.path.abspath, sys.argv[1:])
os.chdir(tests)
names = sorted(n for n in os.listdir("cases") if n.endswith(".rana") or os.path.exists(f"cases/{n}/main.rana"))
cases = {n: read_case(f"cases/{n}") for n in names}

config = wasmtime.Config()
config.max_wasm_stack = 2 << 20  # not less than a browser has: see src/nest.rs
engine = wasmtime.Engine(config)
module = wasmtime.Module.from_file(engine, wasm)
assert not module.imports


def in_wasmtime(case):
    store = wasmtime.Store(engine)
    x = wasmtime.Instance(store, module, []).exports(store)
    parts = [case["stdin"], b"".join(a + b"\0" for a in case["args"])] + [p for f in case["files"] for p in f]
    data = b"".join(struct.pack("<I", len(p)) + p for p in parts)
    x["memory"].write(store, data, x["input"](store, len(data)))
    try:
        x["run_sources"](store, ["run", "check", "test"].index(case["mode"]), 0)
    except (wasmtime.Trap, wasmtime.WasmtimeError) as e:
        return ["trap", str(e).split("\n")[0]]
    read = lambda what: bytes(x["memory"].read(store, *(lambda a, n: (a, a + n))(*(x[f"{what}_{k}"](store) for k in ("ptr", "len")))))
    return [read("text").decode(), read("warnings").decode()]


def in_browser():
    b64 = lambda b: base64.b64encode(b).decode()
    jobs = [{"stdin": b64(c["stdin"]), "args": [a.decode("utf-8", "replace") for a in c["args"]], "mode": c["mode"],
             "files": [[b64(p) for p in f] for f in c["files"]]} for c in cases.values()]
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "browser_cases.cjs")
    r = subprocess.run(["node", script, wasm], input=json.dumps(jobs), capture_output=True, text=True, check=True)
    return json.loads(r.stdout)


def natively(name):
    c = cases[name]
    r = subprocess.run([native, f"cases/{name}"] + c["args"], input=c["stdin"], capture_output=True, timeout=100)
    return r.stdout.decode("utf-8", "replace").removesuffix("\n")


with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    browser = pool.submit(in_browser)
    truth = dict(zip(names, pool.map(natively, names)))
    first = dict(zip(names, pool.map(in_wasmtime, cases.values())))
second = dict(zip(names, browser.result()))
different = [n for n in names if first[n] != second[n]]
for n in different:
    print(f"DIFFERENT {n}\n  Wasmtime {first[n]}\n  Chromium {second[n]}")
traps = [n for n in names if first[n][0] == "trap"]
other = [n for n in names if first[n][0] != truth[n]]
print(f"{len(names)} tests: {len(names) - len(different)} the same in Wasmtime and Chromium, {len(traps)} traps: {' '.join(traps)}")
print(f"{len(other)} not as the native command: {' '.join(other)}")
sys.exit(1 if different or traps else 0)
