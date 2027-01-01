#!/usr/bin/env python3
"""Compares `rana lsp` of two commands: each opens every source of the tests (those of cases/ and programs/ in a folder
of its own each, as the sources of a folder are one program), asks for hover, definition and completion at
names spread over it, and for its format; then an edit breaks the source. Every message must be the same.

usage: lsp_compare.py REFERENCE COMMAND [--step N]   N: ask at each N-th name of a file (default 40)"""
import argparse, glob, json, os, re, shlex, shutil, subprocess, tempfile
from concurrent.futures import ThreadPoolExecutor
from compare import ROOT


def requests(path, text, step):
    uri = {"uri": "file://" + path}
    yield "textDocument/didOpen", {"textDocument": {**uri, "languageId": "rana", "version": 1, "text": text}}, False
    places = [(n, m.start(), m.end()) for n, l in enumerate(text.split("\n")) for m in re.finditer(r"[^\s(){}\[\],;\"\\:]+", l)]

    def ask(places):
        for k, (line, a, b) in enumerate(places):
            at = lambda c: {"textDocument": uri, "position": {"line": line, "character": c}}
            yield "textDocument/hover", at(a), True
            yield "textDocument/definition", at(a), True
            if k % 5 == 0:
                yield "textDocument/completion", at(b), True

    yield from ask(places[::step])
    yield "textDocument/formatting", {"textDocument": uri}, True
    # an error in the middle; what was known before it is still offered
    lines = text.split("\n")
    middle = len(lines) // 2
    broken = "\n".join(lines[:middle] + ["no-such-name-here: nothing,"] + lines[middle:])
    yield "textDocument/didChange", {"textDocument": uri, "contentChanges": [{"text": broken}]}, False
    yield from ask(places[:: step * 5])
    yield "textDocument/didClose", {"textDocument": uri}, False


def conversation(files, step):
    out, n = [], 0
    add = lambda m: out.append(b"Content-Length: %d\r\n\r\n%s" % (len(m), m))

    def message(method, params, is_request):
        nonlocal n
        n += 1
        add(json.dumps({"jsonrpc": "2.0", **({"id": n} if is_request else {}), "method": method, "params": params}).encode())

    message("initialize", {"capabilities": {}}, True)
    for f in files:
        for r in requests(f, open(f, encoding="utf-8", newline="").read(), step):
            message(*r)
    message("shutdown", None, True)
    message("exit", None, False)
    return b"".join(out)


# built-in functions that `rana lsp` and `rana doc --prelude` of the Scala version do not know
NEW = ("Io.utc-offset", "Text.from-code-points")


def without_new(m):
    if isinstance(m.get("result"), dict) and "items" in m["result"]:
        m["result"]["items"] = [i for i in m["result"]["items"] if i["label"] not in NEW]
    return m


def answers(command, conv):
    r = subprocess.run([*command, "lsp", "--delay", "0"], input=conv, capture_output=True)
    out, i = [], 0
    while i < len(r.stdout):
        h = r.stdout.index(b"\r\n\r\n", i)
        n = int(r.stdout[i:h].split(b":")[1])
        out.append(without_new(json.loads(r.stdout[h + 4:h + 4 + n])))
        i = h + 4 + n
    return out, r.returncode, r.stderr


def compare(reference, command, step=40):
    """How many sources there are, and name -> the first differences of those whose messages are not the same"""
    temp = tempfile.TemporaryDirectory()
    names = {}
    for d in ("programs", "cases", "scala-cases", "fmt", "cli", "projects"):
        for k, f in enumerate(sorted(glob.glob(f"{ROOT}/tests/{d}/**/*.rana", recursive=True))):
            if b"\r" in open(f, "rb").read() or not valid(f):
                continue
            name = os.path.relpath(f, f"{ROOT}/tests")
            if d not in ("cli", "projects") and os.path.basename(f) != "main.rana":
                os.makedirs(f"{temp.name}/{d}{k}")
                f = shutil.copy(f, f"{temp.name}/{d}{k}/")
            names[f] = name
    groups = [list(names)[k::4] for k in range(4)]
    bad = {}
    with ThreadPoolExecutor(4) as pool:
        for first, second in pool.map(lambda g: [answers(c, conversation(g, step)) for c in (reference, command)], groups):
            if (len(first[0]), first[1]) != (len(second[0]), second[1]):
                bad["the number of messages and the exit code"] = [f"{len(w[0])} {w[1]} {w[2][-300:]}" for w in (first, second)]
            source = ""
            for x, y in zip(first[0], second[0]):
                if "params" in x:
                    source = names.get(x["params"].get("uri", "")[7:], source)
                if x != y:
                    bad.setdefault(source, [difference(x, y), difference(y, x)])
    return len(names), bad


def difference(x, y):
    """What is in x and not in y, for long lists of completions"""
    try:
        other = y["result"]["items"]
        return f"{x['id']}: " + str([i for i in x["result"]["items"] if i not in other] or "another order")[:600]
    except (KeyError, TypeError):
        return json.dumps(x, ensure_ascii=False)[:600]


def valid(f):
    try:
        return open(f, encoding="utf-8").read() is not None
    except UnicodeDecodeError:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--step", type=int, default=40)
    ap.add_argument("commands", nargs=2)
    a = ap.parse_args()
    total, bad = compare(*map(shlex.split, a.commands), a.step)
    for name, (x, y) in bad.items():
        print(f"FAIL {name}\n  reference {x}\n  this      {y}")
    print(f"{total - len(bad)}/{total} passed")
    raise SystemExit(bool(bad))


if __name__ == "__main__":
    main()
