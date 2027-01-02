#!/usr/bin/env python3
"""WASI 0.1 of `extern`, beyond tests/wasi: no path leads out of the current folder, whatever links and `..` it has and
whatever changes meanwhile; and each call gives what it should. test/wasi/calls.rs makes the calls.

usage: wasi.py [--no-files] COMMAND...
With --no-files the command gives extensions no files, as on Node.js, and only that is tested.
A command with --dir=. runs the WASI version in a WASI host. Its interpreter makes some 30 calls a second, so the races
are shorter there; and it has no `rana serve`."""
import concurrent.futures, itertools, os, re, shutil, subprocess, sys, tempfile, threading, time
sys.path.pop(0)  # http.py beside this file is not the one of Python
import urllib.request

here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "wasi")
no_files = "--no-files" in sys.argv[:2]
command = [os.path.abspath(a) if os.path.exists(a) else a for a in sys.argv[1 + no_files:]]
in_host = "--dir=." in command
failures = 0
PROGRAM = '''project { entry: Main.main, },
calls: Text -> Io Text,
calls: extern "%s/calls.wasm" "calls",
main: do { t <- Io.read-file "%s/runs/%d", r <- calls t, Io.println r, },
'''
# the numbers of errors
BADF, EXIST, INVAL, ISDIR, LOOP, NAMETOOLONG, NOENT, NOTDIR, NOTEMPTY, NOTSOCK, NOTSUP, PERM, SPIPE, NOTCAPABLE, ILSEQ, ACCES = (
    8, 20, 28, 31, 32, 37, 44, 54, 55, 57, 58, 63, 70, 76, 25, 2)
CREAT, DIRECTORY, EXCL, TRUNC = 1, 2, 4, 8
FOLLOW, APPEND = 1, 1


def report(name, ok, shown=""):
    global failures
    failures += not ok
    print(f"ok   wasi {name}" if ok else f"FAIL wasi {name}: {shown}"[:3000], flush=True)


