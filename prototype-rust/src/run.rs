//! Runs a program that `load.rs` read, as `rana run` and `rana test` do.

use crate::code::Program;
use crate::console::Console;
use crate::machine::{Error, Machine};

/// What a run left.
pub struct Outcome {
    /// The text of the value, when the entry is not a computation, or the lines of the tests.
    pub result: Result<String, Error>,
    pub machine: Machine,
}

pub fn run(p: &Program, mut m: Machine, tests: bool) -> Outcome {
    let result = if tests { Ok(run_tests(p, &mut m)) } else { run_entry(p, &mut m) };
    m.consoles.truncate(1);
    m.consoles[0].flush();
    Outcome { result, machine: m }
}

fn run_entry(p: &Program, m: &mut Machine) -> Result<String, Error> {
    match (p.inspect, p.entry) {
        (Some(g), _) => m.show(g as usize),
        (None, Some(g)) => m.run_io(g as usize).map(|()| String::new()),
        _ => Err(Error::Unsupported("a program without an entry".to_string())),
    }
}

fn run_tests(p: &Program, m: &mut Machine) -> String {
    let (mut lines, mut passed) = (Vec::new(), 0);
    for (name, g) in &p.tests {
        lines.push(match m.run_test(*g as usize) {
            Ok(None) => {
                passed += 1;
                format!("ok   {name}")
            }
            Ok(Some(reason)) if reason.is_empty() => format!("FAIL {name}"),
            Ok(Some(reason)) => format!("FAIL {name}: {reason}"),
            Err(e) => format!("FAIL {name}: {e}"),
        });
    }
    lines.push(format!(";; tests: {}, passed: {passed}", p.tests.len()));
    lines.join("\n")
}

/// Run with everything in memory. The text is what `CaseRunner` of the Scala version compares: `output` and what
/// the program wrote or its value, `error` and the message, or `unsupported` and what is missing.
pub fn capture(p: &Program, mut m: Machine, tests: bool, input: Vec<u8>) -> (String, Machine) {
    m.consoles = vec![Console::captured(input, false)];
    let Outcome { result, mut machine } = run(p, m, tests);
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
