//! The texts of `Json` (`eval/JsonFns.scala`): the parts of reading that do not make values, and writing numbers and
//! strings. `prims/json.rs` makes the values and walks through them.

use crate::num::{pow10, Q, MAX_EXPONENT};
use num_bigint::BigInt;
use num_traits::Signed;

pub enum Problem {
    /// The place (an offset) and what is wrong there.
    Invalid(usize, String),
    /// The exponent of a number is too large.
    TooBig,
}

pub type Read<T> = Result<T, Problem>;

fn invalid<T>(at: usize, msg: impl Into<String>) -> Read<T> {
    Err(Problem::Invalid(at, msg.into()))
}

/// A place in the text of a document. The offsets count bytes.
pub struct Reader<'t> {
    text: &'t str,
    pub at: usize,
    /// an unpaired surrogate is no error, but U+FFFD
    pub is_lossy: bool,
}

impl<'t> Reader<'t> {
    pub fn new(text: &'t str) -> Self {
        Reader { text, at: 0, is_lossy: false }
    }

    pub fn peek(&self) -> Option<u8> {
        self.text.as_bytes().get(self.at).copied()
    }

    /// Skip the character if it is the next one.
    pub fn skip(&mut self, c: u8) -> bool {
        let is_next = self.peek() == Some(c);
        self.at += usize::from(is_next);
        is_next
    }

    pub fn skip_spaces(&mut self) {
        while let Some(b' ' | b'\t' | b'\n' | b'\r') = self.peek() {
            self.at += 1;
        }
    }

    pub fn at_end(&self) -> bool {
        self.at == self.text.len()
    }

    /// The character at an offset, for messages.
    fn describe(&self, at: usize) -> String {
        match self.text[at..].chars().next() {
            None => "the end of the input".to_string(),
            Some(c) if c < ' ' || c == '\x7f' => format!("U+{:04X}", c as u32),
            Some(c) => format!("'{c}'"),
        }
    }

    pub fn expected<T>(&self, what: &str) -> Read<T> {
        invalid(self.at, format!("expected {what}, found {}", self.describe(self.at)))
    }

    pub fn unexpected<T>(&self) -> Read<T> {
        invalid(self.at, format!("unexpected {} after the value", self.describe(self.at)))
    }

    /// The message of a problem: lines and columns (in code points) count from 1.
    pub fn message(&self, at: usize, msg: &str) -> String {
        let before = &self.text[..at];
        let line_start = before.rfind('\n').map_or(0, |i| i + 1);
        let (line, column) = (before.matches('\n').count() + 1, before[line_start..].chars().count() + 1);
        format!("line {line}, column {column}: {msg}")
    }

    pub fn word(&mut self, word: &str) -> Read<()> {
        if !self.text[self.at..].starts_with(word) {
            return self.expected("a value");
        }
        self.at += word.len();
        Ok(())
    }

    /// The string whose opening quote is next.
    pub fn string(&mut self) -> Read<String> {
        let start = self.at;
        self.at += 1;
        let mut out = String::new();
        loop {
            let rest = &self.text[self.at..];
            let plain = rest.find(|c| c == '"' || c == '\\' || c < ' ').unwrap_or(rest.len());
            out.push_str(&rest[..plain]);
            self.at += plain;
            match self.peek() {
                None => return invalid(start, "this string is not closed"),
                Some(b'"') => {
                    self.at += 1;
                    return Ok(out);
                }
                Some(b'\\') => out.push(self.escape(start)?),
                Some(c) => return invalid(self.at, format!("the control character U+{c:04X} must be escaped in a string")),
            }
        }
    }

    /// The character of the escape that is next, in the string that starts at `start`.
    fn escape(&mut self, start: usize) -> Read<char> {
        let c = match self.text[self.at + 1..].chars().next() {
            None => return invalid(start, "this string is not closed"),
            Some(c @ ('"' | '\\' | '/')) => c,
            Some('b') => '\x08',
            Some('f') => '\x0c',
            Some('n') => '\n',
            Some('r') => '\r',
            Some('t') => '\t',
            Some('u') => return self.unicode_escape(),
            Some(c) => return invalid(self.at, format!("invalid escape \\{c}")),
        };
        self.at += 2;
        Ok(c)
    }

    fn unicode_escape(&mut self) -> Read<char> {
        let unit = self.four_digits(self.at + 2)?;
        if self.is_lossy && self.is_unpaired(unit) {
            self.at += 6;
            return Ok(char::REPLACEMENT_CHARACTER);
        }
        let unpaired = |why| invalid(self.at, format!("unpaired surrogate \\u{unit:04X} (a {why})"));
        if let 0xdc00..=0xdfff = unit {
            return unpaired("low surrogate without a high one");
        }
        if let Some(c) = char::from_u32(unit) {
            self.at += 6;
            return Ok(c);
        }
        if self.text[self.at + 6..].starts_with("\\u") {
            let low = self.four_digits(self.at + 8)?;
            if let 0xdc00..=0xdfff = low {
                self.at += 12;
                return Ok(char::from_u32(0x10000 + ((unit - 0xd800) << 10) + (low - 0xdc00)).unwrap());
            }
        }
        unpaired("high surrogate must be followed by a low one")
    }

