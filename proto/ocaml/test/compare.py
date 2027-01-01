#!/usr/bin/env python3
"""Runs every case of tests/cases, tests/scala-cases and tests/programs, `rana fmt` and `rana doc` on some
sources, and with --repl every case as the input of `rana repl`, with two implementations of the rana command and compares the exit code, standard output and standard error
byte for byte.

usage: compare.py [--jobs N] [--repl] [--report FILE] SCALA_COMMAND OCAML_COMMAND

Each command is one shell-quoted argument, such as "node dist/rana-node.js". Works on a copy of tests/ in a temporary
folder, one copy for each command."""
import argparse, glob, os, re, shlex, shutil, subprocess, tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../.."))


def unescape(b):
    simple = {b"n": b"\n", b"r": b"\r", b"t": b"\t"}
    return re.sub(rb"\\(x[0-9a-fA-F]{2}|.)",
                  lambda m: bytes([int(m[1][1:], 16)]) if len(m[1]) == 3 else simple.get(m[1], m[1]), b)


def version():
    text = open(os.path.join(ROOT, "proto/ocaml/src/driver.ml")).read()
    return re.search(r'let version = "([^"]+)"', text)[1]


def prepare(folder):
    """The same additions as tools/test-cases.sh, and the versions filled in."""
    tests = os.path.join(folder, "tests")
    shutil.copytree(os.path.join(ROOT, "tests"), tests, symlinks=True)
    os.makedirs(tests + "/bad_utf8_dir", exist_ok=True)
    os.makedirs(tests + "/cases/glob_fixture/.hdir", exist_ok=True)
    open(os.fsencode(tests) + b"/bad_utf8_dir/x\xff.txt", "w").close()
    os.symlink(b"bad_utf8_dir/x\xff.txt", os.fsencode(tests) + b"/bad_utf8_link")
    os.symlink(".", tests + "/cases/glob_fixture/loop")
    full = version().encode()
    for at in ("cases", "scala-cases", "programs"):
        for d, _, names in os.walk(os.path.join(tests, at)):
            for n in names:
                if n.endswith(".rana"):
                    p = os.path.join(d, n)
                    old = open(p, "rb").read()
                    new = old.replace(b"{VERSION}", full)
                    new = new.replace(b"{LANGUAGE_VERSION}", full.rsplit(b".", 1)[0])
                    if new != old:
                        open(p, "wb").write(new)
    return tests


def cases(tests):
    for at in ("cases", "scala-cases", "programs"):
        for f in sorted(os.listdir(os.path.join(tests, at))):
            path = at + "/" + f
            is_dir = os.path.exists(os.path.join(tests, path, "main.rana"))
            if not is_dir and not f.endswith(".rana"):
                continue
            source = open(os.path.join(tests, path, "main.rana") if is_dir else os.path.join(tests, path), "rb").read()
            lines = [l[1:] if l.startswith(b";;; ") else l for l in source.split(b"\n")]
            stdin, args = [], []
            for l in lines:
                if l.startswith(b";; stdin: "):
                    stdin.append(l[10:])
                elif l.startswith(b";; stdin-esc: "):
                    stdin.append(unescape(l[14:]))
                elif l.startswith(b";; args: "):
                    args += [a for a in unescape(l[9:]).split(b" ") if a]
            end = b"" if not stdin or b";; stdin-noeol" in lines else b"\n"
            mode = b"test" if b";; mode: test" in lines else b"check" if b";; mode: check" in lines else b"run"
            yield path, [mode, path.encode(), *args], b"\n".join(stdin) + end, b"BAD_UTF8" in source
    for at in ("fmt", "programs", "cli", "projects"):
        for p in sorted(glob.glob(f"{tests}/{at}/**/*.rana", recursive=True)):
            path = os.path.relpath(p, tests)
            yield "fmt " + path, [b"fmt"], open(p, "rb").read(), False
            yield "doc " + path, [b"doc", path.encode()], b"", False


