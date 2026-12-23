//! Runs a program, as `rana run` and `rana test` do.

use crate::cases::Case;
use crate::code::Program;
use crate::console::Console;
use crate::driver::{self, Mode, Prelude};
use crate::external::Host;
use crate::machine::{Error, Machine, TestResult};
use crate::prims::show;

/// How a run ended.
pub struct Finished {
    /// The text of the value, when the entry is not a computation, or the lines of the tests.
    pub result: Result<String, Error>,
    /// The exit code of `rana`: 1 if a test failed, 3 for a runtime error (also in a test), n for `Io.exit n`.
    pub code: i32,
}

/// A run that the host goes on with (`go`) after each call that it has done.
pub struct Run {
    pub machine: Machine,
    stage: Stage,
    is_test: bool,
    is_shown: bool,
    /// their names and globals
    tests: Vec<(String, u32)>,
    /// of the tests that are done
    results: Vec<TestLine>,
    has_error: bool,
    /// Why the entry could not be started.
    early: Option<Error>,
}

/// How a test ended.
pub struct TestLine {
    pub name: String,
    pub has_passed: bool,
    /// why it failed, if that is known
    pub reason: String,
}

/// What the machine works on.
enum Stage {
    Entry,
    /// a test, by its number
    Test(usize),
    /// why the test failed
    Reason(usize),
}

impl Run {
    pub fn new(p: &Program, machine: Machine, is_test: bool) -> Self {
        let (tests, is_shown, results) = (p.tests.clone(), p.inspect.is_some(), Vec::new());
        let mut run = Run { machine, stage: Stage::Entry, is_test, is_shown, tests, results, has_error: false, early: None };
        let started = match (p.inspect, p.entry) {
            _ if is_test => {
                run.start_test(0);
                Ok(())
            }
            (Some(g), _) => run.machine.start_show(g as usize),
            (None, Some(g)) => run.machine.start_io(g as usize),
            _ => panic!("a program without an entry"),
        };
        run.early = started.err().map(|e| *e);
        run
    }

    fn start_test(&mut self, n: usize) {
        self.stage = Stage::Test(n);
        if let Some((_, global)) = self.tests.get(n) {
            self.machine.start(*global as usize);
        }
    }

    /// The result is the text of a value.
    pub fn is_shown(&self) -> bool {
        self.is_shown
    }

    /// The results of the tests that are done.
    pub fn results(&self) -> &[TestLine] {
        &self.results
    }

    /// Runs until the end. `None`: the host has to do the call of `Machine::request` first.
    pub fn go(&mut self) -> Option<Finished> {
        if self.is_test {
            while self.results.len() < self.tests.len() {
                self.go_on_with_test()?;
            }
            return Some(self.end_of_tests());
        }
        let result = match self.early.take().map_or_else(|| self.machine.finish(), Err) {
            Err(Error::Waiting) => return None,
            result => result.map(|()| if self.is_shown { self.machine.text() } else { String::new() }),
        };
        let code = match &result {
            Ok(_) => 0,
            Err(Error::Exit(n)) => *n,
            Err(Error::Failed) => 1,
            Err(_) => 3,
        };
        Some(self.end(result, code))
    }

    fn go_on_with_test(&mut self) -> Option<()> {
        let result = match self.machine.finish() {
            Err(Error::Waiting) => return None,
            result => result,
        };
        let (Stage::Test(n) | Stage::Reason(n)) = self.stage else { unreachable!("a run of tests") };
        let (has_passed, reason) = match (&self.stage, result) {
            (_, Err(e)) => {
                self.has_error = true;
                (false, e.to_string())
            }
            (Stage::Reason(_), Ok(())) => (false, show::safe(&self.machine.text())),
            (_, Ok(())) => match self.machine.test_result() {
                TestResult::Passed => (true, String::new()),
                TestResult::Failed => (false, String::new()),
                TestResult::FailedWithReason => {
                    self.stage = Stage::Reason(n);
                    return Some(());
                }
            },
        };
        self.results.push(TestLine { name: self.tests[n].0.clone(), has_passed, reason });
        self.start_test(n + 1);
        Some(())
    }

    fn end_of_tests(&mut self) -> Finished {
        let count = self.results.len();
        let passed = self.results.iter().filter(|r| r.has_passed).count();
        let line = |r: &TestLine| match r {
            TestLine { name, has_passed: true, .. } => format!("ok   {name}\n"),
            TestLine { name, reason, .. } if reason.is_empty() => format!("FAIL {name}\n"),
            TestLine { name, reason, .. } => format!("FAIL {name}: {reason}\n"),
        };
        let lines: String = self.results.iter().map(line).collect();
        let code = match () {
            () if self.has_error => 3,
            () if passed < count => 1,
            () => 0,
        };
        self.end(Ok(format!("{lines};; tests: {count}, passed: {passed}")), code)
    }

