#!/usr/bin/env python3
"""Run every case of tests/cases and tests/scala-cases, and every program of tests/programs, with two rana commands
(the native version and the JVM version) and compare their standard output, standard error and exit codes.

usage: tools/compare_builds.py RANA_A RANA_B [--jobs N]

A case runs as rana.CaseRunner runs it: `rana run`, `rana check` (`;; mode: check`) or `rana test`
(`;; mode: test`), in the folder of the case, with the standard input of its `;; stdin:` and `;; stdin-esc:` lines and
the arguments of its `;; args:` lines. Each command runs in a copy of tests/ of its own, so the files that cases write
stay out of the checkout and the two runs do not meet. Prints the cases that differ and a count; exit code 1 if any
differ."""
import os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def unescape(s):
    """OCaml string escapes (\\xff, \\n, \\\\), as CaseRunner reads them: one byte per character"""
    out = bytearray()
    i = 0
    while i < len(s):
        c = s[i]
        if c == '\\' and i + 1 < len(s):
            d = s[i + 1]
            if d == 'x' and i + 3 < len(s):
                out.append(int(s[i + 2:i + 4], 16)); i += 4; continue
            out += {'n': b'\n', 't': b'\t', 'r': b'\r', '\\': b'\\', '"': b'"'}.get(d, ('\\' + d).encode())
            i += 2
            continue
        out += c.encode('latin-1') if ord(c) < 256 else c.encode()
        i += 1
    return bytes(out)


def cases():
    for d in ("tests/cases", "tests/scala-cases"):
        for n in sorted(os.listdir(os.path.join(root, d))):
            p = os.path.join(root, d, n)
            if n.endswith(".rana") or (os.path.isdir(p) and os.path.exists(os.path.join(p, "main.rana"))):
                yield p
    for n in sorted(os.listdir(os.path.join(root, "tests/programs"))):
        if n.endswith(".rana"):
            yield os.path.join(root, "tests/programs", n)


def plan(p):
    main = os.path.join(p, "main.rana") if os.path.isdir(p) else p
    lines = open(main, encoding="utf-8", errors="replace").read().split("\n")
    stdin = []
    for l in lines:
        if l.startswith(";; stdin: "):
            stdin.append(l[10:].encode("latin-1", errors="replace"))
        elif l.startswith(";; stdin-esc: "):
            stdin.append(unescape(l[14:]))
    data = b"\n".join(stdin) + (b"" if not stdin or ";; stdin-noeol" in lines else b"\n")
    args = [a for l in lines if l.startswith(";; args: ") for a in unescape(l[9:]).split(b" ") if a]
    mode = "test" if ";; mode: test" in lines else "check" if ";; mode: check" in lines else "run"
    return mode, data, args


def run(rana, tree, p, mode, data, args):
    cwd = os.path.join(tree, os.path.relpath(os.path.dirname(p), os.path.join(root, "tests")))
    try:
        r = subprocess.run([rana, mode, os.path.basename(p)] + args, input=data, cwd=cwd,
                           capture_output=True, timeout=300)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return "timeout", b"", b""


def main():
    # each case runs in its own folder: a command given by a relative path is taken from here
    a, b = [os.path.abspath(x) if os.sep in x else x for x in sys.argv[1:3]]
    jobs = int(sys.argv[sys.argv.index("--jobs") + 1]) if "--jobs" in sys.argv else os.cpu_count()

    work = tempfile.mkdtemp(prefix="rana-compare-")
    ta, tb = os.path.join(work, "a"), os.path.join(work, "b")
    shutil.copytree(os.path.join(root, "tests"), ta, symlinks=True)
    shutil.copytree(os.path.join(root, "tests"), tb, symlinks=True)

    def one(p):
        mode, data, args = plan(p)
        return p, run(a, ta, p, mode, data, args), run(b, tb, p, mode, data, args)

    diff = 0
    n = 0
    with ThreadPoolExecutor(max_workers=jobs) as ex:
        for p, ra, rb in ex.map(one, list(cases())):
            n += 1
            if ra != rb:
                diff += 1
                print(f"DIFF {os.path.relpath(p, root)}")
                for what, x, y in (("exit", ra[0], rb[0]), ("stdout", ra[1], rb[1]), ("stderr", ra[2], rb[2])):
                    if x != y:
                        print(f"  {what}: {x!r:.300}\n     vs: {y!r:.300}")
    shutil.rmtree(work, ignore_errors=True)
    print(f"compared {n} cases and programs: {n - diff} the same, {diff} different")
    sys.exit(1 if diff else 0)


main()
