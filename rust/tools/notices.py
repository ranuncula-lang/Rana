#!/usr/bin/env python3
"""Writes THIRD-PARTY-NOTICES.txt for what is built from one crate: the crates in it and their licenses.

usage: notices.py CRATE TARGET > THIRD-PARTY-NOTICES.txt     (such as rana-cli x86_64-unknown-linux-gnu)
The license texts come from the crates, as cargo has downloaded them. A crate without one is given the text of the
Apache License of ../../THIRD-PARTY-NOTICES.txt; this fails if the crate cannot be used under that license.
"""
import json, os, re, subprocess, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
crate, target = sys.argv[1:3]


def cargo(*args):
    return subprocess.run(["cargo", *args, "--locked"], cwd=here, check=True, stdout=subprocess.PIPE, text=True).stdout


def shared_text(letter):
    """The text with this letter in the notices of the repository."""
    notices = open(os.path.join(here, "..", "THIRD-PARTY-NOTICES.txt"), encoding="utf-8").read()
    texts = re.split(r"^Text ([A-Z]): .*\n-+\n", notices, flags=re.M)
    return texts[texts.index(letter) + 1].strip("\n")


def license_texts(package):
    folder = os.path.dirname(package["manifest_path"])
    names = [n for n in sorted(os.listdir(folder)) if re.match(r"(un)?licen[cs]e|copying|copyright|notice", n, re.I)]
    files = [os.path.join(folder, n) for n in names if os.path.isfile(os.path.join(folder, n))]
    return [open(f, encoding="utf-8").read().strip("\n") for f in files]


# procedural macros run while Rana is built and are not in the result
tree = cargo("tree", "-p", crate, "--target", target, "-e", "normal,no-proc-macro", "--prefix", "none", "-f", "{p}")
used = {tuple(line.split()[:2]) for line in tree.splitlines() if line}
packages = json.loads(cargo("metadata", "--format-version", "1", "--filter-platform", target))["packages"]
packages = [p for p in packages if p["source"] and (p["name"], "v" + p["version"]) in used]

letters = {}  # text: its number


def number(text):
    return letters.setdefault(text, len(letters) + 1)


apache = shared_text("A")
entries = []
for p in sorted(packages, key=lambda p: (p["name"], p["version"])):
    texts = license_texts(p)
    if not texts:
        if "Apache-2.0" not in p["license"]:
            sys.exit(f"notices.py: {p['name']} has no license text ({p['license']})")
        texts = [apache]
    numbers = ", ".join(str(number(t)) for t in texts)
    entries.append(f"{p['name']} {p['version']}\n  {p['repository'] or ''}\n  License: {p['license']} (text {numbers})")
entries.append("The Rust standard library\n  https://www.rust-lang.org\n  Copyright The Rust Project Contributors\n"
               f"  License: MIT OR Apache-2.0; used under the Apache License 2.0 (text {number(apache)})")
entries.append("Unicode Character Database\n  https://www.unicode.org\n  Copyright (c) 1991-2026 Unicode, Inc.\n"
               f"  License: Unicode License v3 (text {number(shared_text('E'))})")

if "-linux-gnu" in target:
    def ours(name):
        return number(open(os.path.join(here, "licenses", name), encoding="utf-8").read().strip("\n"))

    entries.append("GNU C Library (glibc), linked statically\n  https://www.gnu.org/software/libc/\n"
                   f"  License: LGPL-2.1-or-later (text {ours('LGPL-2.1.txt')}); parts have the licenses of text {ours('glibc.txt')}\n"
                   "  The source of Rana, with rust/tools/dist-native.sh, builds this command again with another glibc:\n"
                   "  https://github.com/ranuncula-lang/Rana")
    entries.append("The runtime library of GCC (libgcc)\n  https://gcc.gnu.org\n"
                   "  License: GPL-3.0-or-later with the GCC Runtime Library Exception, which allows this use under any license")

print("Third-party notices for Rana\n============================\n")
print("Rana is licensed under the Mozilla Public License 2.0 (LICENSE). This distribution also contains the\n"
      "software below, under the licenses named for each. The texts of these licenses follow the list.\n")
print("\n\n".join(entries))
for text, n in letters.items():
    print(f"\n\nText {n}\n{'-' * len(f'Text {n}')}\n\n{text}")
