//! How deep the parts that walk trees recursively may go. A walk takes a `Level` for each step down; when there is
//! none left, the program is refused with the error E0601, so that no input can exhaust the stack.

use crate::diag::{Error, Kind};
use std::cell::Cell;

/// The browser gives WebAssembly less than 1 MiB for calls, and a program cannot find out how much is left. So every
/// step down, which is a call of a function with `level` or `enter` up to the next such call, must use at most about
/// 420 bytes. A function that needs more takes several steps, or calls functions that are not inlined.
#[cfg(target_arch = "wasm32")]
pub const LIMIT: usize = 2_100;
#[cfg(not(target_arch = "wasm32"))]
pub const LIMIT: usize = 5_000;

/// How many steps down all walks of a program may take together. Code can grow exponentially, for example with the
/// depth of `case` in `case`; the Scala version runs out of memory or time then. The tests need at most 60,000 steps.
const MAX_WORK: u64 = 1_500_000_000;

/// The stack of the thread for the walks, where the program can choose it.
pub const STACK: usize = 256 << 20;

thread_local! {
    static MOST: Cell<usize> = const { Cell::new(LIMIT) };
    static DEPTH: Cell<usize> = const { Cell::new(0) };
    static WORK: Cell<u64> = const { Cell::new(0) };
    static EXCEEDED: Cell<bool> = const { Cell::new(false) };
}

/// One or more steps down. They end when this value is dropped.
pub struct Level(usize);

impl Drop for Level {
    fn drop(&mut self) {
        DEPTH.set(DEPTH.get() - self.0);
    }
}

/// Starts the work on a program: the limit has not been reached.
pub fn start() {
    EXCEEDED.set(false);
    WORK.set(0);
}

/// Counts `steps` more, for a part that keeps memory, so that the limit is reached before the memory is used up.
pub fn work(steps: u64) {
    WORK.set(WORK.get() + steps);
}

/// Changes the limit of this thread, for hosts with another stack and for tests.
pub fn set_limit(limit: usize) {
    MOST.set(limit);
}

/// None at a limit, and from then on. A walk that cannot return an error stops there with any answer; `check` reports
/// it later.
pub fn enter() -> Option<Level> {
    enter_many(1)
}

fn enter_many(n: usize) -> Option<Level> {
    WORK.set(WORK.get() + 1);
    if EXCEEDED.get() || DEPTH.get() + n > MOST.get() || WORK.get() > MAX_WORK {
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

/// The error if a walk has reached the limit since `start`. What was found after that is not to be trusted, errors
/// included.
pub fn check() -> Result<(), Error> {
    if EXCEEDED.get() { Err(too_deep()) } else { Ok(()) }
}

pub fn too_deep() -> Error {
    let msg = "implementation limit: the expression is nested too deeply to check (split deeply nested parentheses, long `|>` chains or `do` blocks, or `case` with many arms)";
    Error::new(Kind::Syntax, "E0601", None, msg)
}

/// Drops the parts of deep trees one after the other, not one inside the other.
pub struct Drops<T> {
    waiting: Cell<Vec<T>>,
    running: Cell<bool>,
}

impl<T> Drops<T> {
    pub const fn new() -> Self {
        Drops { waiting: Cell::new(Vec::new()), running: Cell::new(false) }
    }

    /// Drops `part` now, or after the part that is being dropped.
    pub fn add(&self, part: T) {
        let mut waiting = self.waiting.take();
        waiting.push(part);
        self.waiting.set(waiting);
        if self.running.replace(true) {
            return;
        }
        while let Some(part) = self.next() {
            drop(part);
        }
        self.running.set(false);
    }

    fn next(&self) -> Option<T> {
        let mut waiting = self.waiting.take();
        let part = waiting.pop();
        self.waiting.set(waiting);
        part
    }
}

impl<T> Default for Drops<T> {
    fn default() -> Self {
        Drops::new()
    }
}
