#!/usr/bin/env python3
"""Writes src/rx_tables.ml from the Unicode tables of Rust's regex-syntax crate, so that both agree on every class.
usage: regex-tables.py PATH/regex-syntax-0.8.12 [all | small]     small: without \\p{..}"""
import re, sys

U = sys.argv[1] + "/src/unicode_tables/"
small = sys.argv[2:] == ["small"]
CH = r"'(\\u\{[0-9a-f]+\}|\\.|[^\\])'"


def ch(s):
    return int(s[3:-1], 16) if s.startswith("\\u") else {"\\n": 10, "\\t": 9, "\\r": 13, "\\0": 0}.get(s, ord(s[-1]))


def read(f):
    return open(U + f + ".rs", encoding="utf-8").read()


def consts(f):
    return {m[1]: [(ch(a), ch(b)) for a, b in re.findall(r"\(\s*" + CH + r",\s*" + CH + r"\s*\)", m[2])]
            for m in re.finditer(r"pub const (\w+): &'static \[\(char, char\)\] =\s*&\[(.*?)\];", read(f), re.S)}


def by_name(f):
    m = re.search(r"pub const BY_NAME[^=]*=\s*&\[(.*?)\];", read(f), re.S)[1]
    return re.findall(r'\(\s*"([^"]+)",\s*(\w+)\s*,?\s*\)', m)


def leb(n):
    o = []
    while True:
        o.append(n & 127 | (128 if n > 127 else 0))
        n >>= 7
        if not n:
            return o


def pack(rs):
    o, at = [], 0
    for a, b in rs:
        o += leb(a - at) + leb(b - a)
        at = b + 1
    return o


def lit(bs):
    out, line = [], ""
    for b in bs:
        line += chr(b) if 32 < b < 127 and b not in (34, 92) else "\\%03d" % b
        if len(line) > 110:
            out.append(line)
            line = ""
    return '"' + "\\\n   ".join(out + [line]) + '"'


def norm(s):
    return re.sub(r"[ _-]", "", s.lower())


names, values = {}, {}
for a, b in re.findall(r'\("([^"]+)", "([^"]+)"\)', read("property_names")):
    names[a] = b
for m in re.finditer(r'\(\s*"(\w+)",\s*&\[(.*?)\],?\s*\)', read("property_values"), re.S):
    values[m[1]] = dict(re.findall(r'\(\s*"([^"]+)",\s*"([^"]+)"\s*,?\s*\)', m[2]))

tables, entries, size = [], {}, 0


def group(f, aliases, prefixes, one):
    global size
    cs = consts(f)
    for name, const in by_name(f):
        data = pack(cs[const])
        size += len(data)
        v = f"t{len(tables)}"
        tables.append(f"let {v} =\n  {lit(data)}\n")
        for a in {a for a, b in aliases.items() if b == name} | {norm(name)}:
            for p in prefixes:
                entries.setdefault(p + "=" + a, v)
            if one:
                entries.setdefault(a, v)


if not small:
    binary = {a: b for a, b in names.items() if a not in ("cf", "sc", "lc")}
    group("property_bool", binary, [], True)
    gc = values["General_Category"]
    group("general_category", gc, ["gc", "generalcategory"], True)
    group("script", values["Script"], ["sc", "script"], True)
    group("script_extension", values["Script"], ["scx", "scriptextensions"], False)
    for name, rs in (("any", [(0, 0x10FFFF)]), ("ascii", [(0, 127)])):
        entries[name] = f"t{len(tables)}"
        tables.append(f"let t{len(tables)} = {lit(pack(rs))}\n")

seen, folds, prev = set(), [], 0
pairs = {ch(m[1]): [ch(x) for x in re.findall(CH, m[2])]
         for m in re.finditer(r"\(" + CH + r", &\[(.*?)\]\)", read("case_folding_simple"))}
for c in sorted(pairs):
    if c not in seen:
        cls = sorted([c] + pairs[c])
        seen.update(cls)
        folds += leb(len(cls)) + leb(cls[0] - prev)
        prev = cls[0]
        for a, b in zip(cls, cls[1:]):
            folds += leb(b - a)

p = lambda f: pack(next(iter(consts(f).values())))
print("(* Unicode 16 tables from Rust's regex-syntax 0.8.12 (experiments/regex-tables.py). Each is a string of LEB128 numbers,\n"
      "   read by Rx.unpack; folds: for each class of equal letters its size, the distance to its first, the distances inside *)")
print("let word =\n  " + lit(p("perl_word")))
print("let digit =\n  " + lit(p("perl_decimal")))
print("let space =\n  " + lit(p("perl_space")))
print("let folds =\n  " + lit(folds))
print("".join(tables))
print("let properties =\n  [ " + ";\n    ".join(f'("{k}", {v})' for k, v in sorted(entries.items())) + " ]")
print(f"properties: {len(tables)} tables, {size} bytes, {len(entries)} names; folds {len(folds)} bytes", file=sys.stderr)
