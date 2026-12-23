//! Errors and warnings as a page gets them: `{ severity, message, from, to, code }`, and `related` for notes.

use rana_machine::diag::{safe, Error, Kind, Pos, Warning};
use rana_machine::highlight::{self, Token};
use rana_machine::machine;
use rana_machine::message::Json;
use rana_machine::object;
use rana_machine::source::Sources;

/// The name of the only source.
pub const SOURCE: &str = "main.rana";

pub struct Messages<'a> {
    sources: &'a Sources,
    /// of the source, once they are needed
    places: Vec<usize>,
    tokens: Vec<Token>,
}

impl<'a> Messages<'a> {
    pub fn new(sources: &'a Sources) -> Self {
        Messages { sources, places: Vec::new(), tokens: Vec::new() }
    }

    pub fn of_warnings(&mut self, warnings: &[Warning]) -> Vec<Json> {
        warnings.iter().map(|w| self.message("warning", Kind::Warning, w.code, &w.msg, Some(w.pos))).collect()
    }

    pub fn of_error(&mut self, e: &Error) -> Json {
        let message = self.message("error", e.kind, e.code, &e.msg, e.pos);
        let notes = e.notes.iter().filter_map(|n| {
            let (from, to) = self.range(n.pos)?;
            Some(object! { "from": from, "to": to, "message": safe(&n.msg, false) })
        });
        let notes: Vec<Json> = notes.collect();
        match message {
            Json::Object(mut fields) if !notes.is_empty() => {
                fields.push(("related".to_string(), notes.into()));
                Json::Object(fields)
            }
            message => message,
        }
    }

    /// An error without a place.
    pub fn of_run_error(e: &machine::Error) -> Json {
        object! { "severity": "error", "message": e.to_string(), "from": 0, "to": 0, "code": e.code() }
    }

    fn message(&mut self, severity: &str, kind: Kind, code: &str, msg: &str, pos: Option<Pos>) -> Json {
        let (from, to) = pos.and_then(|pos| self.range(pos)).unwrap_or((0, 0));
        let message = format!("{} [{code}]: {}", kind.text(), safe(msg, false));
        object! { "severity": severity, "message": message, "from": from, "to": to, "code": code }
    }

    /// The token at a place, if it is in the source of the program.
    fn range(&mut self, pos: Pos) -> Option<(usize, usize)> {
        let source = self.sources.get(pos.source);
        if &*source.name != SOURCE {
            return None;
        }
        let chars = source.chars();
        if self.places.is_empty() {
            self.places = utf16_places(chars);
            self.tokens = highlight::tokens(chars);
        }
        let end = highlight::token_end(&self.tokens, chars, pos.offset);
        Some((self.places[pos.offset.min(chars.len())], self.places[end]))
    }
}

/// For each offset, how many UTF-16 units are before it.
pub fn utf16_places(chars: &[char]) -> Vec<usize> {
    let mut place = 0;
    let after = chars.iter().map(|c| {
        place += c.len_utf16();
        place
    });
    std::iter::once(0).chain(after).collect()
}
