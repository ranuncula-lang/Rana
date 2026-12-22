//! The exports of `rana_machine.wasm`. The module has no imports, so any host can run it.
//!
//! This crate has no `unsafe` block, but it cannot forbid `unsafe_code`: the lint also counts `#[no_mangle]`.

use rana_machine::{load::load, machine::Machine, programs, run::capture};
use std::cell::RefCell;

#[derive(Default)]
struct Last {
    text: String,
    collections: u64,
    marked_words: u64,
}

/// Programs that the Scala version compiled, for hosts that only pass numbers.
const FIB: &[u8] = include_bytes!("../../programs/fib32.rir");
const RESUME: &[u8] = include_bytes!("../../programs/resume100k.rir");

thread_local! {
    /// The bytes of the file, the arguments (each ends with a 0) and standard input for `run_file`.
    static INPUT: RefCell<Vec<u8>> = RefCell::default();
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

/// Make room for `len` bytes of input, which the host then writes at the result.
#[no_mangle]
pub extern "C" fn input(len: usize) -> *mut u8 {
    INPUT.with(|i| {
        let mut i = i.borrow_mut();
        *i = vec![0; len];
        i.as_mut_ptr()
    })
}

/// Run the .rir file in the first `file` bytes of the input. The next `args` bytes are the arguments, and the rest is
/// standard input. `check`: 0, or collect before each `check`th allocation. The text is that of `run::capture`.
#[no_mangle]
pub extern "C" fn run_file(file: usize, args: usize, tests: u32, check: u32) {
    let input = INPUT.with(|i| i.take());
    let (file, rest) = input.split_at(file);
    let (args, stdin) = rest.split_at(args);
    let args = String::from_utf8_lossy(args).split_terminator('\0').map(String::from).collect();
    run_bytes(file, args, tests != 0, stdin.to_vec(), check);
}

fn run_bytes(file: &[u8], args: Vec<String>, tests: bool, stdin: Vec<u8>, check: u32) {
    let last = match load(file) {
        Err(e) => Last { text: format!("not loaded: {e}"), ..Last::default() },
        Ok(p) => {
            let mut m = Machine::new(&p, check > 0);
            if check > 0 {
                m.set_check_interval(check);
            }
            m.program_args = args;
            let (text, m) = capture(&p, m, tests, stdin);
            let s = m.heap().stats();
            Last { text, collections: s.collections, marked_words: s.marked_words }
        }
    };
    LAST.with(|l| *l.borrow_mut() = last);
}

/// Run a program of the module itself: 0 is `programs/fib32.rir`, 1 is `programs/resume100k.rir`. The result is the
/// number that it prints, or a trap.
#[no_mangle]
pub extern "C" fn run_compiled(which: u32, check: u32) -> i64 {
    run_bytes([FIB, RESUME][which as usize], Vec::new(), false, Vec::new(), check);
    LAST.with(|l| l.borrow().text.strip_prefix("output ").unwrap().parse().unwrap())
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
