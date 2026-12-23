#!/usr/bin/env python3
"""Run the tests of tests/cases and tests/scala-cases as their directives say, without the Scala version.

usage: run_cases.py [--check-gc[=N]] RANA_CASE [PREFIX]
The lines that start with `;; ` in a test are those of `rana.CaseRunner`: `expect:` or `out:` (the output), `error:` and
`note:` (a code, or a part of the message), `warning:`, `no-warning`. tests/unsupported.txt lists the tests that need
what this version does not have yet; such a test must fail, so the list cannot grow old.
tests/different.txt lists the tests with an intended difference from the Scala version, and what is expected instead."""
import concurrent.futures, os, re, shutil, subprocess, sys, tempfile

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, here)
from directives import LANGUAGE_VERSION, VERSION, arguments, directives, standard_input

flags = [a for a in sys.argv[1:] if a.startswith("--")]
rest = [a for a in sys.argv[1:] if not a.startswith("--")]
runner, prefix = os.path.abspath(rest[0]), rest[1] if len(rest) > 1 else ""
repository = os.path.dirname(os.path.dirname(here))


def listed(name):
    """The first words of the lines of a list, and the rest of each line."""
    path = os.path.join(os.path.dirname(here), "tests", name)
    if not os.path.exists(path):
        return {}
    lines = [l.rstrip("\n") for l in open(path, encoding="utf-8")]
    return {l.split(" ", 1)[0]: l.partition(" ")[2].strip() for l in lines if l and not l.startswith("#")}


def fixtures(tests):
    """What git cannot hold on every system. Returns whether the system has file names that are not UTF-8."""
    os.makedirs(f"{tests}/bad_utf8_dir")
    os.makedirs(f"{tests}/cases/glob_fixture/.hdir", exist_ok=True)
    os.symlink(".", f"{tests}/cases/glob_fixture/loop")
    try:
        open(f"{tests}/bad_utf8_dir/".encode() + b"x\xff.txt", "w").close()
    except OSError:
        return False
    os.symlink(b"bad_utf8_dir/x\xff.txt", f"{tests}/bad_utf8_link".encode())
    return True


def is_code(w):
    return re.fullmatch(r"[EWR]\d{4}", w) is not None


def matches(want, message):
    return f"[{want}]" in message if is_code(want) else want in message


def problem(name):
    found = result(name)
    if os.path.basename(name) in unsupported:
        return None if found else "passes, but it is in unsupported.txt"
    return found


def result(name):
    """None if the test passes, else what is wrong."""
    lines = [l.replace("{VERSION}", VERSION).replace("{LANGUAGE_VERSION}", LANGUAGE_VERSION) for l in directives(name)]
    args = [os.fsencode(a) if isinstance(a, str) else a for a in arguments(lines)]
    r = subprocess.run([runner, *flags, name, *args], input=standard_input(lines), capture_output=True, timeout=300)
    got = r.stdout.decode("utf-8", "replace").removesuffix("\n")
    warnings = r.stderr.decode("utf-8", "replace")
    if r.returncode != 0:
        return f"exit code {r.returncode}: {warnings}"
    after = lambda start: [l[len(start):] for l in lines if l.startswith(start)]
    if ";; no-warning" in lines and warnings:
        return f"expected no warnings, but got {warnings}"
    missing = [w for w in after(";; warning: ") if not matches(w, warnings)]
    if missing:
        return f"no warning {missing}, but {warnings!r}"
    first = next((l for l in lines if l.startswith((";; expect: ", ";; error: "))), "")
    if os.path.basename(name) in different:
        want = different[os.path.basename(name)].replace("\\n", "\n")
    elif after(";; out: "):
        want = "output " + "\n".join(after(";; out: "))
    elif first.startswith(";; expect: "):
        want = "output " + first[11:]
    elif first.startswith(";; error: "):
        notes = all(": note: " + n in got for n in after(";; note: "))
        return None if got.startswith("error ") and matches(first[10:], got) and notes else f"expected {first}, but got {got}"
    else:
        return "has no expected result"
    return None if got == want else f"expected {want}\n  but got {got}"


unsupported, different = listed("unsupported.txt"), listed("different.txt")
work = tempfile.mkdtemp()
tests = os.path.join(work, "tests")
shutil.copytree(os.path.join(repository, "tests"), tests, symlinks=True)
os.chdir(tests)
has_any_name = fixtures(tests)
os.environ.update({"LC_ALL": "C.UTF-8"})
os.environb[b"RANA_TEST_BAD_UTF8"] = b"a\xffb"
names, left_out = [], []
for folder in ("cases", "scala-cases"):
    for f in sorted(os.listdir(folder)):
        path = f"{folder}/{f}"
        if not f.startswith(prefix) or not (f.endswith(".rana") or os.path.exists(f"{path}/main.rana")):
            continue
        needs_name = not os.path.isdir(path) and b"bad_utf8_" in open(path, "rb").read()
        (left_out if needs_name and not has_any_name else names).append(path)
with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    problems = list(pool.map(problem, names))
shutil.rmtree(work)
failed = [(n, p) for n, p in zip(names, problems) if p is not None]
for n, p in failed:
    print(f"FAIL {n}: {p}")
for n in left_out:
    print(f"left out: {n} (this system has no file names that are not UTF-8)")
count = len([n for n in names if os.path.basename(n) in unsupported])
print(f"{len(names) - len(failed)}/{len(names)} passed, {count} of them unsupported")
sys.exit(1 if failed else 0)
