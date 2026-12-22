//! How deep the parts that walk trees recursively may go. A walk takes a `Level` for each step down; when there is
//! none left, the program is refused with the error E0601, so that no input can exhaust the stack.

use crate::diag::{Error, Kind};
use std::cell::Cell;

/// The browser gives WebAssembly a stack of about 1 MiB. Elsewhere the walks run on a thread with a stack of `STACK`.
#[cfg(target_arch = "wasm32")]
pub const LIMIT: usize = 2_000;
#[cfg(not(target_arch = "wasm32"))]
pub const LIMIT: usize = 50_000;

pub const STACK: usize = 1 << 30;

thread_local! {
    static DEPTH: Cell<usize> = const { Cell::new(0) };
    static EXCEEDED: Cell<bool> = const { Cell::new(false) };
}

/// One or more steps down. They end when this value is dropped.
pub struct Level(usize);

impl Drop for Level {
    fn drop(&mut self) {
        DEPTH.set(DEPTH.get() - self.0);
    }
}

/// None at the limit. A walk that cannot return an error stops there with any answer; `check` reports it later.
pub fn enter() -> Option<Level> {
    enter_many(1)
}

fn enter_many(n: usize) -> Option<Level> {
    if DEPTH.get() + n > LIMIT {
        EXCEEDED.set(true);
        return None;
    }
    DEPTH.set(DEPTH.get() + n);
    Some(Level(n))
}

/// `enter` for walks that can return an error.
pub fn level() -> Result<Level, Error> {
    enter().ok_or_else(too_deep)
}

/// `level` for code that builds a tree n levels deep in a loop.
pub fn levels(n: usize) -> Result<Level, Error> {
    enter_many(n).ok_or_else(too_deep)
}

/// The error if a walk has reached the limit since the last call.
pub fn check() -> Result<(), Error> {
    if EXCEEDED.replace(false) { Err(too_deep()) } else { Ok(()) }
}

fn too_deep() -> Error {
    EXCEEDED.set(false);
    let msg = "implementation limit: the expression is nested too deeply to check (split deeply nested parentheses, long `|>` chains or `do` blocks, or `case` with many arms)";
    Error::new(Kind::Syntax, "E0601", None, msg)
}
