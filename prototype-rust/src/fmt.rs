//! `rana fmt` (`tools/Fmt.scala`). The tokens and the line breaks of a source are kept, except that several blank lines
//! become one. Only the spaces between tokens and the indentation change: 2 for each level, and inside `[ ]` and `%{ }`
//! whose first element is on the line of the opening bracket, the lines after it are aligned with that element.
//! The caller checks the syntax first.

use crate::source::Source;
use crate::syntax::lexer::{self, ends_word, starts_with_shebang};
use crate::{text, unicode};

/// The columns of a text: a grapheme cluster has 1, or 2 if it is wide.
fn width(s: &str) -> usize {
    if s.is_ascii() {
        return s.len();
    }
    let is_wide = |g: &str| g.chars().any(|c| text::in_ranges(&unicode::EAST_ASIAN_WIDE, c as u32));
    text::graphemes(s).into_iter().map(|g| if is_wide(g) { 2 } else { 1 }).sum()
}

#[derive(Clone, Copy, PartialEq)]
enum Class {
    Word,
    Open,
    Close,
    Comma,
    Colon,
    /// `\`, `@` and `!`, which stand right before the next token
    Prefix,
    /// the `.` after the parameters of a lambda
    LambdaDot,
    Text,
    Comment,
}

struct Token {
    class: Class,
    text: String,
    /// before it, since the last token
    line_breaks: usize,
    /// before it, on its line
    spaces: usize,
}

struct Scanner<'a> {
    source: &'a Source,
    tokens: Vec<Token>,
    line_breaks: usize,
    spaces: usize,
}

