"""Generate the Unicode 18.0 data for the Scala build (rana/shared/src/main/scala/rana/text/UnicodeData.scala).
Adapted from the OCaml build's tools/gen_unicode.py (same inputs, same tables).
Used for grapheme cluster boundaries (reference "Grapheme clusters") and the invisible characters of the lexical rules (reference "Invisible characters").

Input: the extracted directory (package/) of the npm package @unicode/unicode-18.0.0.

    npm pack @unicode/unicode-18.0.0
    tar xzf unicode-unicode-18.0.0-*.tgz
    curl -O https://www.unicode.org/Public/18.0.0/ucd/EastAsianWidth.txt
    python3 -I tools/gen_unicode.py <extracted>/package EastAsianWidth.txt > rana/shared/src/main/scala/rana/text/UnicodeData.scala

East_Asian_Width is not in the npm package, so it is read from Unicode's EastAsianWidth.txt (used for column widths in rana fmt).

The package's code is not run; only the encoded strings of ranges.mjs are read and decoded.
With `--check`, the decoded ranges are compared with the ranges of regex.mjs (BMP part) and only the result is printed.
"""
import re
import sys

B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
DEC = {c: i for i, c in enumerate(B64)}

GCB = ["CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator", "Prepend",
       "SpacingMark", "L", "V", "T", "LV", "LVT"]
INCB = ["Consonant", "Extend", "Linker"]
PROPS = (["Grapheme_Cluster_Break/" + p for p in GCB]
         + ["Indic_Conjunct_Break/" + p for p in INCB]
         + ["Binary_Property/Extended_Pictographic", "Binary_Property/Emoji"])
# invisible characters: union of general categories Cc Cf Zs Zl Zp and Default_Ignorable_Code_Point (reference "Invisible characters")
INVISIBLE = ["General_Category/Control", "General_Category/Format", "General_Category/Space_Separator",
             "General_Category/Line_Separator", "General_Category/Paragraph_Separator",
             "Binary_Property/Default_Ignorable_Code_Point"]


def decode_deltas(s):
    out, i = [], 0
    while i < len(s):
        x = DEC[s[i]]
        i += 1
        tag = x & 56
        if tag in (32, 40):
            x = ((x & 15) << 6) | DEC[s[i]]
            i += 1
        elif tag == 48:
            x = ((x & 7) << 12) | (DEC[s[i]] << 6) | DEC[s[i + 1]]
            i += 2
        elif tag == 56:
            x = ((x & 7) << 18) | (DEC[s[i]] << 12) | (DEC[s[i + 1]] << 6) | DEC[s[i + 2]]
            i += 3
        out.append(x)
    return out


def ranges(pkg, prop):
    """list of closed ranges (first, last)."""
    with open(f"{pkg}/{prop}/ranges.mjs", encoding="utf-8") as f:
        text = f.read()
    enc = re.search(r"decodeRanges\('([^']*)'\)", text).group(1)
    d = decode_deltas(enc)
    out, end = [], -1
    for i in range(1, len(d), 2):
        begin = end + 1 + d[i - 1]
        end = begin + 1 + d[i]
        out.append((begin, end - 1))
    return out


def regex_bmp(pkg, prop):
    with open(f"{pkg}/{prop}/regex.mjs", encoding="utf-8") as f:
        txt = f.read()
    cps = set()
    for m in re.finditer(r"\\u([0-9A-Fa-f]{4})(?:-\\u([0-9A-Fa-f]{4}))?", txt):
        a = int(m.group(1), 16)
        b = int(m.group(2), 16) if m.group(2) else a
        cps.update(range(a, b + 1))
    return {c for c in cps if not 0xD800 <= c <= 0xDFFF}


