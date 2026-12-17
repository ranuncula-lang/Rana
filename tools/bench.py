#!/usr/bin/env python3
"""Wall-clock time of commands (median of N runs, after one warm-up run). usage: bench.py N -- cmd... [--- cmd...]"""
import subprocess, sys, time, statistics, os
n = int(sys.argv[1])
cmds, cur = [], []
for a in sys.argv[3:]:
    if a == "---":
        cmds.append(cur); cur = []
    else:
        cur.append(a)
cmds.append(cur)
for cmd in cmds:
    subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    ts, inner = [], []
    for _ in range(n):
        t = time.perf_counter()
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=dict(os.environ, RANA_TIME="1"))
        ts.append(time.perf_counter() - t)
        for line in r.stderr.decode().splitlines():
            if line.startswith("rana: load and run"):
                inner.append(float(line.split()[4]))
    out = r.stdout.decode().strip().splitlines()
    print(f"{statistics.median(ts)*1000:8.1f} ms (min {min(ts)*1000:.1f})"
          + (f"  in-process {statistics.median(inner):.1f} ms" if inner else "")
          + f"  [{' '.join(os.path.basename(c) for c in cmd)}] -> {out[-1] if out else ''} (exit {r.returncode})")
