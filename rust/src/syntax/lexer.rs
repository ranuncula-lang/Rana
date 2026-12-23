//! Lexical analysis.
//!
//! - `;` starts a comment up to the end of the line. Whitespace is space, tab and line break (LF or CRLF).
//! - Blocks are `{ }` and the file itself. A `,` directly inside a block ends an item. Inside `( ) [ ] %{ }`
//!   `#record( )`, `#copy( )` and `#re( )` it is an error.
//! - A string may contain `\( expression )`: the code inside becomes tokens up to the matching `)`.

use super::{fail, Parsed};
use crate::check::types::Name;
use crate::diag::Pos;
use crate::nest;
use crate::num::{self, Q};
use crate::source::Source;
use crate::{text, unicode};

#[derive(Clone, Debug, PartialEq)]
pub enum Tok {
    /// a name of any kind, also a full name, and `_`
    Name(Name),
    Keyword(&'static str),
    /// `\ . -> <- | .. ..= @ : ! ( ) { } [ ] %{ #record( #copy( #re(`
    Sym(&'static str),
    Num(Q),
    Float(f64),
    Str(Name),
    /// a string with `\( )`
    Interpolation(Vec<Part>),
    Comma,
    End,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Part {
    Text(Name),
    /// the tokens, and the offset of `\(`
    Code(Vec<Token>, usize),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Token {
    pub tok: Tok,
    pub pos: Pos,
    /// the offset after the token
    pub end: usize,
    pub starts_line: bool,
}

impl Tok {
    pub fn is_open(&self) -> bool {
        matches!(self, Tok::Sym("(" | "[" | "{" | "%{" | "#record(" | "#copy(" | "#re("))
    }

    pub fn is_close(&self) -> bool {
        matches!(self, Tok::Sym(")" | "]" | "}"))
    }

    /// The token as an error shows it.
    pub fn text(&self) -> String {
        match self {
            Tok::Name(s) => s.to_string(),
            Tok::Keyword(s) | Tok::Sym(s) => s.to_string(),
            Tok::Num(q) => q.show(),
            Tok::Float(x) => num::float_plain(*x),
            Tok::Str(_) | Tok::Interpolation(_) => "string".to_string(),
            Tok::Comma => ",".to_string(),
            Tok::End => "end of input".to_string(),
        }
    }
}

const KEYWORDS: [&str; 14] = [
    "type", "alias", "case", "if", "where", "has", "derive", "deprecated", "do", "project", "extern", "effect", "handle",
    "resume",
];

pub fn is_keyword(word: &str) -> bool {
    KEYWORDS.contains(&word)
}

/// Forms of old versions, and what to write now.
const REMOVED_SUGARS: [(&str, &str); 19] = [
    ("#ns", "Name: { }"),
    ("#sum", "type"),
    ("#case", "case"),
    ("#list", "[ ]"),
    ("#array", "Array.of [ ]"),
    ("#map", "%{ }"),
    ("#set", "Set.of [ ]"),
    ("#bytes", "Bytes.of [ ]"),
    ("#fmt", "\"... \\(x) ...\""),
    ("#pipe", "|>"),
    ("#pipef", "|>"),
    ("#then", "do { }"),
    ("#io", "do { }"),
    ("#as", "Alias: Full.Name"),
    ("#new", "#record( )"),
    ("#derive", "a `derive` line"),
    ("#deprecated", "a `deprecated` line"),
    ("#extern", "extern"),
    ("#project", "project { }"),
];

/// The tokens of a source, with `Tok::End` at the end. `internal`: names may start with `#` and `%`, as in the prelude.
pub fn tokens(source: &Source, number: usize, internal: bool) -> Parsed<Vec<Token>> {
    let mut lexer = Lexer { chars: source.chars(), source: number, internal, any_name: false };
    Ok(lexer.lex(start_offset(source.chars()), false)?.0)
}

/// Whether a text of `inspect` is one token or one pair of brackets (`text::is_one_atom` leaves the texts with an
/// interpolation to this).
pub fn is_one_atom(text: &str) -> bool {
    let source = Source::new("inspect", text);
    let mut lexer = Lexer { chars: source.chars(), source: 0, internal: false, any_name: true };
    let Ok((tokens, _)) = lexer.lex(start_offset(source.chars()), false) else { return false };
    match &tokens[0].tok {
        Tok::Name(_) | Tok::Num(_) | Tok::Float(_) | Tok::Str(_) | Tok::Interpolation(_) => tokens.len() == 2,
        open if open.is_open() && *open != Tok::Sym("{") => {
            let mut depth = 0;
            let end = tokens.iter().position(|t| {
                depth += i32::from(t.tok.is_open()) - i32::from(t.tok.is_close());
                depth == 0
            });
            end == Some(tokens.len() - 2)
        }
        _ => false,
    }
}

/// Where reading starts: after a byte order mark and a line `#!`.
pub fn start_offset(chars: &[char]) -> usize {
    let start = usize::from(chars.first() == Some(&'\u{feff}'));
    match &chars[start..] {
        ['#', '!', ..] => chars.iter().position(|c| *c == '\n').unwrap_or(chars.len()),
        _ => start,
    }
}

pub fn starts_with_shebang(chars: &[char]) -> bool {
    matches!(chars, ['#', '!', ..] | ['\u{feff}', '#', '!', ..])
}

/// Where the string that starts at `start` ends, in a source without a syntax error.
pub fn string_end(source: &Source, start: usize) -> usize {
    let mut lexer = Lexer { chars: source.chars(), source: 0, internal: false, any_name: false };
    lexer.string(start).map_or(source.len(), |(end, _)| end)
}

/// Characters that look like a space but are not allowed as one.
pub fn is_unicode_space(c: char) -> bool {
    matches!(c, '\u{b}' | '\u{c}' | '\u{85}' | '\u{a0}' | '\u{1680}' | '\u{2000}'..='\u{200a}' | '\u{2028}' | '\u{2029}'
        | '\u{202f}' | '\u{205f}' | '\u{3000}')
}

pub fn ends_word(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r' | '(' | ')' | '[' | ']' | '{' | '}' | '"' | ';' | ',' | ':' | '\\' | '@')
        || is_unicode_space(c)
}

/// The first invisible character of the word that is not allowed. Only parts of emoji are allowed: U+200D between
/// emoji, U+FE0F right after one, and the tags after U+1F3F4.
fn invisible(word: &[char]) -> Option<(usize, char)> {
    let at = |k: Option<usize>| k.and_then(|k| word.get(k)).map(|c| *c as u32);
    let is_emoji = |c: Option<u32>| c.is_some_and(text::is_ext_pict);
    let is_tag = |c: Option<u32>| matches!(c, Some(0xe0020..=0xe007e));
    let is_allowed = |k: usize| match word[k] as u32 {
        0x200d => {
            let mut before = at(k.checked_sub(1));
            if matches!(before, Some(0xfe0f | 0x1f3fb..=0x1f3ff)) {
                before = at(k.checked_sub(2));
            }
            is_emoji(before) && is_emoji(at(Some(k + 1)))
        }
        0xfe0f => is_emoji(at(k.checked_sub(1))),
        0xe0020..=0xe007f => {
            let mut before = k.checked_sub(1);
            while is_tag(at(before)) {
                before = before.and_then(|j| j.checked_sub(1));
            }
            at(before) == Some(0x1f3f4)
        }
        _ => false,
    };
    let is_invisible = |c: char| match c {
        '\0'..=' ' | '\u{7f}' => true,
        c if c.is_ascii() => false,
        c => text::in_ranges(&unicode::INVISIBLE, c as u32),
    };
    word.iter().copied().enumerate().find(|(k, c)| is_invisible(*c) && !is_allowed(*k))
}

/// The first character of a part of a name that is not allowed there. A `_` in an upper-case name is found later.
fn bad_name_char(part: &[char]) -> Option<usize> {
    let is_symbol = |c: char| "!$%&*+-/<=>?^|~".contains(c);
    let start = usize::from(part.first() == Some(&'_'));
    let first = *part.get(start)?;
    let find = |is_allowed: &dyn Fn(char) -> bool| (start + 1..part.len()).find(|k| !is_allowed(part[*k]));
    if start == 0 && is_symbol(first) {
        find(&is_symbol)
    } else if first.is_ascii_uppercase() {
        find(&|c| c.is_ascii_alphanumeric() || c == '_')
    } else if first.is_ascii_lowercase() || !first.is_ascii() {
        find(&|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '?' | '_') || !c.is_ascii())
    } else {
        Some(start)
    }
}

/// `0.16.1`, which only `project { }` allows.
fn is_version(word: &[char]) -> bool {
    let is_number = |p: &[char]| !p.is_empty() && p.iter().all(char::is_ascii_digit);
    let mut parts = word.split(|c| *c == '.');
    parts.clone().count() == 3 && parts.all(is_number)
}

struct Lexer<'a> {
    chars: &'a [char],
    source: usize,
    internal: bool,
    /// a name may have any characters
    any_name: bool,
}

/// The tokens found so far.
#[derive(Default)]
struct Found {
    tokens: Vec<Token>,
    line_has_token: bool,
}

impl Lexer<'_> {
    fn at(&self, offset: usize) -> Pos {
        Pos { source: self.source, offset }
    }

    fn push(&self, found: &mut Found, tok: Tok, start: usize, end: usize) {
        found.tokens.push(Token { tok, pos: self.at(start), end, starts_line: !found.line_has_token });
        found.line_has_token = true;
    }

    /// The tokens from `start` on. With `in_string`, up to the `)` that closes a `\(`. Also where they end.
    fn lex(&mut self, start: usize, in_string: bool) -> Parsed<(Vec<Token>, usize)> {
        let mut found = Found::default();
        // the open brackets: whether each is a block, where `,` ends an item
        let mut blocks = vec![!in_string];
        let mut closed_at = None;
        let mut i = start;
        while let Some(&c) = self.chars.get(i) {
            let next = self.chars.get(i + 1);
            let mut one = |sym: &'static str| {
                self.push(&mut found, Tok::Sym(sym), i, i + 1);
                i + 1
            };
            i = match c {
                '\n' => {
                    found.line_has_token = false;
                    i + 1
                }
                '\r' if next != Some(&'\n') => return self.lone_return(i),
                ' ' | '\t' | '\r' => i + 1,
                ',' if blocks.last() == Some(&true) => {
                    self.push(&mut found, Tok::Comma, i, i + 1);
                    i + 1
                }
                ',' => return fail("E0117", self.at(i), "`,` cannot be used inside brackets (separate elements with spaces, and wrap applications in parentheses)"),
                ';' => self.chars[i..].iter().position(|c| *c == '\n').map_or(self.chars.len(), |n| i + n),
                '"' => {
                    let (end, tok) = self.string(i)?;
                    self.push(&mut found, tok, i, end);
                    end
                }
                '(' | '[' => {
                    blocks.push(false);
                    one(if c == '(' { "(" } else { "[" })
                }
                '{' => {
                    blocks.push(true);
                    one("{")
                }
                ')' if in_string && blocks.len() == 1 => {
                    closed_at = Some(i);
                    break;
                }
                ')' | ']' | '}' => {
                    if blocks.len() > 1 {
                        blocks.pop();
                    }
                    one(match c {
                        ')' => ")",
                        ']' => "]",
                        _ => "}",
                    })
                }
                ':' => one(":"),
                '\\' => one("\\"),
                '@' => one("@"),
                c if is_unicode_space(c) => {
                    return fail("E0105", self.at(i), format!("U+{:04X} cannot be used as whitespace (whitespace is only space, tab and line break)", c as u32))
                }
                _ => {
                    let len = self.chars[i..].iter().position(|c| ends_word(*c)).unwrap_or(self.chars.len() - i);
                    let end = i + len;
                    let word: String = self.chars[i..end].iter().collect();
                    let bracket = match (word.as_str(), self.chars.get(end)) {
                        ("%", Some('{')) => Some("%{"),
                        ("#record", Some('(')) => Some("#record("),
                        ("#copy", Some('(')) => Some("#copy("),
                        ("#re", Some('(')) => Some("#re("),
                        _ => None,
                    };
                    match bracket {
                        Some(sym) => {
                            self.push(&mut found, Tok::Sym(sym), i, end + 1);
                            blocks.push(false);
                            end + 1
                        }
                        None => {
                            self.word(&mut found, i, end)?;
                            end
                        }
                    }
                }
            };
        }
        if in_string && closed_at.is_none() {
            return self.unclosed_code(start - 2);
        }
        if in_string && found.tokens.is_empty() {
            return fail("E0121", self.at(start - 2), "`\\()` in a string is empty (write an expression inside)");
        }
        let end = closed_at.unwrap_or(self.chars.len());
        self.push(&mut found, Tok::End, end, end);
        Ok((found.tokens, end))
    }

