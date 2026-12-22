//! The surface syntax: `lexer.rs` makes tokens of a source, `parser.rs` the tree in `ast.rs`. `../lower` translates
//! that tree into the one that the checker reads.

pub mod ast;
pub mod lexer;
pub mod parser;

use crate::diag::{Error, Kind, Pos};

type Parsed<T> = Result<T, Error>;

/// Fails with a syntax error.
pub fn fail<T>(code: &'static str, pos: Pos, msg: impl Into<String>) -> Parsed<T> {
    Err(Error::new(Kind::Syntax, code, pos, msg))
}

/// The part of a full name after the last `.`.
pub fn last_segment(name: &str) -> &str {
    name.rsplit_once('.').map_or(name, |(_, last)| last)
}

/// Whether the name is that of a type, a constructor or a namespace: `Pair`, `Json.Null`, `_Hidden`.
pub fn is_upper_name(name: &str) -> bool {
    let last = last_segment(name);
    last.strip_prefix('_').unwrap_or(last).starts_with(|c: char| c.is_ascii_uppercase())
}

/// Whether the name starts as that of a value or a type variable: with a-z, a character outside ASCII, or `_` not
/// before an upper-case letter.
pub fn is_lower_start(name: &str) -> bool {
    match name.strip_prefix('_') {
        Some(rest) => !rest.starts_with(|c: char| c.is_ascii_uppercase()),
        None => name.starts_with(|c: char| c.is_ascii_lowercase() || !c.is_ascii()),
    }
}
