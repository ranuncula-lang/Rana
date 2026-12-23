//! The tokens of a source for colouring (`tools/Highlight.scala`). They are split as `lexer.rs` does, but no error stops
//! this: a string that is not closed goes on until the end, and a word that starts as a number is a number.

use crate::syntax::lexer::{ends_word, is_keyword, is_unicode_space, start_offset, starts_with_shebang};
use crate::syntax::last_segment;

/// The names of the kinds, in the order of `Kind`.
pub const KINDS: [&str; 13] = [
    "comment", "doc-comment", "string", "escape", "interpolation", "number", "keyword", "type", "sugar", "wildcard",
    "private", "identifier", "symbol",
];

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Comment,
    DocComment,
    Text,
    Escape,
    /// the `\(` and `)` in a string
    Interpolation,
    Number,
    Keyword,
    /// a name of a type, a constructor or a namespace
    Type,
    /// `%{`, `#record(`, `#copy(`, `#re(`
    Sugar,
    Wildcard,
    /// a name that starts with `_`
    Private,
    Identifier,
    Symbol,
}

/// The offsets count code points.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Token {
    pub start: usize,
    pub end: usize,
    pub kind: Kind,
}

pub fn tokens(chars: &[char]) -> Vec<Token> {
    let mut found = Found { chars, tokens: Vec::new() };
    if starts_with_shebang(chars) {
        found.add(usize::from(chars[0] == '\u{feff}'), start_offset(chars), Kind::Comment);
    }
    found.code(start_offset(chars));
    found.tokens
}

/// The end of the token that starts at an offset. Inside of a token it is the end of the character there.
pub fn token_end(tokens: &[Token], chars: &[char], offset: usize) -> usize {
    let token = tokens.binary_search_by_key(&offset, |t| t.start).ok();
    token.map_or((offset + 1).min(chars.len()), |i| tokens[i].end)
}

struct Found<'a> {
    chars: &'a [char],
    tokens: Vec<Token>,
}

