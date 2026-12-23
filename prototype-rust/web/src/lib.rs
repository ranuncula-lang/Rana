//! The exports of the `.wasm` file for pages. It has no imports. `rana_web.js` calls them, and `rana.js` gives the results
//! to a page as the Scala version does (`WebMain.scala`).
//!
//! The host writes its input at `input(length)`: a list of texts, each after its length in four bytes (the lowest
//! first). After `about`, `check`, `test` and `run` the answer at `output()`, `output_len()` is JSON.
//! `test` and `run` return 1 when the host has to do something first. The answer is then a list as in the input, and
//! the host goes on with `answer`. A failure of the module itself is a trap, after which it cannot be used again.
//!
//! This crate has no `unsafe` block, but it cannot forbid `unsafe_code`: the lint also counts `#[no_mangle]`.

mod messages;

use messages::Messages;
use rana_machine::cases::{Case, GivenFiles};
use rana_machine::code::Program;
use rana_machine::console::Console;
use rana_machine::driver::{self, Failed, Mode, Prelude};
use rana_machine::external::Answer;
use rana_machine::highlight::{self, KINDS};
use rana_machine::machine::{Error, Machine};
use rana_machine::message::Json;
use rana_machine::page::Ask;
use rana_machine::project::{language, VERSION};
use rana_machine::run::{Finished, Run, TestLine};
use rana_machine::{nest, object};
use std::cell::{OnceCell, RefCell};
use std::sync::Arc;

/// The memory for a program if the page sets no limit: a module has 4 GiB for everything.
const MAX_MEMORY: f64 = 3e9;

/// A program that runs, and the warnings about it.
struct Running {
    run: Run,
    warnings: Vec<Json>,
    is_test: bool,
}

thread_local! {
    static PRELUDE: OnceCell<Prelude> = const { OnceCell::new() };
    static INPUT: RefCell<Vec<u8>> = RefCell::default();
    static OUTPUT: RefCell<Vec<u8>> = RefCell::default();
    /// the program that waits for an answer
    static RUNNING: RefCell<Option<Running>> = RefCell::default();
}

// ---------------- input and output ----------------

/// Makes room for `len` bytes of input, which the host then writes at the result.
#[no_mangle]
pub extern "C" fn input(len: usize) -> *mut u8 {
    INPUT.with_borrow_mut(|i| {
        *i = vec![0; len];
        i.as_mut_ptr()
    })
}

#[no_mangle]
pub extern "C" fn output() -> *const u8 {
    OUTPUT.with_borrow(|o| o.as_ptr())
}

#[no_mangle]
pub extern "C" fn output_len() -> usize {
    OUTPUT.with_borrow(|o| o.len())
}

fn take_input() -> Vec<Vec<u8>> {
    split(&INPUT.take())
}

/// The parts of a list.
fn split(mut rest: &[u8]) -> Vec<Vec<u8>> {
    let mut parts = Vec::new();
    while let Some((len, after)) = rest.split_first_chunk() {
        let (part, after) = after.split_at(u32::from_le_bytes(*len) as usize);
        parts.push(part.to_vec());
        rest = after;
    }
    parts
}

