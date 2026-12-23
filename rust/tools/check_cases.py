#!/usr/bin/env python3
"""Checks trees with rana-check and compares the results with those of the Scala version.

usage: check_cases.py RANA_CHECK TRUTH_DIR OUT_DIR

TRUTH_DIR has prelude.rct, prelude.txt and NAME.rct, NAME.txt for each case, as rana.DumpCheck writes them. A result
is the same only if the whole text is: the types, the chosen implementations and the code.
"""
import collections
import os
import pathlib
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

USED_IMPLEMENTATION = re.compile(r'\(global "(?:[^"\\]|\\.)* @(?:[^"\\]|\\.)*"\)')


def read(path):
    """The lines of a result by kind, or None if there is no result."""
    if not path.exists():
        return None
    lines = path.read_text(encoding="utf-8").splitlines()
    kinds = collections.defaultdict(list)
    for line in lines[1:]:
        kinds[line.split("\t")[0]].append(line)
    return kinds


def difference(truth, found):
    """What the first kind of difference is."""
    if found is None:
        return "no result"
    if "error" in truth or "error" in found:
        a, b = (r["error"][0].split("\t")[1:] if "error" in r else ["ok"] for r in (truth, found))
        if b[0].startswith("unsupported"):
            return b[0]
        return f"error {a[0]} here {b[0]}" if a[0] != b[0] else f"place of error {a[0]}"
    kinds = [k for k in {**truth, **found} if truth[k] != found[k]]
    return "differs in " + " ".join(sorted(kinds))


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    binary, truth_dir, out = sys.argv[1], pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
    out.mkdir(parents=True, exist_ok=True)
    for old in out.glob("*.txt"):
        old.unlink()
    trees = sorted(p for p in truth_dir.glob("*.rct") if p.name != "prelude.rct")
    workers = os.cpu_count() or 1

    def check(part):
        # a crash of one case must not take the others with it
        command = [binary, str(out), str(truth_dir / "prelude.rct")]
        if subprocess.run(command + [str(p) for p in part], capture_output=True).returncode != 0:
            for p in part:
                if not (out / p.with_suffix(".txt").name).exists():
                    subprocess.run(command + [str(p)], capture_output=True)

    with ThreadPoolExecutor(workers) as pool:
        list(pool.map(check, [trees[i::workers] for i in range(workers)]))

    totals = collections.Counter()
    different = collections.defaultdict(list)
    implementations = 0
    for name in ["prelude"] + [p.stem for p in trees]:
        truth_path, found_path = truth_dir / f"{name}.txt", out / f"{name}.txt"
        truth, found = read(truth_path), read(found_path)
        group = "prelude" if name == "prelude" else "rejected" if "error" in truth else "accepted"
        totals[group] += 1
        if found is not None and truth_path.read_bytes() == found_path.read_bytes():
            totals[group, "same"] += 1
            implementations += len(USED_IMPLEMENTATION.findall(truth_path.read_text(encoding="utf-8")))
        else:
            different[group, difference(truth, found)].append(name)
    for group in ["prelude", "accepted", "rejected"]:
        same, total = totals[group, "same"], totals[group]
        print(f"{group}: {same} of {total} the same ({100 * same / max(total, 1):.1f}%)")
    print(f"uses of implementations in the results that are the same: {implementations}")
    for (group, what), names in sorted(different.items(), key=lambda d: (d[0][0], -len(d[1]))):
        print(f"{group}, {what}: {len(names)}: {' '.join(names[:12])}{' ...' if len(names) > 12 else ''}")


if __name__ == "__main__":
    main()