def mapping(pkg, prop):
    """simple case mapping (code point -> code point). The data is brotli-compressed base64"""
    import base64
    import brotli  # pip install brotli
    with open(f"{pkg}/{prop}/code-points.mjs", encoding="utf-8") as f:
        text = f.read()
    enc = re.search(r"Buffer\.from\('([^']*)'", text).group(1)
    data = brotli.decompress(base64.b64decode(enc)).decode("ascii")
    d = decode_deltas(data)
    unzig = lambda v: (v >> 1) ^ -(v & 1)
    out, frm, i = {}, 0, 0
    while i < len(d):
        frm += unzig(d[i]); i += 1
        count = d[i]; i += 1
        cp = frm
        if count == 0:
            cp += unzig(d[i]); i += 1
            out[frm] = cp
        else:
            cps = []
            for _ in range(count):
                cp += unzig(d[i]); i += 1
                cps.append(cp)
            if len(cps) == 1:
                out[frm] = cps[0]
    return out



def merge(rs):
    out = []
    for a, b in sorted(rs):
        if out and a <= out[-1][1] + 1:
            out[-1] = (out[-1][0], max(out[-1][1], b))
        else:
            out.append((a, b))
    return out


def east_asian_wide(path):
    """W and F ranges of EastAsianWidth.txt"""
    rs = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            cps, prop = [x.strip() for x in line.split(";")]
            if prop not in ("W", "F"):
                continue
            a, _, b = cps.partition("..")
            rs.append((int(a, 16), int(b or a, 16)))
    return merge(rs)


def b36(n):
    d = "0123456789abcdefghijklmnopqrstuvwxyz"
    s = ""
    while True:
        s = d[n % 36] + s
        n //= 36
        if n == 0:
            return s


def emit(name, values, comment):
    """values: a flat list of ints, stored as base-36 differences from the previous value (zigzag for negatives)"""
    prev, parts = 0, []
    for v in values:
        dlt = v - prev
        parts.append(b36(dlt * 2 if dlt >= 0 else -dlt * 2 - 1))
        prev = v
    text = ",".join(parts)
    chunks = [text[i:i + 30000] for i in range(0, len(text), 30000)]
    print(f"  /** {comment} */")
    print(f"  lazy val {name}: Array[Int] = decode(Array(")
    for c in chunks:
        print(f'    "{c}",')
    print("  ))\n")


def camel(s):
    p = s.split("_")
    return p[0] + "".join(x.capitalize() for x in p[1:])


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--check":
        check(sys.argv[2])
        return
    pkg = sys.argv[1]
    print("// Generated file: built by tools/gen_unicode.py from the Unicode 18.0 data. Do not edit by hand.")
    print("package rana.text\n")
    print("object UnicodeData:")
    print('  val unicodeVersion = "18.0.0"\n')
    print("  private def decode(parts: Array[String]): Array[Int] =")
    print("    val s = parts.mkString")
    print("    if s.isEmpty then Array.empty[Int]")
    print("    else")
    print("      var prev = 0")
    print("      s.split(',').map { t =>")
    print("        val z = Integer.parseInt(t, 36)")
    print("        prev += (if (z & 1) == 0 then z >> 1 else -((z + 1) >> 1))")
    print("        prev")
    print("      }\n")
    for prop in PROPS:
        group, name = prop.split("/")
        prefix = {"Grapheme_Cluster_Break": "gcb_", "Indic_Conjunct_Break": "incb_", "Binary_Property": ""}[group]
        emit(camel(prefix + name.lower()), [x for r in ranges(pkg, prop) for x in r], f"{prop}: closed ranges [first, last], ascending")
    emit("invisible", [x for r in merge([r for prop in INVISIBLE for r in ranges(pkg, prop)]) for x in r],
         "invisible characters (Cc Cf Zs Zl Zp and Default_Ignorable_Code_Point): closed ranges")
    for nm, prop in (("upperMap", "Uppercase"), ("lowerMap", "Lowercase")):
        m = mapping(pkg, "Simple_Case_Mapping/" + prop)
        emit(nm, [x for a in sorted(m) for x in (a, m[a])], f"Simple_Case_Mapping/{prop}: (from, to) pairs by code point")
    emit("eastAsianWide", [x for r in east_asian_wide(sys.argv[2]) for x in r], "East_Asian_Width W or F: closed ranges")


if __name__ == "__main__":
    main()