fn text(bytes: Vec<u8>) -> String {
    String::from_utf8(bytes).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

fn give(output: impl Into<Vec<u8>>) {
    OUTPUT.set(output.into());
}

// ---------------- the source ----------------

/// The versions, the names of the kinds of tokens, and the error for a program that uses up the stack of the host.
#[no_mangle]
pub extern "C" fn about() {
    let sources = driver::sources();
    let too_deep = Messages::new(&sources).of_error(&nest::too_deep());
    let kinds: Vec<Json> = KINDS.map(Json::from).into();
    let about = object! {
        "version": VERSION, "languageVersion": language(), "tokenKinds": kinds, "tooDeep": too_deep,
    };
    give(about.to_string());
}

/// The input is the source. The output has three numbers in four bytes each for a token: where it starts and ends, and
/// its kind (`about`). Places count UTF-16 units, as in JavaScript.
#[no_mangle]
pub extern "C" fn tokenize() {
    let source = take_input().pop().map(text).unwrap_or_default();
    let chars: Vec<char> = source.chars().collect();
    let places = messages::utf16_places(&chars);
    let numbers = |t: highlight::Token| [places[t.start], places[t.end], t.kind as usize];
    let bytes = |t| numbers(t).into_iter().flat_map(|n| (n as u32).to_le_bytes());
    give(highlight::tokens(&chars).into_iter().flat_map(bytes).collect::<Vec<u8>>());
}

/// The input is the source, then the path and the bytes of each wasm module.
#[no_mangle]
pub extern "C" fn check() {
    let mut parts = take_input().into_iter();
    let messages = match load(&mut parts, Mode::Check) {
        Ok((_, warnings)) => warnings,
        Err(messages) => messages,
    };
    give(object! { "diagnostics": messages }.to_string());
}

/// The input is as in `check`.
#[no_mangle]
pub extern "C" fn test() -> i32 {
    let mut parts = take_input().into_iter();
    match load(&mut parts, Mode::Test) {
        Ok((machine, warnings)) => {
            let (program, mut machine) = machine.expect("a program with tests");
            machine.set_max_memory(256 << 20);
            machine.consoles = vec![Console::captured(Vec::new(), false)];
            go(Running { run: Run::new(&program, machine, true), warnings, is_test: true })
        }
        Err(messages) => end(object! { "results": Vec::new(), "exitCode": 2, "diagnostics": messages }),
    }
}

/// The input is standard input, the arguments as a list, then as in `check`. `max_memory`: the most bytes
/// for the values and the stack of the program, or 0.
#[no_mangle]
pub extern "C" fn run(max_memory: f64) -> i32 {
    let mut parts = take_input().into_iter();
    let stdin = parts.next().unwrap_or_default();
    let args = split(&parts.next().unwrap_or_default());
    match load(&mut parts, Mode::Run) {
        Ok((machine, warnings)) => {
            let (program, mut machine) = machine.expect("a program with an entry");
            let limit = if max_memory > 0.0 { max_memory.min(MAX_MEMORY) } else { MAX_MEMORY };
            machine.set_max_memory(limit as usize);
            machine.program_args = args.into_iter().map(text).collect();
            machine.consoles = vec![Console::captured(stdin, false)];
            go(Running { run: Run::new(&program, machine, false), warnings, is_test: false })
        }
        Err(messages) => end(object! { "events": Vec::new(), "exitCode": 2, "value": Json::Null, "diagnostics": messages }),
    }
}

type Started = (Program, Machine);

/// Checks a program, and makes a machine for it if it is to run. Returns the warnings too. `Err`: the messages.
fn load(parts: &mut impl Iterator<Item = Vec<u8>>, mode: Mode) -> Result<(Option<Started>, Vec<Json>), Vec<Json>> {
    let source = text(parts.next().unwrap_or_default());
    let mut modules = GivenFiles::default();
    while let (Some(path), Some(bytes)) = (parts.next(), parts.next()) {
        modules.insert(text(path), Arc::from(bytes));
    }
    let is_run = mode != Mode::Check;
    let case = Case { modules: Some(modules), ..Case::new(vec![(messages::SOURCE.to_string(), source)], ".", mode) };
    let mut sources = driver::sources();
    PRELUDE.with(|prelude| {
        let prelude = prelude.get_or_init(rana_prelude::prelude);
        let loaded = prelude.load(&case, &mut sources).and_then(|loaded| {
            let program = if is_run { Some(prelude.compile(&loaded)?) } else { None };
            Ok((program, loaded.warnings))
        });
        let mut messages = Messages::new(&sources);
        let (program, warnings) = loaded.map_err(|Failed { error, warnings }| {
            let mut all = messages.of_warnings(&warnings);
            all.push(messages.of_error(&error));
            all
        })?;
        let warnings = messages.of_warnings(&warnings);
        let Some(program) = program else { return Ok((None, warnings)) };
        match Machine::new(&program, false) {
            Ok(mut machine) => {
                machine.use_page();
                Ok((Some((program, machine)), warnings))
            }
            Err(e) => Err(warnings.into_iter().chain([Messages::of_run_error(&e)]).collect()),
        }
    })
}

// ---------------- the run ----------------

/// Goes on after a request. `kind`: 0 if the input is the answer, 1 if it is why there is none.
#[no_mangle]
pub extern "C" fn answer(kind: u32) -> i32 {
    let input = INPUT.take();
    let mut running = RUNNING.take().expect("a run that waits");
    running.run.machine.answer(if kind == 0 { Answer::Bytes(input) } else { Answer::Trap(text(input)) });
    go(running)
}

fn go(mut running: Running) -> i32 {
    if let Some(finished) = running.run.go() {
        return end(if running.is_test { result_of_tests(running, finished) } else { result_of_run(running, finished) });
    }
    give(request(&running.run.machine));
    RUNNING.set(Some(running));
    1
}

fn end(result: Json) -> i32 {
    give(result.to_string());
    0
}

/// What the host has to do, as a list. For a function of a wasm module: `call`, the path of the module, the name of the
/// function, `io` or nothing (see `rana_machine::external::Request`), and the bytes of the arguments. Else a name, and
/// for `sleep` the milliseconds.
fn request(machine: &Machine) -> Vec<u8> {
    let list = |parts: &[&[u8]]| parts.iter().flat_map(|p| [&(p.len() as u32).to_le_bytes(), *p].concat()).collect();
    if let Some(r) = machine.request() {
        return list(&[b"call", r.file.name.as_bytes(), r.function.as_bytes(), if r.is_io { b"io" } else { b"" }, r.bytes]);
    }
    match machine.ask().expect("a request") {
        Ask::Now => list(&[b"now"]),
        Ask::Monotonic => list(&[b"monotonic"]),
        Ask::UtcOffset => list(&[b"utc-offset"]),
        Ask::Random => list(&[b"random"]),
        Ask::Sleep(ms) => list(&[b"sleep", ms.to_string().as_bytes()]),
    }
}

fn result_of_run(running: Running, finished: Finished) -> Json {
    let Running { mut run, warnings: mut messages, .. } = running;
    let captured = run.machine.consoles[0].captured.take().unwrap_or_default();
    let event = |(text, is_error)| object! { "stream": if is_error { "err" } else { "out" }, "text": text };
    let events: Vec<Json> = captured.parts().map(event).collect();
    let value = match finished.result {
        Ok(value) if run.is_shown() => value.into(),
        Err(e) if !matches!(e, Error::Exit(_) | Error::Failed) => {
            messages.push(Messages::of_run_error(&e));
            Json::Null
        }
        _ => Json::Null,
    };
    object! { "events": events, "exitCode": finished.code as usize, "value": value, "diagnostics": messages }
}

fn result_of_tests(running: Running, finished: Finished) -> Json {
    let result = |r: &TestLine| {
        object! { "name": &*r.name, "pass": r.has_passed, "message": &*r.reason }
    };
    let results: Vec<Json> = running.run.results().iter().map(result).collect();
    object! { "results": results, "exitCode": finished.code as usize, "diagnostics": running.warnings }
}
