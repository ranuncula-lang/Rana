//! `rana repl`: reads inputs from standard input until its end or `:quit`.

use crate::output::{eprintln, print, println};
use crate::{show_warnings, Done, Stop};
use rana_cli::modules::WasmModules;
use rana_machine::console::WriteError;
use rana_machine::driver::{self, Loaded, Prelude};
use rana_machine::machine::{Error, Machine};
use rana_machine::project::{language, VERSION};
use rana_machine::repl::{is_open, Input, Session};
use rana_machine::run;
use rana_machine::source::Sources;
use std::io::BufRead;

pub fn repl(max_memory: usize) -> Done {
    println(&format!(";; Rana {VERSION} ({}) REPL. :help for help, :quit to exit", language()));
    let prelude = rana_prelude::prelude();
    let mut repl = Repl { prelude: &prelude, session: Session::new(&prelude), sources: driver::sources(), max_memory };
    // the lines of an input whose brackets are still open
    let mut lines = String::new();
    loop {
        print(if lines.is_empty() { "rana> " } else { "....> " });
        let Some(line) = read_line() else {
            repl.answer(&lines)?;
            return Ok(0);
        };
        if !lines.is_empty() {
            lines.push('\n');
        }
        lines.push_str(&line);
        if is_open(&lines) {
            continue;
        }
        if !repl.answer(&std::mem::take(&mut lines))? {
            return Ok(0);
        }
    }
}

/// `None` at the end of the input.
fn read_line() -> Option<String> {
    let mut line = Vec::new();
    // the lock is only for this line, as the program of an input can read standard input too
    let read = std::io::stdin().lock().read_until(b'\n', &mut line);
    if line.is_empty() || read.is_err() {
        return None;
    }
    let line = line.strip_suffix(b"\n").unwrap_or(&line);
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    Some(String::from_utf8_lossy(line).into_owned())
}

struct Repl<'a> {
    prelude: &'a Prelude,
    session: Session<'a>,
    sources: Sources,
    max_memory: usize,
}

impl Repl<'_> {
    /// Does what an input asks for. `false` for `:quit`.
    fn answer(&mut self, input: &str) -> Result<bool, Stop> {
        match self.session.read(input, &mut self.sources) {
            Ok(Input::Quit) => return Ok(false),
            Ok(Input::Answer { text, warnings }) => {
                show_warnings(&warnings, &self.sources);
                print(&text);
            }
            Ok(Input::Run(loaded)) => self.run(&loaded)?,
            // the session goes on
            Err(failed) => {
                let Stop(_) = Stop::failed(&failed, &self.sources);
            }
        }
        Ok(true)
    }

    /// Evaluates an expression. `Err` only if nobody reads the output.
    fn run(&self, loaded: &Loaded) -> Result<(), Stop> {
        let program = match self.prelude.compile(loaded) {
            Ok(program) => program,
            Err(e) => {
                let Stop(_) = Stop::error(&e, &self.sources);
                return Ok(());
            }
        };
        let result = Machine::new(&program, false).and_then(|mut machine| {
            machine.set_max_memory(self.max_memory);
            run::run(&program, machine, false, &mut WasmModules::default()).0.result
        });
        match result {
            Err(Error::Write(WriteError::BrokenPipe)) => return Err(Stop(3)),
            Err(Error::Failed) => return Ok(()),
            Err(Error::Exit(n)) => println(&format!("[exit {n}]")),
            Err(e) => {
                eprintln(&e.to_string());
                return Ok(());
            }
            Ok(text) if program.inspect.is_some() => println(&text),
            Ok(_) => (),
        }
        show_warnings(&loaded.warnings, &self.sources);
        Ok(())
    }
}
