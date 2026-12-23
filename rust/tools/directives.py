"""Reads the tests in tests/cases: the lines that start with `;; ` say how to run them."""
import os
import re

project = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../src/project.rs")
VERSION = re.search(r'^pub const VERSION: &str = "(.*)";$', open(project, encoding="utf-8").read(), re.M)[1]
LANGUAGE_VERSION = ".".join(VERSION.split(".")[:2])


def unescape(s):
    named = {"n": b"\n", "r": b"\r", "t": b"\t"}
    one = lambda m: bytes([int(m[1], 16)]) if m[1] else named.get(m[2], m[2].encode())
    parts = re.split(r"(\\(?:x[0-9a-fA-F]{2}|.))", s)
    return b"".join(one(re.match(r"\\(?:x(..)|(.))", p)) if p[:1] == "\\" and len(p) > 1 else p.encode() for p in parts)


def directives(path):
    """The lines of a test, a file or a folder."""
    path = os.path.join(path, "main.rana") if os.path.isdir(path) else path
    text = open(path, "rb").read().decode("utf-8", "replace").lstrip("\ufeff")
    return [l[1:] if l.startswith(";;; ") else l for l in text.split("\n")]


def standard_input(lines):
    stdin = [l[10:].encode() if l.startswith(";; stdin: ") else unescape(l[14:])
             for l in lines if l.startswith((";; stdin: ", ";; stdin-esc: "))]
    return b"\n".join(stdin) + (b"" if not stdin or ";; stdin-noeol" in lines else b"\n")


def arguments(lines):
    return [a for l in lines if l.startswith(";; args: ") for a in unescape(l[9:]).split()]


def read_case(path):
    """The input of a test, for hosts without files: names and texts are bytes."""
    lines = directives(path)
    names = sorted(n for n in os.listdir(path) if n.endswith(".rana") and n[0] != "_") if os.path.isdir(path) else [""]
    files = []
    for n in names:
        file = os.path.join(path, n) if n else path
        text = open(file, "rb").read().replace(b"{VERSION}", VERSION.encode())
        text = text.replace(b"{LANGUAGE_VERSION}", LANGUAGE_VERSION.encode())
        files.append((os.path.basename(file).encode(), text))
    # the wasm modules that the sources name, with their paths
    base = path if os.path.isdir(path) else os.path.dirname(path)
    paths = sorted({p for _, text in files for p in re.findall(rb'extern\s+"([^"]*)"', text)})
    found = [(p, os.path.join(base.encode(), p)) for p in paths]
    modules = [(p, open(file, "rb").read()) for p, file in found if os.path.isfile(file)]
    mode = "test" if ";; mode: test" in lines else "check" if ";; mode: check" in lines else "run"
    return {"files": files, "modules": modules, "stdin": standard_input(lines), "args": arguments(lines), "mode": mode}
