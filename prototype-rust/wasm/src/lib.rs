//! The exports of `rana_machine.wasm`. The module has no imports, so any host can run it.
//!
//! This crate has no `unsafe` block, but it cannot forbid `unsafe_code`: the lint also counts `#[no_mangle]`.

use rana_machine::cases::{Case, GivenFiles};
use rana_machine::diag::Error;
use rana_machine::driver::{self, Mode};
use rana_machine::external::Answer;
use rana_machine::run::{CapturedRun, Report};
use rana_machine::{machine::Machine, nest, programs, project};
use std::cell::RefCell;
use std::sync::Arc;

#[derive(Default)]
struct Last {
    text: Vec<u8>,
    warnings: String,
    collections: u64,
    marked_words: u64,
}

/// Programs for hosts that only pass numbers.
const FIB: &[u8] = include_bytes!("../../programs/fib32.rana");
const RESUME: &[u8] = include_bytes!("../../programs/resume100k.rana");

thread_local! {
    /// What `run_sources` and `answer` read.
    static INPUT: RefCell<Vec<u8>> = RefCell::default();
    /// The run that waits for an answer.
    static RUN: RefCell<Option<CapturedRun>> = RefCell::default();
    static LAST: RefCell<Last> = RefCell::default();
}

/// Run the program `letter` (the code of 'A' to 'D') with `n`. Returns 0, or 1 for a runtime error. The result or
/// the message is the UTF-8 text at `text_ptr()`, `text_len()` until the next run.
#[no_mangle]
pub extern "C" fn run(letter: u32, n: i32, check: u32) -> i32 {
    let program = char::from_u32(letter).and_then(|l| programs::by_letter(l, n as i64));
    let mut last = Last { text: b"no such program".to_vec(), ..Last::default() };
    let mut code = 1;
    if let Some(p) = program {
        let mut m = Machine::new(&p, check != 0).expect("room for a small program");
        last.text = match m.run(0) {
            Ok(text) => {
                code = 0;
                text.into_bytes()
            }
            Err(e) => e.to_string().into_bytes(),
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
/// lowest first): standard input, the arguments (each ends with a 0), then the name and the text of each source, then
/// the path and the bytes of each wasm module. `sources`: how many sources there are.
/// `mode`: 0 to run the entry, 1 to check, 2 to run the tests. `check`: 0, or collect before each `check`th allocation.
/// The result is 0 when the program has ended. The text is that of `run::capture_sources`, and the warnings are at
/// `warnings_ptr()`, `warnings_len()`. The result is 1 when the host has to call a function of a wasm module: the text
/// is then a list as in the input, with the path of the module, the name of the function, `io` or nothing (see
/// `rana_machine::external::Request`), and the bytes of the arguments. The host goes on with `answer`.
#[no_mangle]
pub extern "C" fn run_sources(mode: u32, check: u32, sources: usize) -> i32 {
    let input = INPUT.with(|i| i.take());
    let mut parts = split(&input).into_iter();
    let stdin = parts.next().unwrap_or_default().to_vec();
    let args = text(parts.next().unwrap_or_default()).split_terminator('\0').map(String::from).collect();
    let mut files = Vec::new();
    while let (Some(name), Some(bytes)) = (parts.next(), parts.next()) {
        files.push((text(name), bytes));
    }
    let modules = files.split_off(sources).into_iter().map(|(path, bytes)| (path, Arc::from(bytes))).collect();
    let mode = [Mode::Run, Mode::Check, Mode::Test][mode as usize];
    start(files, modules, mode, args, stdin, check)
}

/// Go on after a call. `kind`: 0 if the input is what the function returned, 1 if it is why the function failed. The
/// result is as in `run_sources`.
#[no_mangle]
pub extern "C" fn answer(kind: u32) -> i32 {
    let input = INPUT.with(|i| i.take());
    let mut run = RUN.with(|r| r.take()).expect("a run that waits");
    run.run.machine.answer(if kind == 0 { Answer::Bytes(input) } else { Answer::Trap(text(&input)) });
    go(run)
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

fn start(files: Vec<(String, &[u8])>, modules: GivenFiles, mode: Mode, args: Vec<String>, stdin: Vec<u8>, check: u32) -> i32 {
    let mut sources = driver::sources();
    let texts: Result<Vec<_>, _> =
        files.into_iter().map(|(name, bytes)| Ok((name.clone(), project::decode(&name, bytes, &mut sources)?))).collect();
    let texts = match texts {
        Ok(texts) => texts,
        Err(e) => return end(Report { text: format!("error {}", Error::render(&e, &sources)), ..Report::default() }),
    };
    let case = Case { modules: Some(modules), ..Case::new(texts, "", mode) };
    match CapturedRun::start(&rana_prelude::prelude(), &case, args, stdin, check) {
        Ok(run) => go(run),
        Err(report) => end(report),
    }
}

fn go(mut run: CapturedRun) -> i32 {
    if let Some(report) = run.go() {
        return end(report);
    }
    let r = run.run.machine.request().expect("a request");
    let parts = [r.file.name.as_bytes(), r.function.as_bytes(), if r.is_io { b"io" } else { b"" }, r.bytes];
    let list = parts.iter().flat_map(|p| [&(p.len() as u32).to_le_bytes(), *p].concat()).collect();
    LAST.with(|l| l.borrow_mut().text = list);
    RUN.with(|r| *r.borrow_mut() = Some(run));
    1
}

fn end(report: Report) -> i32 {
    let Report { text, warnings, collections, marked_words } = report;
    let last = Last { text: text.into_bytes(), warnings: warnings.join("\n"), collections, marked_words };
    LAST.with(|l| *l.borrow_mut() = last);
    0
}

fn last_text() -> String {
    LAST.with(|l| text(&l.borrow().text))
}

/// Run a program of the module itself: 0 is `programs/fib32.rana`, 1 is `programs/resume100k.rana`. The result is the
/// number that it prints, or a trap.
#[no_mangle]
pub extern "C" fn run_program(which: u32, check: u32) -> i64 {
    let files = vec![("main.rana".into(), [FIB, RESUME][which as usize])];
    start(files, GivenFiles::default(), Mode::Run, Vec::new(), Vec::new(), check);
    last_text().strip_prefix("output ").unwrap().parse().unwrap()
}

/// `run` for hosts that only read numbers, such as `wasmtime run --invoke`: the result, or a trap.
#[no_mangle]
pub extern "C" fn run_int(letter: u32, n: i32, check: u32) -> i64 {
    assert_eq!(run(letter, n, check), 0);
    last_text().parse().unwrap()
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