impl Scanner<'_> {
    /// Adds the token `start..end` and returns `end`.
    fn push(&mut self, class: Class, start: usize, end: usize) -> usize {
        let text = self.source.slice(start, end);
        self.tokens.push(Token { class, text, line_breaks: self.line_breaks, spaces: self.spaces });
        (self.line_breaks, self.spaces) = (0, 0);
        end
    }

    fn scan(mut self, start: usize) -> Vec<Token> {
        let chars = self.source.chars();
        let (mut i, mut depth) = (start, 0);
        // the depth where a `\` was seen, until the `.` after its parameters
        let mut lambda = None;
        while let Some(&c) = chars.get(i) {
            i = match c {
                '\n' => {
                    self.line_breaks += 1;
                    self.spaces = 0;
                    i + 1
                }
                ' ' | '\t' | '\r' => {
                    self.spaces += 1;
                    i + 1
                }
                ';' => {
                    let line = chars[i..].split(|c| *c == '\n').next().unwrap_or_default();
                    let len = line.iter().rposition(|c| !matches!(c, ' ' | '\t' | '\r')).map_or(0, |k| k + 1);
                    self.push(Class::Comment, i, i + len);
                    i + line.len()
                }
                '"' => self.push(Class::Text, i, lexer::string_end(self.source, i)),
                '(' | '[' | '{' => {
                    depth += 1;
                    self.push(Class::Open, i, i + 1)
                }
                ')' | ']' | '}' => {
                    depth -= 1;
                    self.push(Class::Close, i, i + 1)
                }
                ',' => self.push(Class::Comma, i, i + 1),
                ':' => self.push(Class::Colon, i, i + 1),
                '\\' => {
                    lambda = Some(depth);
                    self.push(Class::Prefix, i, i + 1)
                }
                '@' => self.push(Class::Prefix, i, i + 1),
                _ => {
                    let end = chars[i..].iter().position(|c| ends_word(*c)).map_or(chars.len(), |n| i + n);
                    let word: String = chars[i..end].iter().collect();
                    let dot = chars[i..end].iter().position(|c| *c == '.').map(|n| i + n);
                    match (word.as_str(), chars.get(end)) {
                        ("!", _) => self.push(Class::Prefix, i, end),
                        ("%", Some('{')) | ("#record" | "#copy" | "#re", Some('(')) => {
                            depth += 1;
                            self.push(Class::Open, i, end + 1)
                        }
                        // what stands after the `.` is the start of the body
                        _ if lambda == Some(depth) && dot.is_some() => {
                            let dot = dot.unwrap();
                            if dot > i {
                                self.push(Class::Word, i, dot);
                            }
                            lambda = None;
                            self.push(Class::LambdaDot, dot, dot + 1)
                        }
                        _ => self.push(Class::Word, i, end),
                    }
                }
            };
        }
        self.tokens
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Shape {
    /// `{ }` with items that end with `,`
    Block,
    /// `Eff { }`
    Row,
    Bracket,
}

/// An open bracket.
struct Frame {
    shape: Shape,
    /// the indentation of its line
    indent: usize,
    /// the indentation of its items, if it is a block
    items: usize,
    /// the column of its first element, if the others are aligned with it
    align: Option<usize>,
    /// in a block: whether the next token starts an item
    at_item: bool,
}

impl Frame {
    fn indent_of(&self, t: &Token) -> usize {
        match self.shape {
            _ if t.class == Class::Close => self.indent,
            Shape::Block if self.at_item => self.items,
            Shape::Block => self.items + 2,
            Shape::Row => self.indent + 2,
            Shape::Bracket => self.align.unwrap_or(self.indent + 2),
        }
    }

    /// The spaces between two tokens on a line.
    fn spaces(&self, before: &Token, t: &Token) -> usize {
        let is_block = self.shape == Shape::Block;
        match (before.class, t.class) {
            (_, Class::Comment) => t.spaces.max(1),
            (Class::Open, Class::Close) => 0,
            (Class::Open, _) => usize::from(before.text == "{" && is_block),
            (Class::Prefix, _) => 0,
            (_, Class::Close) => usize::from(t.text == "}" && is_block),
            (_, Class::Comma | Class::Colon | Class::LambdaDot) => 0,
            (Class::Word, _) if (before.text == ".." || before.text == "~") && t.spaces == 0 => 0,
            _ => 1,
        }
    }
}

pub fn format(source: &str) -> String {
    let source = Source::new("fmt", source);
    let start = lexer::start_offset(source.chars());
    let tokens = Scanner { source: &source, tokens: Vec::new(), line_breaks: 0, spaces: 0 }.scan(start);
    let mut out = source.slice(0, start);
    // the first frame stands for the source itself
    let mut frames = vec![Frame { shape: Shape::Block, indent: 0, items: 0, align: None, at_item: true }];
    let (mut column, mut line_indent) = (0, 0);
    for (i, t) in tokens.iter().enumerate() {
        let frame = frames.last_mut().expect("the first frame stays");
        let before = i.checked_sub(1).map(|k| &tokens[k]);
        match before {
            Some(before) if t.line_breaks == 0 => {
                let n = frame.spaces(before, t);
                out.push_str(&" ".repeat(n));
                column += n;
            }
            _ => {
                // a comment on a line of its own is indented as the code after it
                let code = tokens[i..].iter().find(|t| t.class != Class::Comment).unwrap_or(t);
                line_indent = frame.indent_of(code);
                if i > 0 || starts_with_shebang(source.chars()) {
                    out.push_str(&"\n".repeat(t.line_breaks.clamp(1, 2)));
                }
                out.push_str(&" ".repeat(line_indent));
                column = line_indent;
            }
        }
        out.push_str(&t.text);
        column = match t.text.rsplit_once('\n') {
            Some((_, last)) => width(last),
            None => column + width(&t.text),
        };
        match t.class {
            Class::Comment | Class::Close => (),
            class => frame.at_item = class == Class::Comma,
        }
        match t.class {
            Class::Open => {
                let is_row = |b: &Token| b.class == Class::Word && (b.text == "Eff" || b.text.ends_with(".Eff") && b.text.len() > 4);
                let shape = match t.text.as_str() {
                    "{" if before.is_some_and(is_row) => Shape::Row,
                    "{" => Shape::Block,
                    _ => Shape::Bracket,
                };
                let starts_here =
                    |n: &Token| n.line_breaks == 0 && n.class != Class::Comment && n.class != Class::Close;
                let is_aligned = (t.text == "[" || t.text == "%{") && tokens.get(i + 1).is_some_and(starts_here);
                let align = is_aligned.then_some(column);
                frames.push(Frame { shape, indent: line_indent, items: line_indent + 2, align, at_item: true });
            }
            Class::Close if frames.len() > 1 => {
                frames.pop();
            }
            _ => (),
        }
    }
    if !tokens.is_empty() {
        out.push('\n');
    }
    out
}
