//! Memory for what grows with the program: the heap, the stack and long texts. Rust ends the process when it gets no
//! memory for a `Vec`, so these ask first, and the program ends with an error of its own (R0001).

use crate::heap::MAX_SLOTS;
use crate::machine::{fail, Step};

/// The most bytes that a text or another object of the heap can have.
pub const MAX_BYTES: usize = MAX_SLOTS * 8;

/// What must stay free for all the small things that do not ask.
const SPARE: usize = if cfg!(target_arch = "wasm32") { 1 << 20 } else { 16 << 20 };

/// A copy of fewer bytes than this comes out of the spare room.
const SMALL: usize = 1 << 16;

pub fn out_of_memory<T>() -> Result<T, Box<crate::machine::Error>> {
    fail("out of memory")
}

/// Whether the system has this many bytes, besides the spare ones.
fn is_there(bytes: usize) -> bool {
    Vec::<u8>::new().try_reserve_exact(bytes.saturating_add(SPARE)).is_ok()
}

/// Makes room for `most` more items, or for fewer if the system does not have that much, but at least for `least`.
/// Afterwards there is still room for half as much again: built-ins copy a part of the values that they work on.
pub fn grow<T>(items: &mut Vec<T>, most: usize, least: usize) -> bool {
    let mut more = most.max(least);
    loop {
        if items.capacity() - items.len() >= more {
            return true;
        }
        let size = (items.len() + more).saturating_mul(size_of::<T>());
        if items.try_reserve_exact(more).is_ok() {
            if is_there(size / 2) {
                return true;
            }
            items.shrink_to_fit();
        }
        if more == least {
            return false;
        }
        more = (more / 2).max(least);
    }
}

/// Adds an item to a vector that can get long.
pub fn push<T>(items: &mut Vec<T>, item: T) -> Step {
    if items.len() == items.capacity() && !grow(items, items.len().max(16), 1) {
        return out_of_memory();
    }
    items.push(item);
    Ok(())
}

/// An error if there is no room to work with a text or another value of this many bytes: for a copy, the bounds of its
/// graphemes (4 times as many bytes) and a result.
pub fn check(bytes: usize) -> Step {
    if bytes < SMALL || bytes <= MAX_BYTES && is_there(8 * bytes) { Ok(()) } else { out_of_memory() }
}

/// Makes room for more bytes at the end of a text that gets longer step by step.
pub fn lengthen(text: &mut String, more: usize) -> Step {
    let is_too_long = text.len() + more > MAX_BYTES;
    if is_too_long || text.try_reserve(more).is_err() { out_of_memory() } else { Ok(()) }
}

/// Adds a part to a text.
pub fn add(text: &mut String, part: &str) -> Step {
    lengthen(text, part.len())?;
    text.push_str(part);
    Ok(())
}

/// Parts of a text whose escaped forms are short.
pub fn pieces(mut s: &str) -> impl Iterator<Item = &str> {
    std::iter::from_fn(move || {
        let (piece, rest) = s.split_at(s.floor_char_boundary(1 << 12));
        s = rest;
        (!piece.is_empty()).then_some(piece)
    })
}