impl Found<'_> {
    fn add(&mut self, start: usize, end: usize, kind: Kind) {
        if start < end {
            self.tokens.push(Token { start, end, kind });
        }
    }

    fn at(&self, i: usize) -> Option<char> {
        self.chars.get(i).copied()
    }

    /// The first place from `start` on where `is_end` holds, or the end of the source.
    fn find(&self, start: usize, is_end: impl Fn(char) -> bool) -> usize {
        start + self.chars[start..].iter().take_while(|c| !is_end(**c)).count()
    }

    fn code(&mut self, start: usize) {
        let mut i = start;
        // for each interpolation that is open, how many brackets are open in it
        let mut open: Vec<i64> = Vec::new();
        let mut depth = 0;
        while let Some(c) = self.at(i) {
            let from = i;
            i += 1;
            match c {
                ' ' | '\t' | '\n' | '\r' => (),
                c if is_unicode_space(c) => (),
                ';' => {
                    i = self.find(from, |c| c == '\n');
                    let is_doc = self.chars[from..i].starts_with(&[';'; 3]);
                    self.add(from, i, if is_doc { Kind::DocComment } else { Kind::Comment });
                }
                '"' => {
                    let is_open;
                    (i, is_open) = self.string(from, i);
                    if is_open {
                        open.push(std::mem::take(&mut depth));
                    }
                }
                ')' if depth == 0 && !open.is_empty() => {
                    self.add(from, i, Kind::Interpolation);
                    let is_open;
                    (i, is_open) = self.string(i, i);
                    if !is_open {
                        depth = open.pop().expect("an open interpolation");
                    }
                }
                ',' | ':' | '\\' | '@' => self.add(from, i, Kind::Symbol),
                '(' | '[' | '{' => {
                    self.add(from, i, Kind::Symbol);
                    depth += 1;
                }
                ')' | ']' | '}' => {
                    self.add(from, i, Kind::Symbol);
                    depth -= 1;
                }
                _ => {
                    i = self.find(from, ends_word);
                    let word: String = self.chars[from..i].iter().collect();
                    let is_sugar = match self.at(i) {
                        Some('{') => word == "%",
                        Some('(') => matches!(&*word, "#record" | "#copy" | "#re"),
                        _ => false,
                    };
                    if is_sugar {
                        i += 1;
                        self.add(from, i, Kind::Sugar);
                        depth += 1;
                    } else {
                        self.word(from, i);
                    }
                }
            }
        }
    }

    /// A string, or the rest of one after an interpolation. The token starts at `start`, and `i` is the next character.
    /// Returns where the code goes on, and whether an interpolation starts there.
    fn string(&mut self, start: usize, mut i: usize) -> (usize, bool) {
        let mut start = start;
        loop {
            i = self.find(i, |c| matches!(c, '"' | '\\'));
            if self.at(i) != Some('\\') {
                let end = (i + 1).min(self.chars.len());
                self.add(start, end, Kind::Text);
                return (end, false);
            }
            self.add(start, i, Kind::Text);
            if self.at(i + 1) == Some('(') {
                self.add(i, i + 2, Kind::Interpolation);
                return (i + 2, true);
            }
            start = self.escape_end(i);
            self.add(i, start, Kind::Escape);
            i = start;
        }
    }

    /// The end of the escape sequence at `i`: `\n` or `\u{1F600}`.
    fn escape_end(&self, i: usize) -> usize {
        let short = (i + 2).min(self.chars.len());
        if !self.chars[i + 1..].starts_with(&['u', '{']) {
            return short;
        }
        let close = self.find(i + 3, |c| c == '}');
        if close < self.chars.len() { close + 1 } else { short }
    }

    /// A word, which can have several tokens: `x.y`, `\x.body`, `1..5`.
    fn word(&mut self, start: usize, end: usize) {
        // the last part comes first
        let mut parts = vec![(start, end)];
        while let Some((start, end)) = parts.pop() {
            let part = &self.chars[start..end];
            let is_name_start = |c: &char| !c.is_ascii_digit() && !matches!(c, '-' | '#');
            let is_number = matches!(part, ['0'..='9', ..] | ['-', '0'..='9', ..]);
            let is_upper = matches!(part, ['A'..='Z', ..] | ['_', 'A'..='Z', ..]);
            let dot = part.iter().position(|c| *c == '.');
            let split = match (part, dot) {
                ([] | ['.'] | ['.', '.'] | ['.', '.', '='], _) => None,
                (['.', '.', '=', ..], _) => Some(3),
                (['.', '.', ..], _) => Some(2),
                (_, Some(dot)) if is_number && part.get(dot + 1) == Some(&'.') => Some(dot),
                ([first, .., '.'], _) if is_name_start(first) => Some(part.len() - 1),
                (['.', ..], _) => Some(1),
                ([first, ..], Some(dot)) if is_name_start(first) && !is_upper => Some(dot),
                _ => None,
            };
            match split {
                Some(n) => parts.extend([(start + n, end), (start, start + n)]),
                None => {
                    let kind = kind_of(&part.iter().collect::<String>());
                    self.add(start, end, kind);
                }
            }
        }
    }
}

fn kind_of(word: &str) -> Kind {
    let is_digit = |c: Option<char>| c.is_some_and(|c| c.is_ascii_digit());
    let mut chars = word.chars();
    let first = chars.next();
    match word {
        _ if is_digit(first) || (first == Some('-') && is_digit(chars.next())) => Kind::Number,
        _ if is_keyword(word) => Kind::Keyword,
        "->" | "<-" | "|" | ".." | "..=" | "." => Kind::Symbol,
        "_" => Kind::Wildcard,
        _ if first == Some('_') => Kind::Private,
        _ if last_segment(word).starts_with(|c: char| c.is_ascii_uppercase()) => Kind::Type,
        _ => Kind::Identifier,
    }
}
