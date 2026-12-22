//! The exports of `rana_machine.wasm`. The module has no imports, so any host can run it.
//!
//! This crate has no `unsafe` block, but it cannot forbid `unsafe_code`: the lint also counts `#[no_mangle]`.

use rana_machine::cases::Case;
use rana_machine::diag::Error;
use rana_machine::driver::{self, Mode};
use rana_machine::run::{capture_sources, Answer};
use rana_machine::{machine::Machine, nest, programs, project};
use std::cell::RefCell;

#[derive(Default)]
struct Last {
    text: String,
    warnings: String,
    collections: u64,
    marked_words: u64,
}

/// Programs for hosts that only pass numbers.
const FIB: &[u8] = include_bytes!("../../programs/fib32.rana");
const RESUME: &[u8] = include_bytes!("../../programs/resume100k.rana");

thread_local! {
    /// What `run_sources` reads.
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

/// Change how deep the walks of `rana_machine::nest` may go. The limit that the module starts with is for a host with
/// a stack of 1 MiB for calls, such as a browser. Wasmtime has 512 KiB, unless `max-wasm-stack` says otherwise.
#[no_mangle]
pub extern "C" fn set_nest_limit(steps: usize) {
    nest::set_limit(steps);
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

/// Check and run a program from its sources. The input is a list of texts, each after its length in four bytes (the
/// lowest first): standard input, the arguments (each ends with a 0), then the name and the text of each source.
/// `mode`: 0 to run the entry, 1 to check, 2 to run the tests. `check`: 0, or collect before each `check`th allocation.
/// The text is that of `run::capture_sources`, and the warnings are at `warnings_ptr()`, `warnings_len()`.
#[no_mangle]
pub extern "C" fn run_sources(mode: u32, check: u32) {
    let input = INPUT.with(|i| i.take());
    let mut parts = split(&input).into_iter();
    let stdin = parts.next().unwrap_or_default().to_vec();
    let args = text(parts.next().unwrap_or_default()).split_terminator('\0').map(String::from).collect();
    let mut texts = Vec::new();
    while let (Some(name), Some(source)) = (parts.next(), parts.next()) {
        texts.push((text(name), source));
    }
    let mode = [Mode::Run, Mode::Check, Mode::Test][mode as usize];
    answer(texts, mode, args, stdin, check);
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn split(mut input: &[u8]) -> Vec<&[u8]> {
    let mut parts = Vec::new();
    while let Some((len, rest)) = input.split_first_chunk() {
        let (part, rest) = rest.split_at(u32::from_le_bytes(*len) as usize);
        parts.push(part);
        input = rest;
    }
    parts
}

fn answer(files: Vec<(String, &[u8])>, mode: Mode, args: Vec<String>, stdin: Vec<u8>, check: u32) {
    let mut sources = driver::sources();
    let texts: Result<Vec<_>, _> =
        files.into_iter().map(|(name, bytes)| Ok((name.clone(), project::decode(&name, bytes, &mut sources)?))).collect();
    let last = match texts {
        Err(e) => Answer { text: format!("error {}", Error::render(&e, &sources)), ..Answer::default() },
        Ok(texts) => {
            let case = Case { texts, base: ".".into(), mode };
            capture_sources(&rana_prelude::prelude(), &case, args, stdin, check)
        }
    };
    let warnings = last.warnings.join("\n");
    LAST.with(|l| {
        *l.borrow_mut() =
            Last { text: last.text, warnings, collections: last.collections, marked_words: last.marked_words }
    });
}

/// Run a program of the module itself: 0 is `programs/fib32.rana`, 1 is `programs/resume100k.rana`. The result is the
/// number that it prints, or a trap.
#[no_mangle]
pub extern "C" fn run_program(which: u32, check: u32) -> i64 {
    answer(vec![("main.rana".into(), [FIB, RESUME][which as usize])], Mode::Run, Vec::new(), Vec::new(), check);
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
pub extern "C" fn warnings_ptr() -> *const u8 {
    LAST.with(|l| l.borrow().warnings.as_ptr())
}

#[no_mangle]
pub extern "C" fn warnings_len() -> usize {
    LAST.with(|l| l.borrow().warnings.len())
}

#[no_mangle]
pub extern "C" fn collections() -> u64 {
    LAST.with(|l| l.borrow().collections)
}

#[no_mangle]
pub extern "C" fn marked_words() -> u64 {
    LAST.with(|l| l.borrow().marked_words)
}