    fn lone_return<T>(&self, i: usize) -> Parsed<T> {
        fail("E0120", self.at(i), "a carriage return (U+000D) must be followed by a line feed (whitespace is only space, tab and line break)")
    }

    fn unclosed_code<T>(&self, i: usize) -> Parsed<T> {
        fail("E0122", self.at(i), "unclosed `\\(` in a string (write a literal `\\(` as `\\\\(`)")
    }

    /// Splits what stands between spaces and brackets: `..xs`, `a.` and the like are several tokens.
    fn word(&self, found: &mut Found, mut start: usize, end: usize) -> Parsed<()> {
        let _level = nest::level()?;
        let chars = self.chars;
        while start < end {
            let word = &chars[start..end];
            let starts_number = word[0].is_ascii_digit() || word[0] == '-' && word.get(1).is_some_and(char::is_ascii_digit);
            let dot = word.iter().position(|c| *c == '.');
            // a symbol, and what follows
            let symbol = match word {
                ['-', '>'] => Some(("->", 2)),
                ['<', '-'] => Some(("<-", 2)),
                ['|'] => Some(("|", 1)),
                ['.', '.', '=', ..] => Some(("..=", 3)),
                ['.', '.', ..] => Some(("..", 2)),
                _ => None,
            };
            if let Some((symbol, len)) = symbol {
                self.push(found, Tok::Sym(symbol), start, start + len);
                start += len;
                continue;
            }
            // `1..10`: the word up to the dots, then the rest
            if let Some(dot) = dot.filter(|d| starts_number && word.get(d + 1) == Some(&'.')) {
                self.word(found, start, start + dot)?;
                start += dot;
                continue;
            }
            if word.len() > 1 && word.ends_with(&['.']) && word[0] != '#' && word[0] != '-' && !starts_number {
                self.word(found, start, end - 1)?;
                self.push(found, Tok::Sym("."), end - 1, end);
                return Ok(());
            }
            if word[0] == '.' {
                self.push(found, Tok::Sym("."), start, start + 1);
                start += 1;
                continue;
            }
            if word[0] == '!' && !word.get(1).is_some_and(|c| "+-*/=<>!&|^%~?.".contains(*c)) {
                self.push(found, Tok::Sym("!"), start, start + 1);
                start += 1;
                continue;
            }
            let upper_start = word[if word[0] == '_' && word.len() > 1 { 1 } else { 0 }].is_ascii_uppercase();
            if let Some(dot) = dot.filter(|_| !word[0].is_ascii_digit() && !matches!(word[0], '-' | '#') && !upper_start) {
                self.word(found, start, start + dot)?;
                start += dot;
                continue;
            }
            if word[0] == '~' && word.len() > 1 {
                self.push(found, Tok::Name("~".into()), start, start + 1);
                start += 1;
                continue;
            }
            let tok = if word[0].is_ascii_digit() && is_version(word) {
                Tok::Name(word.iter().collect::<String>().into())
            } else if starts_number {
                self.number(word, start)?
            } else {
                self.name(word, start)?
            };
            self.push(found, tok, start, end);
            return Ok(());
        }
        Ok(())
    }

