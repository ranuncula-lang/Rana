#!/usr/bin/env python3
"""What is said of a trap is the same on every host: the first line of each program in test/traps has the error, without
the place in the file; `...` at its end is the text of an engine. test/browser.mjs reads the same.
traps/wasm_modules/invalid.wasm is version.wasm with the wrong type of result in `f`.

usage: traps.py COMMAND..."""
import glob, os, re, subprocess, sys

here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "traps")
failures = 0
for path in sorted(glob.glob(f"{here}/*.rana")):
    name = os.path.basename(path)
    want = open(path).readline().removeprefix(";; expect: ").rstrip("\n")
    r = subprocess.run([*sys.argv[1:], "run", name], cwd=here, capture_output=True, text=True, timeout=120)
    got = re.sub(r"^\S+:\d+:\d+: ", "", r.stderr.split("\n")[0])
    ok = (got.startswith(want[:-3]) if want.endswith("...") else got == want) and r.returncode == (3 if "R0008" in want else 2)
    failures += not ok
    print(f"ok   {name}" if ok else f"FAIL {name} (exit {r.returncode})\n  expected {want}\n  but was  {got}", flush=True)
sys.exit(failures != 0)
