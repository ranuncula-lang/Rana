//! Errors and warnings found before a program runs. Every message has a code (`docs/errors.md`).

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
