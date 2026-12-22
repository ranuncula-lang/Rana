#!/usr/bin/env python3
"""Checks programs from their sources with rana-check and compares the results with those of the Scala version.

usage: source_cases.py RANA_CHECK TRUTH_DIR OUT_DIR FILE|FOLDER...

TRUTH_DIR has what `rana.DumpCheck` wrote for the same programs: NAME.txt is what the checker finds, and NAME.diag the
warnings and the error as `rana` shows them. Both must be the same to the byte.
"""
import collections
import os
import pathlib
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor


def main():
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    binary, truth, out = sys.argv[1], pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
    names = {pathlib.Path(p).name.removesuffix(".rana"): p for p in sys.argv[4:]}
    for old in out.glob("*.*"):
        if old.suffix in (".txt", ".diag"):
            old.unlink()

    def check(part):
        # a crash of one program must not take the others with it
        command = [binary, "--sources", str(out)]
        if subprocess.run(command + [names[n] for n in part], capture_output=True).returncode != 0:
            for n in part:
                if not (out / f"{n}.diag").exists():
                    subprocess.run(command + [names[n]], capture_output=True)

    workers = os.cpu_count() or 1
    order = sorted(names)
    with ThreadPoolExecutor(workers) as pool:
        list(pool.map(check, [order[i::workers] for i in range(workers)]))

    read = lambda p: p.read_bytes() if p.exists() else None
    counts = collections.Counter()
    different = collections.defaultdict(list)
    for n in ["prelude"] + order:
        kinds = ["txt"] if n == "prelude" else ["diag", "txt"]
        if n != "prelude" and read(truth / f"{n}.diag").splitlines()[-1] != b"ok":
            kinds = ["diag"]
        kind = "prelude" if n == "prelude" else "accepted" if "txt" in kinds else "rejected"
        counts[kind] += 1
        wrong = [k for k in kinds if read(truth / f"{n}.{k}") != read(out / f"{n}.{k}")]
        if wrong:
            different[kind, " ".join(wrong)].append(n)
    for kind, total in counts.items():
        same = total - sum(len(v) for (k, _), v in different.items() if k == kind)
        print(f"{kind}: {same} of {total} the same")
    for (kind, what), found in different.items():
        print(f"{kind}, differs in {what}: {len(found)}: {' '.join(found[:40])}")
    sys.exit(1 if different else 0)


if __name__ == "__main__":
    main()