    fn number(&self, word: &[char], start: usize) -> Parsed<Tok> {
        let pos = self.at(start);
        let s: String = word.iter().collect();
        match num::literal(&s) {
            num::Literal::Num(q) => Ok(Tok::Num(q)),
            num::Literal::Float(x) => Ok(Tok::Float(x)),
            num::Literal::ZeroDenominator => fail("E0106", pos, format!("number literal `{s}`: the denominator of the fraction is 0")),
            num::Literal::TooBig => fail("E0107", pos, format!("implementation limit: the exponent of the number literal `{s}` is too large (the exponent of a Num literal must be at most {} in absolute value)", num::MAX_EXPONENT)),
            num::Literal::Bad => fail("E0108", pos, format!("malformed number literal `{s}`")),
        }
    }

    fn name(&self, word: &[char], start: usize) -> Parsed<Tok> {
        let s: String = word.iter().collect();
        if let Some(k) = KEYWORDS.iter().find(|k| **k == s) {
            return Ok(Tok::Keyword(k));
        }
        let pos = self.at(start);
        if let Some((k, c)) = invisible(word) {
            return fail("E0101", self.at(start + k), format!("the invisible character U+{:04X} cannot be used in an identifier", c as u32));
        }
        if s == ">>" {
            return fail("E0127", pos, "`>>` is not part of Ranuncula 0.16: write `|>` or a lambda (`f >> g` is `\\x. x |> f |> g`)");
        }
        if word[0] == '%' && !self.internal {
            return fail("E0114", pos, format!("`{s}`: positional references `%n` are not part of Ranuncula 0.16 (name the parameters)"));
        }
        if word[0] == '#' && !self.internal {
            return match REMOVED_SUGARS.iter().find(|(old, _)| *old == s) {
                Some((_, new)) => fail("E0110", pos, format!("`{s}` is not part of Ranuncula 0.16 (use {new})")),
                None => fail("E0111", pos, format!("`{s}`: `#` can only start `#record(`, `#copy(` and `#re(`")),
            };
        }
        if word[0] != '#' {
            self.check_name(word, &s, start)?;
        }
        Ok(Tok::Name(s.into()))
    }