# inputs that no case has; `\xff` is not UTF-8
REPL_INPUTS = {
    "commands": b":help\n:type\n:type 1 2\n:type x: 1\n:foo\n:q\n1\n",
    "lines ending with CR LF": b"1 2\r\n\"a\"\r\n",
    "the exit code": b"Io.exit 300\nIo.exit 4\n1\n",
    "failures": b"/ 1 0\nundefined\nList.head []\n)\n(1\n",
    "a byte that is not UTF-8": b"\"\xff\"\n",
    "Io.read-line": b"Io.read-line\nabc\n1\n",
    "comments and commas": b";; c\n1 ;; c\n1,\nx: 1 ;; c\nx\n",
    "definitions again": b"type T: | A\nx: A\ntype T: | B\nx\n:defs\neffect E {op: Unit -> Num,}\n:defs\n",
}


def repl_cases(tests):
    for path, _, _, _ in cases(tests):
        f = os.path.join(tests, path)
        if path.endswith(".rana") and " " not in path:
            text = re.sub(rb"project \{[^}]*\},?\n?", b"", open(f, "rb").read())
            if len(text) < 100000:
                yield "repl " + path, [b"repl"], text + b"\nmain\n:type main\n:defs\nx: 1, y: 2\n+ x y\n:reset\nx\n", False
    for name, text in REPL_INPUTS.items():
        yield "repl: " + name, [b"repl"], text, False
    yield "doc --prelude", [b"doc", b"--prelude"], b"", False


def run(command, tests, case):
    _, args, stdin, bad_utf8 = case
    env = {**os.environb, b"LC_ALL": b"C.UTF-8"}
    if bad_utf8:  # only where it is used: wasmtime does not start with such a variable
        env[b"RANA_TEST_BAD_UTF8"] = b"a\xffb"
    try:
        r = subprocess.run([*map(os.fsencode, command), *args], cwd=tests, env=env, input=stdin, capture_output=True,
                           timeout=60)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return "timeout", b"", b""


def differences(first, second, jobs, repl=False):
    """How many cases there are, and (path, first's result, second's) of those whose results are not the same"""
    with tempfile.TemporaryDirectory() as t1, tempfile.TemporaryDirectory() as t2, ThreadPoolExecutor(jobs) as pool:
        folders = [prepare(t1), prepare(t2)]
        todo = list(cases(folders[0])) + (list(repl_cases(folders[0])) if repl else [])
        results = pool.map(lambda c: (c[0], *(run(x, f, c) for x, f in zip((first, second), folders))), todo)
        return len(todo), [r for r in results if r[1] != r[2]]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=os.cpu_count())
    ap.add_argument("--report", help="write both results of each difference here")
    ap.add_argument("--repl", action="store_true")
    ap.add_argument("scala")
    ap.add_argument("ocaml")
    a = ap.parse_args()
    commands = [[os.path.abspath(w) if os.path.exists(w) and "/" in w else w for w in shlex.split(c)]
                for c in (a.scala, a.ocaml)]
    total, diffs = differences(*commands, a.jobs, a.repl)
    outside = [r for r in diffs if b"[E0999]" in r[2][2] or b"[R0998]" in r[2][2]]
    print(f"{total - len(diffs)}/{total} the same")
    print(f"{len(outside)} use `extern` or Regex, which the prototype does not have")
    others = [r[0] for r in diffs if r not in outside]
    print(f"{len(others)} other differences", *others, sep="\n  ")
    if a.report:
        with open(a.report, "w") as o:
            for path, x, y in diffs:
                o.write(f"==== {path}\n")
                for who, (code, out, err) in (("scala", x), ("ocaml", y)):
                    o.write(f"-- {who} {code}\n{out.decode(errors='replace')}{err.decode(errors='replace')}\n")


if __name__ == "__main__":
    main()