    /// Whether the unit of the escape that is next is a surrogate without its other half.
    fn is_unpaired(&self, unit: u32) -> bool {
        let is_low = |low| matches!(low, Ok(0xdc00..=0xdfff));
        match unit {
            0xd800..=0xdbff => !(self.text[self.at + 6..].starts_with("\\u") && is_low(self.four_digits(self.at + 8))),
            0xdc00..=0xdfff => true,
            _ => false,
        }
    }

    fn four_digits(&self, at: usize) -> Read<u32> {
        let rest = &self.text[at..];
        // the Scala version counts in UTF-16
        if rest.encode_utf16().take(4).count() < 4 {
            return invalid(at, "expected four hexadecimal digits after \\u");
        }
        let mut n = 0;
        for (i, c) in rest.char_indices().take(4) {
            let Some(d) = c.to_digit(16) else {
                let found = self.describe(at + i);
                return invalid(at + i, format!("expected four hexadecimal digits after \\u, found {found}"));
            };
            n = n * 16 + d;
        }
        Ok(n)
    }

    /// The digits that are next.
    fn digits(&mut self) -> &'t str {
        let start = self.at;
        while let Some(b'0'..=b'9') = self.peek() {
            self.at += 1;
        }
        &self.text[start..self.at]
    }

    fn some_digits(&mut self, what: &str) -> Read<&'t str> {
        match self.digits() {
            "" => self.expected(what),
            digits => Ok(digits),
        }
    }

    pub fn number(&mut self) -> Read<Q> {
        let negative = self.skip(b'-');
        let start = self.at;
        let whole = self.some_digits("a digit")?;
        if whole.len() > 1 && whole.starts_with('0') {
            return invalid(start, "a number cannot start with 0 followed by digits");
        }
        let fraction = if self.skip(b'.') { self.some_digits("a digit after '.'")? } else { "" };
        let mut exponent = 0;
        if self.skip(b'e') || self.skip(b'E') {
            let minus = self.skip(b'-');
            let _ = minus || self.skip(b'+');
            let digits = self.some_digits("a digit in the exponent")?;
            // more than 9 digits are too large, also with zeros at the start
            let e: i64 = if digits.len() > 9 { i64::from(u32::MAX) } else { digits.parse().unwrap() };
            exponent = if minus { -e } else { e };
        }
        let digits = [whole, fraction].concat();
        if digits.bytes().all(|c| c == b'0') {
            return Ok(0.into());
        }
        if exponent.abs() > MAX_EXPONENT.into() {
            return Err(Problem::TooBig);
        }
        let mut n: BigInt = digits.parse().expect("digits");
        if negative {
            n = -n;
        }
        let shift = exponent - fraction.len() as i64;
        let power = pow10(shift.unsigned_abs() as u32);
        Ok(if shift >= 0 { (n * power).into() } else { Q::new(n, power) })
    }
}

/// The number 0.DIGITS * 10^e as JavaScript writes numbers: with an exponent below 1e-6 and from 1e21 on.
fn place(negative: bool, digits: &str, e: i64) -> String {
    let k = digits.len() as i64;
    let zeros = |n: i64| "0".repeat(n as usize);
    let body = if k <= e && e <= 21 {
        format!("{digits}{}", zeros(e - k))
    } else if 0 < e && e <= 21 {
        format!("{}.{}", &digits[..e as usize], &digits[e as usize..])
    } else if -6 < e && e <= 0 {
        format!("0.{}{digits}", zeros(-e))
    } else {
        let point = if k == 1 { "" } else { "." };
        format!("{}{point}{}e{}", &digits[..1], &digits[1..], e - 1)
    };
    if negative { format!("-{body}") } else { body }
}

/// A whole number with all its digits, another one exactly if it is a finite decimal, else rounded to 17 significant
/// digits (a half to even).
pub fn number_text(q: &Q) -> String {
    if q.is_int() {
        return q.n.to_string();
    }
    let n = q.n.abs();
    let (digits, shift) = match q.decimal() {
        Some((scaled, places)) => (scaled.abs().to_string(), places as i64),
        None => {
            // the shift with 10^16 <= n * 10^shift / d < 10^17
            let scaled = |shift: i64| {
                let power = pow10(shift.unsigned_abs() as u32);
                if shift >= 0 { (&n * power, q.d.clone()) } else { (n.clone(), &q.d * power) }
            };
            let mut shift = 16 - (n.to_string().len() as i64 - q.d.to_string().len() as i64);
            let (low, high) = (pow10(16), pow10(17));
            loop {
                let (x, y) = scaled(shift);
                let whole = &x / &y;
                if whole < low {
                    shift += 1;
                } else if whole >= high {
                    shift -= 1;
                } else {
                    break (Q { n: x, d: y }.round(true).to_string(), shift);
                }
            }
        }
    };
    place(q.n.is_negative(), digits.trim_end_matches('0'), digits.len() as i64 - shift)
}

pub fn escape(out: &mut String, s: &str) {
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            c if c < ' ' => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
}
