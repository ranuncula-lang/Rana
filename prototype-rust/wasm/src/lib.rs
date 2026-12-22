//! The exports of `rana_machine.wasm`. The module has no imports, so any host can run it.
//!
//! This crate has no `unsafe` block, but it cannot forbid `unsafe_code`: the lint also counts `#[no_mangle]`.

use rana_machine::{machine::Machine, programs};
use std::cell::RefCell;

#[derive(Default)]
struct Last {
    text: String,
    collections: u64,
    marked_words: u64,
}

thread_local! {
    static LAST: RefCell<Last> = RefCell::default();
}

/// Run the program `letter` (the code of 'A' to 'D') with `n`. Returns 0, or 1 for a runtime error. The result or
/// the message is the UTF-8 text at `text_ptr()`, `text_len()` until the next run.
#[no_mangle]
pub extern "C" fn run(letter: u32, n: i32, check: u32) -> i32 {
    let program = char::from_u32(letter).and_then(|l| programs::by_letter(l, n as i64));
    let mut last = Last { text: "no such program".to_string(), ..Last::default() };
    let mut code = 1;
    if let Some(p) = program {
        let mut m = Machine::new(&p, check != 0);
        last.text = match m.run(0) {
            Ok(text) => {
                code = 0;
                text
            }
            Err(e) => e.to_string(),
        };
        let s = m.heap().stats();
        (last.collections, last.marked_words) = (s.collections, s.marked_words);
    }
    LAST.with(|l| *l.borrow_mut() = last);
    code
}

/// `run` for hosts that only read numbers, such as `wasmtime run --invoke`: the result, or a trap.
#[no_mangle]
pub extern "C" fn run_int(letter: u32, n: i32, check: u32) -> i64 {
    assert_eq!(run(letter, n, check), 0);
    LAST.with(|l| l.borrow().text.parse().unwrap())
}

#[no_mangle]
pub extern "C" fn text_ptr() -> *const u8 {
    LAST.with(|l| l.borrow().text.as_ptr())
}

#[no_mangle]
pub extern "C" fn text_len() -> usize {
    LAST.with(|l| l.borrow().text.len())
}

#[no_mangle]
pub extern "C" fn collections() -> u64 {
    LAST.with(|l| l.borrow().collections)
}

#[no_mangle]
pub extern "C" fn marked_words() -> u64 {
    LAST.with(|l| l.borrow().marked_words)
}
