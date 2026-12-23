//! Runs a program, as `rana run` and `rana test` do.

use crate::cases::Case;
use crate::code::Program;
use crate::console::Console;
use crate::driver::{self, Mode, Prelude};
use crate::machine::{Error, Machine};

/// What a run left.
pub struct Outcome {
    /// The text of the value, when the entry is not a computation, or the lines of the tests.
    pub result: Result<String, Error>,
    /// The exit code of `rana`: 1 if a test failed, 3 for a runtime error (also in a test), n for `Io.exit n`.
    pub code: i32,
    pub machine: Machine,
}

pub fn run(p: &Program, mut m: Machine, tests: bool) -> Outcome {
    let (result, code) = if tests {
        let (text, code) = run_tests(p, &mut m);
        (Ok(text), code)
    } else {
        let result = run_entry(p, &mut m);
        let code = match &result {
            Ok(_) => 0,
            Err(Error::Exit(n)) => *n,
            Err(_) => 3,
        };
        (result, code)
    };
    m.consoles.truncate(1);
    let (result, code) = match m.consoles[0].flush() {
        Err(e) if !matches!(result, Err(Error::Write(_))) => (Err(Error::Write(e)), 3),
        _ => (result, code),
    };
    Outcome { result, code, machine: m }
}

fn run_entry(p: &Program, m: &mut Machine) -> Result<String, Error> {
    match (p.inspect, p.entry) {
        (Some(g), _) => m.show(g as usize),
        (None, Some(g)) => m.run_io(g as usize).map(|()| String::new()),
        _ => Err(Error::Unsupported("a program without an entry".to_string())),
    }
}

/// The lines to print, and the exit code.
fn run_tests(p: &Program, m: &mut Machine) -> (String, i32) {
    let (mut lines, mut passed, mut has_error) = (Vec::new(), 0, false);
    for (name, g) in &p.tests {
        lines.push(match m.run_test(*g as usize) {
            Ok(None) => {
                passed += 1;
                format!("ok   {name}")
            }
            Ok(Some(reason)) if reason.is_empty() => format!("FAIL {name}"),
            Ok(Some(reason)) => format!("FAIL {name}: {reason}"),
            Err(e) => {
                has_error = true;
                format!("FAIL {name}: {e}")
            }
        });
    }
    lines.push(format!(";; tests: {}, passed: {passed}", p.tests.len()));
    let code = match () {
        () if has_error => 3,
        () if passed < p.tests.len() => 1,
        () => 0,
    };
    (lines.join("\n"), code)
}

/// Run with everything in memory. The text is what `CaseRunner` of the Scala version compares: `output` and what
/// the program wrote or its value, `error` and the message, or `unsupported` and what is missing.
pub fn capture(p: &Program, mut m: Machine, tests: bool, input: Vec<u8>) -> (String, Machine) {
    m.consoles = vec![Console::captured(input, false)];
    let Outcome { result, mut machine, .. } = run(p, m, tests);
    let written = machine.consoles[0].captured.take().unwrap();
    let written = written.strip_suffix('\n').unwrap_or(&written);
    let text = match result {
        Ok(s) if tests || p.inspect.is_some() => format!("output {s}"),
        Ok(_) => format!("output {written}"),
        Err(Error::Exit(n)) if written.is_empty() => format!("output [exit {n}]"),
        Err(Error::Exit(n)) => format!("output {written}\n[exit {n}]"),
        Err(Error::Unsupported(what)) => format!("unsupported {what}"),
        Err(e) => format!("error {e}"),
    };
    (text, machine)
}

/// What `capture_sources` gives.
#[derive(Default)]
pub struct Answer {
    /// The text of `capture`, or `error` and an error found before the run.
    pub text: String,
    pub warnings: Vec<String>,
    pub collections: u64,
    pub marked_words: u64,
}

/// Checks and runs a program from its sources, with everything in memory. `check_gc`: 0, or collect before each
/// `check_gc`th allocation.
pub fn capture_sources(prelude: &Prelude, case: &Case, args: Vec<String>, input: Vec<u8>, check_gc: u32) -> Answer {
    let mut sources = driver::sources();
    let compiled = prelude.load(case, &mut sources).and_then(|loaded| {
        let program = if case.mode == Mode::Check { None } else { Some(prelude.compile(&loaded)?) };
        Ok((loaded, program))
    });
    let (loaded, program) = match compiled {
        Ok(done) => done,
        Err(failed) => {
            let warnings = failed.warnings.iter().map(|w| w.render(&sources)).collect();
            return Answer { text: format!("error {}", failed.error.render(&sources)), warnings, ..Answer::default() };
        }
    };
    let warnings = loaded.warnings.iter().map(|w| w.render(&sources)).collect();
    let Some(program) = program else {
        return Answer { text: format!("output {}", loaded.report()), warnings, ..Answer::default() };
    };
    let mut machine = Machine::new(&program, check_gc > 0);
    machine.set_max_memory(1 << 30);
    if check_gc > 0 {
        machine.set_check_interval(check_gc);
    }
    machine.program_args = args;
    let (text, machine) = capture(&program, machine, case.mode == Mode::Test, input);
    let stats = machine.heap().stats();
    Answer { text, warnings, collections: stats.collections, marked_words: stats.marked_words }
}
