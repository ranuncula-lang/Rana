//! Graphemes (`text/Grapheme.scala`) and the functions of `Text` (`text/TextFns.scala`). Positions and lengths
//! are counted in graphemes, and a match counts only if both its ends are boundaries between graphemes.

use crate::unicode::{self, Table};

#[derive(Clone, Copy, PartialEq)]
enum Class {
    Other,
    Cr,
    Lf,
    Control,
    Extend,
    Zwj,
    Ri,
    Prepend,
    SpacingMark,
    L,
    V,
    T,
    Lv,
    Lvt,
}

/// Whether c is in one of the closed ranges [first, last] of a table.
pub fn in_ranges(t: &Table, c: u32) -> bool {
    let (mut lo, mut hi) = (0, t.len() / 2);
    while lo < hi {
        let mid = (lo + hi) / 2;
        if c < t[2 * mid] {
            hi = mid;
        } else if c > t[2 * mid + 1] {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    false
}

fn class(c: u32) -> Class {
    match c {
        0xd => return Class::Cr,
        0xa => return Class::Lf,
        0..=0x1f => return Class::Control,
        0x20..=0x7e => return Class::Other,
        _ => {}
    }
    let tables = [
        (&unicode::GCB_CONTROL, Class::Control),
        (&unicode::GCB_EXTEND, Class::Extend),
        (&unicode::GCB_ZWJ, Class::Zwj),
        (&unicode::GCB_REGIONAL_INDICATOR, Class::Ri),
        (&unicode::GCB_PREPEND, Class::Prepend),
        (&unicode::GCB_SPACINGMARK, Class::SpacingMark),
        (&unicode::GCB_L, Class::L),
        (&unicode::GCB_V, Class::V),
        (&unicode::GCB_T, Class::T),
        (&unicode::GCB_LV, Class::Lv),
        (&unicode::GCB_LVT, Class::Lvt),
    ];
    tables.iter().find(|(t, _)| in_ranges(t, c)).map_or(Class::Other, |t| t.1)
}

pub fn is_ext_pict(c: u32) -> bool {
    c >= 0xa9 && in_ranges(&unicode::EXTENDED_PICTOGRAPHIC, c)
}

/// The byte offsets where graphemes start, and the length of s.
pub fn bounds(s: &str) -> Vec<usize> {
    use Class::*;
    let mut out = Vec::new();
    let mut prev = None;
    let mut in_pict = false; // after ExtPict Extend*
    let mut pict_zwj = false; // after ExtPict Extend* ZWJ
    let mut after_linker = false; // after a Linker, followed only by InCB=Extend
    let mut flags = 0; // regional indicators just before
    for (i, ch) in s.char_indices() {
        let c = ch as u32;
        let cur = class(c);
        let consonant = c >= 0x300 && in_ranges(&unicode::INCB_CONSONANT, c);
        let joined = match (prev, cur) {
            (None, _) => false,
            (Some(Cr), Lf) => true,
            (Some(Control | Cr | Lf), _) | (_, Control | Cr | Lf) => false,
            (Some(L), L | V | Lv | Lvt) | (Some(Lv | V), V | T) | (Some(Lvt | T), T) => true,
            (_, Extend | Zwj | SpacingMark) | (Some(Prepend), _) => true,
            (Some(Ri), Ri) => flags % 2 == 1,
            _ => after_linker && consonant || pict_zwj && is_ext_pict(c),
        };
        if !joined {
            out.push(i);
        }
        pict_zwj = cur == Zwj && in_pict;
        in_pict = is_ext_pict(c) || cur == Extend && in_pict;
        if c < 0x300 || consonant {
            after_linker = false;
        } else if in_ranges(&unicode::INCB_LINKER, c) {
            after_linker = true;
        } else if !in_ranges(&unicode::INCB_EXTEND, c) {
            after_linker = false;
        }
        flags = if cur == Ri { flags + 1 } else { 0 };
        prev = Some(cur);
    }
    out.push(s.len());
    out
}

pub fn graphemes(s: &str) -> Vec<&str> {
    bounds(s).windows(2).map(|w| &s[w[0]..w[1]]).collect()
}

pub fn length(s: &str) -> usize {
    if s.is_ascii() { s.len() - s.matches("\r\n").count() } else { bounds(s).len() - 1 }
}

/// The matches of `needle` (not empty) in s that start and end at boundaries, from the left without overlaps.
fn matches(needle: &str, s: &str) -> Vec<usize> {
    if !s.contains(needle) {
        return Vec::new();
    }
    let b = bounds(s);
    let (mut from, mut out) = (0, Vec::new());
    while let Some(i) = s[from..].find(needle).map(|i| i + from) {
        if b.binary_search(&i).is_ok() && b.binary_search(&(i + needle.len())).is_ok() {
            out.push(i);
            from = i + needle.len();
        } else {
            from = i + s[i..].chars().next().unwrap().len_utf8();
        }
    }
    out
}

pub fn split(sep: &str, s: &str) -> Vec<String> {
    if s.is_empty() {
        return vec![String::new()];
    }
    if sep.is_empty() {
        return graphemes(s).into_iter().map(String::from).collect();
    }
    let (mut from, mut out) = (0, Vec::new());
    for i in matches(sep, s) {
        out.push(s[from..i].to_string());
        from = i + sep.len();
    }
    out.push(s[from..].to_string());
    out
}

pub fn index_of(p: &str, s: &str) -> Option<usize> {
    if p.is_empty() {
        return Some(0);
    }
    let i = *matches(p, s).first()?;
    bounds(s).binary_search(&i).ok()
}

pub fn starts_with(p: &str, s: &str) -> bool {
    s.starts_with(p) && (p.is_empty() || bounds(s).binary_search(&p.len()).is_ok())
}

pub fn ends_with(p: &str, s: &str) -> bool {
    s.ends_with(p) && (p.is_empty() || bounds(s).binary_search(&(s.len() - p.len())).is_ok())
}

pub fn lines(s: &str) -> Vec<String> {
    let mut parts: Vec<&str> = s.split('\n').collect();
    let last = parts.pop().unwrap();
    let mut out: Vec<String> = parts.iter().map(|p| p.strip_suffix('\r').unwrap_or(p).to_string()).collect();
    if !last.is_empty() {
        out.push(last.to_string());
    }
    out
}

pub const SPACE: [char; 4] = [' ', '\t', '\n', '\r'];

pub fn words(s: &str) -> Vec<String> {
    s.split(SPACE).filter(|w| !w.is_empty()).map(String::from).collect()
}

/// `UPPER_MAP` and `LOWER_MAP` are pairs of code points.
pub fn map_chars(t: &Table, s: &str) -> String {
    let map = |c: char| {
        let (mut lo, mut hi) = (0, t.len() / 2);
        while lo < hi {
            let mid = (lo + hi) / 2;
            match t[2 * mid].cmp(&(c as u32)) {
                std::cmp::Ordering::Equal => return char::from_u32(t[2 * mid + 1]).unwrap(),
                std::cmp::Ordering::Less => lo = mid + 1,
                std::cmp::Ordering::Greater => hi = mid,
            }
        }
        c
    };
    s.chars().map(map).collect()
}

pub fn upper(s: &str) -> String {
    map_chars(&unicode::UPPER_MAP, s)
}

pub fn lower(s: &str) -> String {
    map_chars(&unicode::LOWER_MAP, s)
}

/// n graphemes of `fill`, repeated.
pub fn padding(n: usize, fill: &str) -> String {
    graphemes(fill).into_iter().cycle().take(n).collect()
}

/// The inspect form of a text: quotes, escapes, invisible characters as \u{..}.
pub fn quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        let c = ch as u32;
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            '\r' => out.push_str("\\r"),
            ' '..='~' | '\u{200d}' | '\u{fe0f}' | '\u{e0020}'..='\u{e007f}' => out.push(ch),
            _ if c <= 0x9f || in_ranges(&unicode::INVISIBLE, c) => out.push_str(&format!("\\u{{{c:X}}}")),
            _ => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn unicode_space(c: u32) -> bool {
    matches!(c, 0xb | 0xc | 0x85 | 0xa0 | 0x1680 | 0x2000..=0x200a | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000)
}

/// Whether a name has an invisible character outside a sequence of emoji (`Lexer.invisibleIn`).
fn has_invisible(s: &str) -> bool {
    let cs: Vec<u32> = s.chars().map(|c| c as u32).collect();
    let at = |i: usize| cs.get(i).copied();
    let before = |i: usize| i.checked_sub(1).and_then(at);
    let tag = |c: u32| (0xe0020..=0xe007e).contains(&c);
    (0..cs.len()).any(|i| {
        let c = cs[i];
        let allowed = match c {
            0x21..=0x7e => true,
            0x200d => {
                let mut p = before(i);
                if p.is_some_and(|p| p == 0xfe0f || (0x1f3fb..=0x1f3ff).contains(&p)) {
                    p = i.checked_sub(2).and_then(at);
                }
                p.is_some_and(is_ext_pict) && at(i + 1).is_some_and(is_ext_pict)
            }
            0xfe0f => before(i).is_some_and(is_ext_pict),
            _ if tag(c) || c == 0xe007f => {
                cs[..i].iter().rev().find(|&&c| !tag(c)) == Some(&0x1f3f4)
            }
            _ => false,
        };
        !allowed && in_ranges(&unicode::INVISIBLE, c)
    })
}

const KEYWORDS: [&str; 14] = [
    "type", "alias", "case", "if", "where", "has", "derive", "deprecated", "do", "project", "extern", "effect", "handle",
    "resume",
];

/// Whether the lexer of Rana reads a text without brackets, quotes and spaces as one name or number.
fn is_one_word(s: &str) -> bool {
    let b = s.as_bytes();
    let digit = |i: usize| b.get(i).is_some_and(|c| c.is_ascii_digit());
    let number = digit(0) || b[0] == b'-' && digit(1);
    if s.contains(['\\', '@', '\r']) || s.chars().any(|c| unicode_space(c as u32)) {
        return false;
    }
    if number {
        let parts: Vec<&str> = s.split('.').collect();
        let version = parts.len() == 3 && parts.iter().all(|p| !p.is_empty() && p.bytes().all(|c| c.is_ascii_digit()));
        return version || matches!(crate::num::literal(s), crate::num::Literal::Num(_) | crate::num::Literal::Float(_));
    }
    if ["->", "<-", "|", ">>"].contains(&s) || KEYWORDS.contains(&s) || b".%#".contains(&b[0]) {
        return false;
    }
    // `!` before a name, and `~`, are words of their own
    if b[0] == b'!' && !b.get(1).is_some_and(|c| b"+-*/=<>!&|^%~?.".contains(c)) || b[0] == b'~' && b.len() > 1 {
        return false;
    }
    let name = s.strip_prefix('_').unwrap_or(s);
    if s.contains('.') && !(name.as_bytes().first().is_some_and(|c| c.is_ascii_uppercase()) || b[0] == b'-') {
        return false;
    }
    let part = |p: &str| {
        let body = p.strip_prefix('_').unwrap_or(p);
        let upper = body.as_bytes().first().is_some_and(|c| c.is_ascii_uppercase());
        (!p.is_empty() || !s.contains('.')) && !(upper && body.contains('_'))
    };
    s.split('.').all(part) && !has_invisible(s)
}

/// Whether a text of `inspect` needs no parentheses as an argument. `None`: it has an interpolation, which only
/// the lexer can tell.
pub fn is_one_atom(s: &str) -> Option<bool> {
    let b = s.as_bytes();
    let open = ["%{", "#re(", "#copy(", "#record(", "(", "["].iter().find(|o| s.starts_with(*o));
    if let Some(open) = open {
        let (mut depth, mut i, mut quoted) = (1, open.len(), false);
        while i < b.len() && depth > 0 {
            match b[i] {
                b'\\' if quoted => {
                    if b.get(i + 1) == Some(&b'(') {
                        return None;
                    }
                    i += 1;
                }
                b'"' => quoted = !quoted,
                _ if quoted => {}
                b';' => {
                    while i < b.len() && b[i] != b'\n' {
                        i += 1;
                    }
                    continue;
                }
                b'(' | b'[' | b'{' => depth += 1,
                b')' | b']' | b'}' => depth -= 1,
                _ => {}
            }
            i += 1;
        }
        return Some(depth == 0 && i == b.len());
    }
    if s.is_empty() || b[0] == b'{' {
        return Some(false);
    }
    if b[0] == b'"' {
        let mut i = 1;
        while i < b.len() {
            match b[i] {
                b'\\' if b.get(i + 1) == Some(&b'(') => return None,
                b'\\' => i += 1,
                b'"' => return Some(i == b.len() - 1),
                _ => {}
            }
            i += 1;
        }
        return Some(false);
    }
    let ends = |c: &u8| *c <= b' ' || b"()[]{}\";,:".contains(c);
    Some(!b.iter().any(ends) && is_one_word(s.strip_prefix('\u{feff}').filter(|r| !r.is_empty()).unwrap_or(s)))
}
