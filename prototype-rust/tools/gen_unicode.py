#!/usr/bin/env python3
"""Writes src/unicode.rs from the tables of the Scala version, which ../tools/gen_unicode.py makes from the data of Unicode.

usage: gen_unicode.py [--check]    --check writes nothing and fails if src/unicode.rs is not up to date
"""
import os, re, sys

here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
source = "rana/shared/src/main/scala/rana/text/UnicodeData.scala"
target = os.path.join(here, "src/unicode.rs")
HEAD = '''//! Generated from %s (Unicode %s). Do not edit by hand.
//! Numbers in base 36, each the difference from the one before (zigzag), decoded on first use.

use std::sync::LazyLock;

pub type Table = LazyLock<Vec<u32>>;

fn decode(s: &str) -> Vec<u32> {
    let mut prev = 0;
    let next = |t| {
        let z = i64::from_str_radix(t, 36).unwrap();
        prev += if z & 1 == 0 { z >> 1 } else { -((z + 1) >> 1) };
        prev as u32
    };
    s.split(',').map(next).collect()
}
'''
TABLE = '''
/// %s
pub static %s: Table = LazyLock::new(|| {
    decode("\\
%s    ")
});
'''
# not used: the text module tests for CR and LF itself
LEFT_OUT = {"GCB_CR", "GCB_LF", "EMOJI"}
WIDTH = 110

scala = open(os.path.join(here, "..", source), encoding="utf-8").read()
version = re.search(r'unicodeVersion = "(\d+\.\d+)', scala)[1]
result = HEAD % (source, version)
for doc, name, body in re.findall(r"/\*\* (.*?) \*/\s+lazy val (\w+): Array\[Int\] = decode\(Array\((.*?)\n  \)\)", scala, re.S):
    name = re.sub(r"([A-Z])", r"_\1", name).upper()
    if name not in LEFT_OUT:
        numbers = "".join(re.findall(r'"([^"]*)"', body))
        lines = "".join(f"        {numbers[i:i + WIDTH]}\\\n" for i in range(0, len(numbers), WIDTH))
        result += TABLE % (re.sub(r"\s*\n\s*\*?\s*", " ", doc), name, lines)

if "--check" not in sys.argv:
    open(target, "w", encoding="utf-8").write(result)
elif open(target, encoding="utf-8").read() != result:
    sys.exit("src/unicode.rs is not up to date: run python3 tools/gen_unicode.py")
