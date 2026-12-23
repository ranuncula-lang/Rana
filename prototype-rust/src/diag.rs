//! Errors and warnings found before a program runs. Every message has a code (`docs/errors.md`).

use crate::source::Sources;

/// A place in a source, by the number of the source. The offset counts code points.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Pos {
    pub source: usize,
    pub offset: usize,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Syntax,
    Type,
    Run,
    Warning,
}

impl Kind {
    pub fn text(self) -> &'static str {
        match self {
            Kind::Syntax => "syntax error",
            Kind::Type => "type error",
            Kind::Run => "runtime error",
            Kind::Warning => "warning",
        }
    }
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Note {
    pub pos: Pos,
    pub msg: String,
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Error {
    pub kind: Kind,
    pub code: &'static str,
    pub msg: String,
    pub pos: Option<Pos>,
    pub notes: Vec<Note>,
}

impl Error {
    pub fn new(kind: Kind, code: &'static str, pos: impl Into<Option<Pos>>, msg: impl Into<String>) -> Self {
        Error { kind, code, msg: msg.into(), pos: pos.into(), notes: Vec::new() }
    }

    /// An error that only a mistake in the checker can cause.
    pub fn internal(msg: String) -> Self {
        Error::new(Kind::Run, "R0999", None, format!("internal error: {msg}"))
    }

    pub fn with_note(mut self, pos: Pos, msg: impl Into<String>) -> Self {
        self.notes.push(Note { pos, msg: msg.into() });
        self
    }
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Warning {
    pub pos: Pos,
    pub code: &'static str,
    pub msg: String,
}

/// Text from a program, safe for a terminal: control characters are written as escape sequences.
pub fn safe(s: &str, keep_tabs: bool) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '\t' if keep_tabs => out.push(c),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => out.push_str(&format!("\\u{{{:X}}}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// A message with its place, the line of the source, and a `^` below the place.
fn at_place(pos: Pos, head: &str, msg: &str, sources: &Sources) -> String {
    let source = sources.get(pos.source);
    let (number, start) = source.line_of(pos.offset);
    let line = source.line_at(start);
    let column = pos.offset - start;
    let before: String = line.chars().take(column).collect();
    let pad: String = safe(&before, true).chars().map(|c| if c == '\t' { '\t' } else { ' ' }).collect();
    let (name, msg, line) = (safe(&source.name, true), safe(msg, false), safe(&line, true));
    format!("{name}:{number}:{}: {head}: {msg}\n  {line}\n  {pad}^", column + 1)
}

impl Error {
    /// The error as `rana` shows it.
    pub fn render(&self, sources: &Sources) -> String {
        let head = format!("{} [{}]", self.kind.text(), self.code);
        let Some(pos) = self.pos else { return format!("{head}: {}", safe(&self.msg, false)) };
        let mut parts = vec![at_place(pos, &head, &self.msg, sources)];
        parts.extend(self.notes.iter().map(|n| at_place(n.pos, "note", &n.msg, sources)));
        parts.join("\n")
    }
}

impl Warning {
    pub fn render(&self, sources: &Sources) -> String {
        at_place(self.pos, &format!("{} [{}]", Kind::Warning.text(), self.code), &self.msg, sources)
    }
}