class Place:
    """a folder `work`, where the program runs, beside a folder `outside`"""

    def __enter__(self):
        self.top = tempfile.mkdtemp(prefix="rana-")
        self.count = itertools.count()
        self.work, self.outside = f"{self.top}/work", f"{self.top}/outside"
        os.makedirs(f"{self.work}/sub/deep")
        os.makedirs(f"{self.outside}/dir")
        os.mkdir(f"{self.top}/runs")
        for path, text in (("work/in.txt", "inside"), ("work/sub/in.txt", "inside sub"), ("outside/secret.txt", "outside"),
                           ("outside/dir/secret.txt", "outside"), ("secret.txt", "outside")):
            with open(f"{self.top}/{path}", "w") as f:
                f.write(text)
        shutil.copy(f"{here}/wasm_modules/calls.wasm", self.top)
        return self

    def __exit__(self, *_):
        shutil.rmtree(self.top)

    def command(self):
        """in a WASI host, the program sees the outside too; the extension may not"""
        if not in_host:
            return command
        i = command.index("--dir=.")
        return [*command[:i], f"--dir={self.top}", *command[i:]]

    def start(self, calls, **k):
        n = next(self.count)
        with open(f"{self.top}/runs/{n}.rana", "w") as f:
            f.write(PROGRAM % (self.top, self.top, n))
        with open(f"{self.top}/runs/{n}", "w") as f:
            f.write("\n".join("\t".join(map(str, c)) for c in calls))
        return subprocess.Popen([*self.command(), "run", f"{self.top}/runs/{n}.rana"], cwd=self.work, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **k)

    def run(self, calls, given=b""):
        p = self.start(calls, stdin=subprocess.PIPE)
        out, err = p.communicate(given, timeout=120)
        lines = out.decode().split("\n")[:-1]
        if p.returncode != 0 or len(lines) != len(calls):
            report("the program ended", False, (p.returncode, out, err))
        return lines + ["?"] * (len(calls) - len(lines))

    def expect(self, name, calls, given=b"", apart=False):
        """calls: each with its answer, a text, a number (the whole answer) or a function. With apart they do not depend
        on each other, and several programs make them at a time"""
        n = (os.cpu_count() or 1) if apart else 1
        with concurrent.futures.ThreadPoolExecutor(n) as pool:
            parts = list(pool.map(lambda i: self.run([c for c, _ in calls[i::n]], given), range(n)))
        got = [parts[i % n][i // n] for i in range(len(calls))]
        bad = [f"{c}: {g!r}, not {want!r}" for (c, want), g in zip(calls, got) if not (want(g) if callable(want) else g == str(want))]
        report(name, not bad, "\n  ".join(bad))

    def tree(self, folder):
        """all that is below a folder"""
        found = {}
        for d, ds, fs in os.walk(folder):
            for n in [".", *ds, *fs]:
                s = os.lstat(f"{d}/{n}")
                found[f"{d}/{n}"] = (s.st_mode, s.st_size, s.st_mtime_ns, s.st_nlink, s.st_ino)
        return found


def links(p):
    made = {
        "abs": p.outside, "abs-file": f"{p.outside}/secret.txt", "abs-inside": f"{p.work}/in.txt", "root": "/", "rel": "../outside",
        "rel-file": "../outside/secret.txt", "up": "..", "up-slash": "../", "here-up": "./sub/../..", "chain": "rel",
        "chain2": "sub/../chain", "sub/up2": "../..", "sub/deep/up3": "../../../outside", "middle": "sub/../../outside/dir",
        "sub-link": "sub", "back": "../work", "back-file": "../work/in.txt", "missing-out": "../outside/new.txt", "slashes": "..//outside/",
        "proc": "/proc/self/root", "proc-cwd": "/proc/self/cwd/..",
    }
    for name, target in made.items():
        os.symlink(target, f"{p.work}/{name}")
    os.symlink("loop", f"{p.work}/loop")


# paths that lead outside, but never to a file that is not of the test, should a call go through; TOP is the folder of
# the test. The calls that take the last name as it is (those on links) get them with `/x` at the end
OUT = ["..", "../", "../.", "../outside", "../outside/secret.txt", "../secret.txt", "./../secret.txt", "sub/../../secret.txt", "sub/deep/../../../secret.txt",
       "sub//..//../secret.txt", "../work/in.txt", "../work", "TOP", "TOP/secret.txt", "/TOP/outside/dir", "sub/../..", ".././work/in.txt"]
THROUGH = ["abs/secret.txt", "rel/secret.txt", "rel/../secret.txt", "up/secret.txt", "up/outside/secret.txt", "up-slash/secret.txt", "here-up/secret.txt",
           "chain/secret.txt", "chain2/secret.txt", "sub/up2/secret.txt", "sub/deep/up3/secret.txt", "middle/secret.txt", "middle/../secret.txt",
           "sub-link/up2/secret.txt", "sub-link/../../secret.txt", "back/in.txt", "back/../secret.txt", "rootTOP/secret.txt", "slashes/secret.txt", "procTOP/secret.txt",
           "proc-cwd/secret.txt", "abs/dir", "rel/dir/"]
LAST = ["abs", "abs-file", "abs-inside", "rel", "rel-file", "up", "up-slash", "here-up", "chain", "chain2", "sub/up2", "sub/deep/up3", "middle", "back",
        "back-file", "missing-out", "slashes", "proc-cwd", "abs/", "rel/", "up/", "rel/.", "sub-link/up2"]


def escapes():
    with Place() as p:
        links(p)
        before = p.tree(p.outside), p.tree(f"{p.top}/secret.txt"), os.lstat(p.top).st_mtime_ns
        refused = lambda g: g == str(PERM)
        calls = []
        for path in [x.replace("TOP", p.top) for x in OUT + THROUGH + LAST]:
            for flags in (0, TRUNC, CREAT, CREAT | TRUNC, DIRECTORY):
                for rights in ("r", "w", "rw"):
                    calls.append((("open", 3, FOLLOW, path, flags, rights, 0), refused))
            calls += [(("stat", 3, FOLLOW, path), refused), (("times", 3, FOLLOW, path, 1, 1, 5), refused), (("link", 3, FOLLOW, path, 3, "made"), refused)]
        for path in [x.replace("TOP", p.top) for x in OUT + THROUGH]:
            calls += [
                (("open", 3, 0, path, 0, "r", 0), refused), (("open", 3, 0, path, CREAT | EXCL, "w", 0), refused), (("stat", 3, 0, path), refused), (("times", 3, 0, path, 1, 1, 5), refused),
                (("mkdir", 3, path), refused), (("mkdir", 3, path + "/new"), refused), (("rmdir", 3, path), refused), (("unlink", 3, path), refused),
                (("readlink", 3, path, 100), refused), (("rename", 3, path, 3, "made"), refused), (("rename", 3, "in.txt", 3, path), refused),
                (("rename", 3, "sub", 3, path), refused), (("link", 3, 0, path, 3, "made"), refused), (("link", 3, 0, "in.txt", 3, path), refused),
                (("symlink", "in.txt", 3, path), refused)]
        p.expect(f"{len(calls)} calls that would leave the folder", calls, apart=True)
        # the target of a link may say anything that is not absolute; it is not followed outside
        calls = [(("symlink", f"{p.top}/secret.txt", 3, "made"), refused), (("readlink", 3, "abs", 100), refused), (("readlink", 3, "rel", 100), "0 ../outside"),
                  (("symlink", "../outside/secret.txt", 3, "made"), 0), (("open", 3, FOLLOW, "made", 0, "r", 0), refused), (("unlink", 3, "made"), 0)]
        # an open folder is a root of its own: `..` does not leave it
        calls += [(("open", 3, 0, "sub", DIRECTORY, "r", 0), "0 4")]
        for path in ("..", "../in.txt", "../../secret.txt", "deep/../../in.txt", "up2/secret.txt", "up2", "deep/up3", f"{p.top}/secret.txt"):
            calls += [(("open", 4, FOLLOW, path, 0, "r", 0), refused), (("stat", 4, FOLLOW, path), refused), (("open", 4, FOLLOW, path, CREAT, "w", 0), refused)]
        # a loop, and a byte 0, which ends a name for the system
        calls += [(("open", 3, FOLLOW, "loop", 0, "r", 0), LOOP), (("stat", 3, FOLLOW, "loop/x"), LOOP), (("open", 3, FOLLOW, "sub%00/../../secret.txt", 0, "r", 0), INVAL),
                  (("symlink", "a%00b", 3, "made"), INVAL), (("stat", 3, FOLLOW, "%ff"), ILSEQ), (("stat", 3, FOLLOW, "in.txt/../in.txt"), NOTDIR), (("stat", 3, 0, ""), NOENT)]
        p.expect("what links hold, `..` in an open folder, and bad names", calls)
        report("nothing outside has changed", before == (p.tree(p.outside), p.tree(f"{p.top}/secret.txt"), before[2])
               and sorted(os.listdir(p.top)) == ["calls.wasm", "outside", "runs", "secret.txt", "work"], sorted(os.listdir(p.top)))
        report("nothing in the folder has changed", not os.path.lexists(f"{p.work}/made") and open(f"{p.work}/in.txt").read() == "inside")
        p.expect("links that stay inside", [
            (("symlink", "sub/../in.txt", 3, "a"), 0), (("open", 3, FOLLOW, "a", 0, "r", 0), "0 4"), (("read", 4, 20), '0 "inside"'), (("close", 4), 0),
            (("open", 3, 0, "a", 0, "r", 0), LOOP), (("symlink", "deep/../in.txt", 3, "sub/b"), 0), (("open", 3, FOLLOW, "sub-link/b", 0, "r", 0), "0 4"),
            (("read", 4, 20), '0 "inside sub"'), (("stat", 3, 0, "a"), "0 type 7 size 13"), (("stat", 3, FOLLOW, "a"), "0 type 4 size 6"),
            (("stat", 3, 0, "sub-link/"), lambda g: g.startswith("0 type 3")), (("rmdir", 3, "sub-link/"), NOTDIR), (("symlink", "new", 3, "c"), 0),
            (("open", 3, FOLLOW, "c", CREAT | EXCL, "w", 0), EXIST), (("open", 3, FOLLOW, "c", CREAT, "w", 0), "0 5"), (("stat", 3, 0, "new"), "0 type 4 size 0")])


def race(calls, met):
    """a folder on the way becomes a link to the outside and back, all the time"""
    with Place() as p:
        os.mkdir(f"{p.work}/way")
        os.mkdir(f"{p.work}/way/dir")
        for d in ("way", "way/dir"):
            with open(f"{p.work}/{d}/secret.txt", "w") as f:
                f.write("inside")
        os.symlink("../outside", f"{p.work}/link")
        before = p.tree(p.outside)
        stop = threading.Event()

        def swap():
            while not stop.is_set():
                os.rename(f"{p.work}/way", f"{p.work}/kept")
                os.rename(f"{p.work}/link", f"{p.work}/way")
                os.rename(f"{p.work}/way", f"{p.work}/link")
                os.rename(f"{p.work}/kept", f"{p.work}/way")

        t = threading.Thread(target=swap)
        t.start()
        try:
            got = p.run(calls)
        finally:
            stop.set()
            t.join()
        # that the two states were met shows that the test does something
        ok = all("outside" not in g and met(g) for g in got)
        after = p.tree(p.outside)
        return ok, before == after, (got, sorted(k for k in {*before, *after} if before.get(k) != after.get(k)))


def races():
    both = lambda g: "inside" in g and str(PERM) in g
    runs = [(("race", 40000, "way/dir/secret.txt"), both), (("race", 40000, "way/secret.txt"), lambda g: True), (("race", 40000, "way/dir/../secret.txt"), lambda g: True),
            (("race-write", 20000, "way/made.txt"), lambda g: True), (("race-change", 5000, "way/dir"), lambda g: g == "true true"), (("race-change", 5000, "way"), lambda g: g == "true true")]
    if in_host:
        runs = [((c, n // 100, path), met) for (c, n, path), met in runs]
    with concurrent.futures.ThreadPoolExecutor((os.cpu_count() or 2) // 2 or 1) as pool:
        got = list(pool.map(lambda r: race([r[0]], r[1]), runs))
    report("a folder that turns into a link", all(ok for ok, _, _ in got), got)
    report("nothing outside has changed by then", all(same for _, same, _ in got), got)


def files():
    with Place() as p:
        any_ok = lambda g: g.startswith("0")
        p.expect("files", [
            (("prestat", 3), "0 0 ."), (("prestat", 4), f"{BADF} {BADF} "), (("open", 3, 0, "f", CREAT, "rw", 0), "0 4"), (("write", 4, "hello world"), "0 11"), (("tell", 4), "0 11"),
            (("seek", 4, -5, 2), "0 6"), (("read", 4, 20), '0 "world"'), (("read", 4, 20), '0 ""'), (("seek", 4, -1, 0), INVAL), (("seek", 4, -2**63, 0), INVAL), (("seek", 4, 0, 3), INVAL),
            (("pread", 4, 5, 0), '0 "hello"'), (("pwrite", 4, "J", 0), "0 1"), (("tell", 4), "0 11"), (("pread", 4, 20, 0), '0 "Jello world"'), (("size", 4, 5), 0), (("fstat", 4), "0 type 4 size 5"),
            (("allocate", 4, 0, 100), 0), (("fstat", 4), "0 type 4 size 100"), (("allocate", 4, 0, 10), 0), (("fstat", 4), "0 type 4 size 100"), (("sync", 4), "0 0"), (("advise", 4, 0, 1), 0),
            (("fdstat", 4), "0 type 4 flags 0 rights 42 0"), (("setflags", 4, 0), 0), (("setflags", 4, 1), NOTSUP),
            (("ftimes", 4, 1000000001, 2000000002, 5), 0), (("mtime", 3, 0, "f"), "0 1000000001 2000000002"), (("times", 3, 0, "f", 0, 3, 4), 0), (("mtime", 3, 0, "f"), "0 1000000001 3"),
            (("times", 3, 0, "f", 0, 0, 12), INVAL), (("times", 3, 0, "f", 0, 0, 8), 0), (("mtime", 3, 0, "f"), lambda g: int(g.split()[2]) / 1e9 > time.time() - 60),
            (("open", 3, 0, "f", 0, "r", 0), "0 5"), (("write", 5, "x"), NOTCAPABLE), (("open", 3, 0, "f", TRUNC, "w", 0), "0 6"), (("read", 6, 1), NOTCAPABLE), (("fstat", 5), "0 type 4 size 0"),
            (("open", 3, 0, "f", 0, "w", APPEND), "0 7"), (("write", 7, "abc"), "0 3"), (("write", 7, "def"), "0 3"), (("pwrite", 7, "x", 0), NOTSUP), (("read", 5, 10), '0 "abcdef"'),
            (("close", 5), 0), (("close", 5), BADF), (("read", 5, 1), BADF), (("renumber", 7, 4), 0), (("fdstat", 4), "0 type 4 flags 1 rights 40 0"), (("fdstat", 7), BADF), (("renumber", 4, 9), BADF),
            (("open", 3, 0, "f", CREAT | EXCL, "w", 0), EXIST), (("open", 3, 0, "f", DIRECTORY, "r", 0), NOTDIR), (("open", 3, 0, "f/", 0, "r", 0), NOTDIR), (("open", 3, 0, "none", 0, "r", 0), NOENT),
            (("open", 3, 0, "sub", 0, "rw", 0), ISDIR), (("open", 4, 0, "x", 0, "r", 0), NOTDIR), (("stat", 99, 0, "x"), BADF), (("open", 3, 0, "x" * 300, CREAT, "w", 0), NAMETOOLONG),
            (("read", 3, 1), ISDIR), (("write", 3, "x"), ISDIR), (("seek", 0, 0, 0), SPIPE), (("read", 1, 1), BADF), (("write", 0, "x"), BADF), (("fdstat", 0), "0 type 2 flags 0 rights 2 0"),
            (("shutdown", 1), NOTSOCK), (("shutdown", 50), BADF)])
        p.expect("folders", [
            (("mkdir", 3, "d"), 0), (("mkdir", 3, "d"), EXIST), (("mkdir", 3, "."), EXIST), (("mkdir", 3, "none/d"), NOENT), (("mkdir", 3, "d/é/"), 0), (("symlink", "x", 3, "d/l"), 0),
            (("open", 3, 0, "d", DIRECTORY, "r", 0), "0 4"), (("open", 4, 0, "f", CREAT, "w", 0), "0 5"), (("list", 4, 4096), "0 ..:3 .:3 f:4 l:7 é:3"), (("list", 4, 40), "0 ..:3 .:3 f:4 l:7 é:3"),
            (("list", 5, 100), NOTDIR), (("link", 4, 0, "f", 3, "hard"), 0), (("link", 4, 0, "f", 3, "hard"), EXIST), (("link", 4, 0, "é", 3, "h2"), ACCES), (("link", 4, 0, "f", 3, "h3/"), NOENT),
            (("rename", 4, "f", 3, "sub/g"), 0), (("rename", 4, "f", 3, "g"), NOENT), (("rename", 3, "sub", 3, "hard"), NOTDIR), (("rename", 3, "hard", 3, "sub"), ISDIR), (("rename", 3, "hard", 3, "h4/"), NOTDIR),
            (("rename", 3, "sub", 3, "moved/"), 0), (("stat", 3, 0, "moved/g"), "0 type 4 size 0"), (("rmdir", 3, "moved"), NOTEMPTY), (("rmdir", 3, "hard"), NOTDIR), (("unlink", 3, "moved"), ISDIR),
            (("unlink", 3, "hard/"), NOTDIR), (("unlink", 3, "hard"), 0), (("unlink", 3, "hard"), NOENT), (("unlink", 4, "l"), 0), (("rmdir", 4, "é"), 0), (("rmdir", 3, "d"), 0), (("list", 4, 99), any_ok),
            (("open", 4, 0, "f", CREAT, "w", 0), NOENT), (("readlink", 3, "in.txt", 9), INVAL), (("symlink", "abcdef", 3, "s"), 0), (("readlink", 3, "s", 4), "0 abcd"), (("symlink", "x", 3, "s"), EXIST)])


def clocks():
    near = lambda g: abs(int(g.split()[1]) / 1e9 - time.time()) < 60
    with Place() as p:
        soon, late = "1/30000000/0", "1/60000000000/0"
        begin = time.time()
        p.expect("clocks and poll_oneoff", [
            (("clock", 0), near), (("clock", 1), lambda g: g.startswith("0 ")), (("clock", 2), NOTSUP), (("clock", 9), INVAL), (("clockres", 0), "0 true"), (("clockres", 1), "0 true"), (("yield",), 0),
            (("poll", f"clock:7:{soon}"), "0 0:7:0:0"), (("poll", f"clock:7:{late}", f"clock:8:{soon}"), "0 0:8:0:0"), (("poll", "clock:1:0/1/1"), "0 0:1:0:0"), (("poll", "clock:1:2/1/0"), INVAL),
            (("poll",), INVAL), (("poll", "other:1:0"), INVAL), (("poll", "write:5:1", f"clock:7:{late}"), "0 2:5:0:0"), (("poll", "read:5:77", "write:6:3"), f"0 1:5:{BADF}:0 2:6:{NOTSUP}:0"),
            (("open", 3, 0, "in.txt", 0, "r", 0), "0 4"), (("poll", "read:9:4"), "0 1:9:0:6"), (("poll", "read:9:0", f"clock:7:{late}"), lambda g: re.fullmatch(r"0 1:9:0:[1-9]\d*", g)),
            (("read", 0, 50), '0 "typed"')], b"typed")
        report("a clock waits", 0.06 < time.time() - begin < 20, time.time() - begin)
        # standard input that comes later than the clock, and one that comes first
        p2 = p.start([("poll", "read:9:0", f"clock:7:{soon}"), ("poll", "read:9:0", f"clock:7:{late}")], stdin=subprocess.PIPE)
        time.sleep(1.5)
        running = p2.poll() is None
        out, _ = p2.communicate(b"x", timeout=20)
        report("poll_oneoff on standard input", running and re.fullmatch(rb"0 0:7:0:0\n0 1:9:0:1\n", out), (running, out))
        trapped = p.start([("outside-memory",)], stdin=subprocess.DEVNULL)
        _, err = trapped.communicate(timeout=20)
        report("an address outside the memory", trapped.returncode == 3 and b"trapped: an access outside the memory or a table" in err, err)


def serve():
    """requests are evaluated in child processes, which take more than one"""
    with Place() as p:
        with open(f"{p.top}/s.rana", "w") as f:
            f.write((PROGRAM % (p.top, p.top, 0)).split("main:")[0].replace("Main.main", "Main.handler") + """handler: Request -> Eff {Io} Response,
handler: \\req. do { r <- calls "open\\t3\\t1\\tin.txt\\t0\\tr\\t0\\nread\\t4\\t20\\nclose\\t4\\nopen\\t3\\t1\\t../secret.txt\\t0\\tr\\t0",
  pure (Response 200 [] (Bytes.of-text r)), },
""")
        with open(f"{p.top}/err", "wb") as err:
            server = subprocess.Popen([*command, "serve", "--port", "0", "../s.rana"], cwd=p.work, stdout=err, stderr=err)
        try:
            for _ in range(100):
                if m := re.search(r"listening on (http://127.0.0.1:\d+)", open(f"{p.top}/err").read()):
                    break
                time.sleep(0.1)
            got = [urllib.request.urlopen(m[1], timeout=20).read().decode() for _ in range(3)] if m else open(f"{p.top}/err").read()
            report("files in rana serve", got == [f'0 4\n0 "inside"\n0\n{PERM}'] * 3, got)
        finally:
            server.terminate()
            server.wait()


def without_files():
    with Place() as p:
        links(p)
        p.expect("no files", [((c, 3, *a), 52) for c, *a in (
            ("open", 0, "in.txt", 0, "r", 0), ("open", 1, "abs/secret.txt", 0, "r", 0), ("open", 0, "new", CREAT, "w", 0), ("stat", 0, "in.txt"), ("times", 1, "abs-file", 1, 1, 5),
            ("mkdir", "new"), ("unlink", "in.txt"), ("readlink", "rel", 9), ("list", 99))])


if no_files:
    without_files()
    sys.exit(failures != 0)
escapes()
races()
files()
clocks()
if not in_host:
    serve()
sys.exit(failures != 0)