    fn end(&mut self, result: Result<String, Error>, code: i32) -> Finished {
        self.machine.consoles.truncate(1);
        match self.machine.consoles[0].flush() {
            Err(e) if !matches!(result, Err(Error::Write(_))) => Finished { result: Err(Error::Write(e)), code: 3 },
            _ => Finished { result, code },
        }
    }
}

/// Runs a program to its end.
pub fn run(p: &Program, machine: Machine, is_test: bool, host: &mut dyn Host) -> (Finished, Machine) {
    let mut run = Run::new(p, machine, is_test);
    loop {
        if let Some(finished) = run.go() {
            return (finished, run.machine);
        }
        run.machine.call_host(host);
    }
}

/// Runs with everything in memory. The text is what `CaseRunner` of the Scala version compares: `output` and what
/// the program wrote or its value, `error` and the message, or `unsupported` and what is missing.
pub fn capture(p: &Program, mut m: Machine, is_test: bool, input: Vec<u8>, host: &mut dyn Host) -> (String, Machine) {
    m.consoles = vec![Console::captured(input, false)];
    let (finished, mut machine) = run(p, m, is_test, host);
    (captured(finished, is_test || p.inspect.is_some(), &mut machine), machine)
}

fn captured(finished: Finished, has_text: bool, machine: &mut Machine) -> String {
    let captured = machine.consoles[0].captured.take().unwrap();
    let mark = |(text, is_error)| [if is_error { "[stderr] " } else { "" }, text];
    let written: String = captured.parts().flat_map(mark).collect();
    let written = written.strip_suffix('\n').unwrap_or(&written);
    match finished.result.map_err(|e| if matches!(e, Error::Failed) { Error::Exit(1) } else { e }) {
        Ok(s) if has_text => format!("output {s}"),
        Ok(_) => format!("output {written}"),
        Err(Error::Exit(n)) if written.is_empty() => format!("output [exit {n}]"),
        Err(Error::Exit(n)) => format!("output {written}\n[exit {n}]"),
        Err(Error::Unsupported(what)) => format!("unsupported {what}"),
        Err(e) => format!("error {e}"),
    }
}

/// What a program from its sources gave.
#[derive(Default)]
pub struct Report {
    /// The text of `capture`, or `error` and an error found before the run.
    pub text: String,
    pub warnings: Vec<String>,
    pub collections: u64,
    pub marked_words: u64,
}

/// A run with everything in memory, from the sources.
pub struct CapturedRun {
    pub run: Run,
    warnings: Vec<String>,
}

impl CapturedRun {
    /// Checks a program and starts it. `Err`: it is finished already, because of an error or because it is only checked.
    /// `check_gc`: 0, or collect before each `check_gc`th allocation.
    pub fn start(prelude: &Prelude, case: &Case, args: Vec<String>, input: Vec<u8>, check_gc: u32) -> Result<Self, Report> {
        let mut sources = driver::sources();
        let compiled = prelude.load(case, &mut sources).and_then(|loaded| {
            let program = if case.mode == Mode::Check { None } else { Some(prelude.compile(&loaded)?) };
            Ok((loaded, program))
        });
        let (loaded, program) = compiled.map_err(|failed| {
            let warnings = failed.warnings.iter().map(|w| w.render(&sources)).collect();
            Report { text: format!("error {}", failed.error.render(&sources)), warnings, ..Report::default() }
        })?;
        let warnings = loaded.warnings.iter().map(|w| w.render(&sources)).collect();
        let Some(program) = program else {
            return Err(Report { text: format!("output {}", loaded.report()), warnings, ..Report::default() });
        };
        let mut machine = match Machine::new(&program, check_gc > 0) {
            Ok(machine) => machine,
            Err(e) => return Err(Report { text: format!("error {e}"), warnings, ..Report::default() }),
        };
        machine.set_max_memory(1 << 30);
        if check_gc > 0 {
            machine.set_check_interval(check_gc);
        }
        machine.program_args = args;
        machine.consoles = vec![Console::captured(input, false)];
        Ok(CapturedRun { run: Run::new(&program, machine, case.mode == Mode::Test), warnings })
    }

    /// As `Run::go`.
    pub fn go(&mut self) -> Option<Report> {
        let finished = self.run.go()?;
        let text = captured(finished, self.run.is_test || self.run.is_shown, &mut self.run.machine);
        let stats = self.run.machine.heap().stats();
        let warnings = std::mem::take(&mut self.warnings);
        Some(Report { text, warnings, collections: stats.collections, marked_words: stats.marked_words })
    }
}

/// `CapturedRun` until the end.
pub fn capture_sources(prelude: &Prelude, case: &Case, args: Vec<String>, input: Vec<u8>, check_gc: u32, host: &mut dyn Host) -> Report {
    let mut captured = match CapturedRun::start(prelude, case, args, input, check_gc) {
        Ok(captured) => captured,
        Err(report) => return report,
    };
    loop {
        if let Some(report) = captured.go() {
            return report;
        }
        captured.run.machine.call_host(host);
    }
}
