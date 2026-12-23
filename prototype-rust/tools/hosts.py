#!/usr/bin/env python3
"""Run all tests from their sources with the same .wasm file in Wasmtime and in Chromium, and compare the results.

usage: hosts.py WASM RANA_CASE TESTS_DIR
Needs the Python package `wasmtime`, and Node.js with Playwright. RANA_CASE is the native command; tests that read files
(libraries, `extern` with WASI, `Io.read-file`) differ from it, because the .wasm file has no imports."""
import base64, concurrent.futures, json, os, re, struct, subprocess, sys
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


def unpack(data):
    """The parts of a list: each after its length in four bytes."""
    parts, at = [], 0
    while at < len(data):
        (n,) = struct.unpack_from("<I", data, at)
        parts.append(data[at + 4:at + 4 + n])
        at += 4 + n
    return parts


class Modules:
    """Runs the functions of wasm modules (`extern`), as `Modules` in wasm/host.js does."""

    def __init__(self, modules):
        self.files, self.kept = dict(modules), {}

    def start(self, path):
        store = wasmtime.Store(engine)
        x = wasmtime.Instance(store, wasmtime.Module(engine, self.files[path]), []).exports(store)
        if "_initialize" in x:
            x["_initialize"](store)
        return store, x

    def call(self, path, name, io, args):
        try:
            if io and path not in self.kept:
                self.kept[path] = self.start(path)
            return 0, self.give_and_take(*(self.kept[path] if io else self.start(path)), name.decode(), args)
        except (wasmtime.Trap, wasmtime.WasmtimeError) as e:
            return 1, str(e).encode()

    def give_and_take(self, store, x, name, args):
        address = lambda n: n & 0xFFFF_FFFF
        place = x["alloc"](store, len(args))
        x["memory"].write(store, args, address(place))
        result = address(x[name](store, place, len(args)))
        at, n = struct.unpack("<ii", x["memory"].read(store, result, result + 8))
        value = bytes(x["memory"].read(store, address(at), address(at) + address(n)))
        if "dealloc" in x:
            x["dealloc"](store, place, len(args))
            x["dealloc"](store, at, n)
        return value


def in_wasmtime(case):
    store = wasmtime.Store(engine)
    x = wasmtime.Instance(store, module, []).exports(store)
    give = lambda data: x["memory"].write(store, data, x["input"](store, len(data)))
    read = lambda what: bytes(x["memory"].read(store, *(lambda a, n: (a, a + n))(*(x[f"{what}_{k}"](store) for k in ("ptr", "len")))))
    parts = [case["stdin"], b"".join(a + b"\0" for a in case["args"])] + [p for f in case["files"] + case["modules"] for p in f]
    give(b"".join(struct.pack("<I", len(p)) + p for p in parts))
    modules = Modules(case["modules"])
    try:
        waits = x["run_sources"](store, ["run", "check", "test"].index(case["mode"]), 0, len(case["files"]))
        while waits:
            kind, data = modules.call(*unpack(read("text")))
            give(data)
            waits = x["answer"](store, kind)
    except (wasmtime.Trap, wasmtime.WasmtimeError) as e:
        return ["trap", str(e).split("\n")[0]]
    return [read("text").decode(), read("warnings").decode()]


def in_browser():
    b64 = lambda b: base64.b64encode(b).decode()
    jobs = [{"stdin": b64(c["stdin"]), "args": [a.decode("utf-8", "replace") for a in c["args"]], "mode": c["mode"],
             "files": [[b64(p) for p in f] for f in c["files"]],
             "modules": [[p.decode(), b64(b)] for p, b in c["modules"]]} for c in cases.values()]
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
# each host has its own words for why a function of a module failed
plain = lambda result: [re.sub(r"(\[R0008\].* trapped: ).*", r"\1...", t, flags=re.S) for t in result]
different = [n for n in names if plain(first[n]) != plain(second[n])]
for n in different:
    print(f"DIFFERENT {n}\n  Wasmtime {first[n]}\n  Chromium {second[n]}")
traps = [n for n in names if first[n][0] == "trap"]
other = [n for n in names if first[n][0] != truth[n]]
print(f"{len(names)} tests: {len(names) - len(different)} the same in Wasmtime and Chromium, {len(traps)} traps: {' '.join(traps)}")
print(f"{len(other)} not as the native command: {' '.join(other)}")
sys.exit(1 if different or traps else 0)
