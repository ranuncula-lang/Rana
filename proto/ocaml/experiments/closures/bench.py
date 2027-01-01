#!/usr/bin/env python3
"""The time of each program of this folder (milliseconds, the least of ROUNDS runs, start included), for several builds
in turn. usage: bench.py ROUNDS NAME=COMMAND... (each COMMAND takes `run FILE`); ONLY=fib,list for some programs"""
import os, shlex, subprocess, sys, time

here = os.path.dirname(os.path.abspath(__file__))
rounds = int(sys.argv[1])
hosts = [a.split("=", 1) for a in sys.argv[2:]]
names = os.environ.get("ONLY", "start,fib,text,map,sort,list,closure,effect").split(",")
print(" " * 24 + "".join("%9s" % n for n in names))
best = {}
for i in range(rounds):
    for n in names:
        for h, c in hosts:
            k = 5 if n == "start" else 1
            for _ in range(k):
                t = time.perf_counter()
                r = subprocess.run(shlex.split(c) + ["run", f"{here}/{n}.rana"], capture_output=True)
                t = (time.perf_counter() - t) * 1000
                if r.returncode:
                    sys.exit(f"{h} {n}: {r.stderr.decode()[-300:]}")
                best[h, n] = min(best.get((h, n), 1e9), t)
for h, _ in hosts:
    print("%-24s" % h + "".join("%9.0f" % best[h, n] if n != "start" else "%9.1f" % best[h, n] for n in names), flush=True)