    /// The characters of a name: a lower-case name has letters, digits, `-`, `?`, `_` and characters outside ASCII, an
    /// upper-case name ASCII letters and digits, a symbol name symbol characters.
    fn check_name(&self, word: &[char], s: &str, start: usize) -> Parsed<()> {
        let parts = || {
            word.split(|c| *c == '.').scan(start, |offset, part| {
                let start = *offset;
                *offset += part.len() + 1;
                Some((start, part))
            })
        };
        if word.contains(&'.') && parts().any(|(_, part)| part.is_empty()) {
            return fail("E0112", self.at(start), format!("malformed full name `{s}` (write names joined by single `.`)"));
        }
        for (start, part) in parts().filter(|_| word[0] != '%' && !self.any_name) {
            if let Some(k) = bad_name_char(part) {
                let (name, c): (String, _) = (part.iter().collect(), part[k]);
                return fail("E0129", self.at(start + k), format!("`{name}`: the character `{c}` cannot be used in this name (a lower-case name has letters, digits, `-`, `?` and `_`; an upper-case name letters and digits; a symbol name only symbol characters)"));
            }
        }
        for (start, part) in parts() {
            let skipped = usize::from(part.first() == Some(&'_'));
            let rest = &part[skipped..];
            let underscore = rest.iter().position(|c| *c == '_');
            if let Some(k) = underscore.filter(|_| rest[0].is_ascii_uppercase()) {
                let name: String = part.iter().collect();
                return fail("E0128", self.at(start + skipped + k), format!("`{name}`: `_` can be used inside lower-case names only (write upper-case names in CamelCase)"));
            }
        }
        Ok(())
    }

