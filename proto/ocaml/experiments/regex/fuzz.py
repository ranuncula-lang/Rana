#!/usr/bin/env python3
"""Random patterns and texts through Rust's regex (ORACLE) and another engine; counts and shows the differences.
usage: fuzz.py SEED COUNT ORACLE COMMAND..."""
import random, subprocess, sys

r = random.Random(int(sys.argv[1]))
ATOMS = ["a", "b", "ab", "é", "日", "É", "ſ", "K", ".", r"\w", r"\d", r"\s", r"\W", r"\D", r"\S", r"\b", r"\B", "^", "$", r"\A", r"\z", "1", " ",
         "[ab]", "[^a]", "[a-c1]", r"[^\w]", r"[\d\s-]", "[[:alpha:]]", r"[\w&&[^a]]", "[a-z--b]", "[é-日]", r"\p{L}", r"\pN", r"\P{Greek}", r"\p{Lu}",
         "()", r"\x61", r"\u{e9}", r"\n", r"\.", "-", r"\b{start}", r"\b{end}", r"\<", "]", ",", r"[\]a]", "[]a]", "[a-]"]
BAD = ["[", "(", ")", "*", "{", r"\q", "[b-a]", "a{3,1}", "(?=a)", r"\1", "(?<n>a)(?<n>b)", r"\p{Foo}", "(?<1>a)", "[a", "a{", "a{2", "(?z)", r"\x{zz}"]


def pat(d):
    k = r.random()
    if d <= 0 or k < 0.3:
        return r.choice(ATOMS)
    if k < 0.55:
        return pat(d - 1) + pat(d - 1)
    if k < 0.68:
        return "(?:" + pat(d - 1) + "|" + pat(d - 1) + ")"
    if k < 0.78:
        return "(" + pat(d - 1) + ")"
    if k < 0.8:
        return f"(?P<n{r.randrange(10**6)}>" + pat(d - 1) + ")"
    if k < 0.84:
        return f"(?{r.choice(['i', 'm', 's', 'U', 'x', 'im', 'i-s', 's-i'])}:" + pat(d - 1) + ")"
    return "(?:" + pat(d - 1) + ")" + r.choice(["*", "+", "?", "*?", "+?", "??", "{2}", "{1,2}", "{0,2}?", "{2,}"])


lines = []
for _ in range(int(sys.argv[2])):
    p = pat(r.randint(1, 5))
    if r.random() < 0.1:
        i = r.randint(0, len(p))
        p = p[:i] + r.choice(BAD) + p[i:]
    if r.random() < 0.1:
        p = "(?" + r.choice("imsUx") + ")" + p
    t = "".join(r.choice("aaabbcAB1 é日Éſ\u212a\x02_-.,x") for _ in range(r.randint(0, 9)))
    lines.append("\x01".join([p, t, r.choice(["<$0>", "$1$2", "${1}x", "$$", "-", "$1a", "$n"])]))
data = ("\n".join(lines) + "\n").encode()
out = [subprocess.run(c, input=data, stdout=subprocess.PIPE).stdout.decode("utf-8", "replace").split("\n")
       for c in ([sys.argv[3]], sys.argv[4:])]
bad = [(l, a, b) for l, a, b in zip(lines, *out) if a != b]
kinds = {"error text": 0, "error or not": 0, "unsupported": 0, "match": 0}
shown = dict.fromkeys(kinds, 0)
for l, a, b in bad:
    k = "unsupported" if b == "unsupported" else "match" if a[0] != "E" and b[:1] != "E" else "error text" if a[0] == b[:1] else "error or not"
    kinds[k] += 1
    if shown[k] < 4 and k != "unsupported":
        shown[k] += 1
        print(k, repr(l), "\n   rust ", repr(a), "\n   other", repr(b))
print(len(lines), "patterns,", sum(a[:1] == "E" for a in out[0]), "invalid; differences:", kinds)