    /// The string that starts at `start`: where it ends, and its token.
    fn string(&mut self, start: usize) -> Parsed<(usize, Tok)> {
        let _level = nest::level()?;
        let mut parts = Vec::new();
        let mut text = String::new();
        let mut i = start + 1;
        loop {
            let Some(&c) = self.chars.get(i) else {
                return fail("E0102", self.at(start), "unterminated string literal");
            };
            match (c, self.chars.get(i + 1)) {
                ('"', _) => break,
                ('\\', Some('(')) => {
                    if !text.is_empty() {
                        parts.push(Part::Text(std::mem::take(&mut text).into()));
                    }
                    let (tokens, end) = match self.lex(i + 2, true) {
                        Err(e) if e.code == "E0102" => return self.unclosed_code(i),
                        found => found?,
                    };
                    parts.push(Part::Code(tokens, i));
                    i = end + 1;
                }
                ('\\', _) => {
                    let (c, len) = self.escape(i)?;
                    text.push(c);
                    i += len;
                }
                ('\r', Some('\n')) => {
                    text.push('\n');
                    i += 2;
                }
                ('\r', _) => return self.lone_return(i),
                _ => {
                    text.push(c);
                    i += 1;
                }
            }
        }
        if parts.is_empty() {
            return Ok((i + 1, Tok::Str(text.into())));
        }
        if !text.is_empty() {
            parts.push(Part::Text(text.into()));
        }
        Ok((i + 1, Tok::Interpolation(parts)))
    }

    /// The character that the escape sequence at `i` stands for, and its length.
    fn escape(&self, i: usize) -> Parsed<(char, usize)> {
        let simple = |c| Ok((c, 2));
        match self.chars[i + 1..] {
            ['n', ..] => return simple('\n'),
            ['t', ..] => return simple('\t'),
            ['r', ..] => return simple('\r'),
            ['"', ..] => return simple('"'),
            ['\\', ..] => return simple('\\'),
            ['u', '{', ref rest @ ..] => {
                let digits: String = rest.iter().take(7).take_while(|c| **c != '}').collect();
                let is_hex = (1..=6).contains(&digits.len()) && digits.chars().all(|c| c.is_ascii_hexdigit());
                let code = u32::from_str_radix(&digits, 16).ok().filter(|_| is_hex && rest.get(digits.len()) == Some(&'}'));
                if let Some(c) = code.and_then(char::from_u32) {
                    return Ok((c, digits.len() + 4));
                }
            }
            _ => (),
        }
        fail("E0103", self.at(i), "invalid escape sequence (allowed: \\n \\t \\r \\\" \\\\ \\u{XXXX}, and \\( for an interpolation)")
    }
}
