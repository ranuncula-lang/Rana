//! The command `rana`, as in the Scala version (`Main.scala`), without what this prototype leaves out.
//! Exit codes: 2 for errors before the program runs, 3 for runtime errors, n for `Io.exit n`.
//! With the environment variable RANA_PHASES, the time of each phase goes to standard error.
#![forbid(unsafe_code)]

mod files;
mod lsp;
mod memory;
mod output;
mod repl;
mod tools;

use output::{eprintln, print, println};
use rana_machine::cases::Case;
use rana_machine::console::WriteError;
use rana_machine::diag::{safe, Error, Warning};
use rana_machine::driver::{self, Failed, Loaded, Mode, Prelude};
use rana_machine::machine::{self, Machine};
use rana_machine::project::VERSION;
use rana_machine::repl::{read_tests, Input, Session};
use rana_machine::source::Sources;
use rana_cli::modules::WasmModules;
use rana_machine::{nest, run};
use std::process::exit;
use std::time::Instant;

const USAGE: &str = "usage: rana [run|check|test] [--max-memory SIZE] [FILE [ARG...] | -e SOURCE [ARG...] | -- ARG...]
       rana repl
       rana lsp
       rana fmt [--check] [FILE...]
       rana doc [--prelude] [--with-private] [FILE...]
       rana --version";

/// What the Scala version has and this one does not.
const LEFT_OUT: [&str; 2] = ["serve", "bundle"];

/// The command ends with this exit code. The messages are written already.
pub struct Stop(i32);

type Done = Result<i32, Stop>;

impl Stop {
    fn error(e: &Error, sources: &Sources) -> Stop {
        eprintln(&e.render(sources));
        Stop(2)
    }

    fn failed(Failed { error, warnings, .. }: &Failed, sources: &Sources) -> Stop {
        show_warnings(warnings, sources);
        Stop::error(error, sources)
    }
}

/// An error of the command line.
fn refuse(code: &str, msg: &str, usage: Option<&str>) -> Stop {
    eprintln(&format!("error [{code}]: {}", safe(msg, false)));
    usage.into_iter().for_each(eprintln);
    Stop(2)
}

fn show_warnings(warnings: &[Warning], sources: &Sources) {
    warnings.iter().for_each(|w| eprintln(&w.render(sources)));
}

/// Prints the time since the last phase, if RANA_PHASES is set.
struct Phases {
    last: Instant,
    shown: bool,
}

impl Phases {
    fn end(&mut self, name: &str) {
        if self.shown {
            eprintln(&format!("rana: {name} {:.2} ms", self.last.elapsed().as_secs_f64() * 1e3));
        }
        self.last = Instant::now();
    }
}

fn main() {
    let phases = Phases { last: Instant::now(), shown: std::env::var_os("RANA_PHASES").is_some() };
    let args = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let command = move || command(args, phases).unwrap_or_else(|Stop(code)| code);
    let run = std::thread::Builder::new().stack_size(nest::STACK).spawn(command);
    let Ok(run) = run else {
        // the system does not even have the memory for the stack of the thread
        eprintln("runtime error [R0001]: out of memory");
        exit(3);
    };
    exit(run.join().unwrap_or(3));
}

/// The version of the language.
fn language() -> String {
    format!("Ranuncula {} Beta", VERSION.rsplit_once('.').map_or(VERSION, |(short, _)| short))
}

fn command(mut args: Vec<String>, phases: Phases) -> Done {
    let mode = match args.first().map(String::as_str) {
        Some("--version") if args.len() == 1 => {
            println(&format!("rana {VERSION} ({})", language()));
            return Ok(0);
        }
        Some("lsp") => return lsp::serve(&args[1..]),
        Some("repl") => return repl::repl(memory::default()?),
        Some("fmt") => return tools::format(args.split_off(1)),
        Some("doc") => return tools::document(args.split_off(1)),
        Some(name) if LEFT_OUT.contains(&name) => {
            return Err(refuse("E0801", &format!("`rana {name}` is not in this prototype"), None))
        }
        Some("run") => Some(Mode::Run),
        Some("check") => Some(Mode::Check),
        Some("test") => Some(Mode::Test),
        _ => None,
    };
    if mode.is_some() {
        args.remove(0);
    }
    let mode = mode.unwrap_or(Mode::Run);
    let mut max_memory = None;
    while args.len() >= 2 && args[0] == "--max-memory" {
        max_memory = Some(memory::from_option(&args[1])?);
        args.drain(..2);
    }
    let first = args.first().map(String::as_str);
    if let Some("-h" | "--help") = first {
        println(USAGE);
        return Ok(0);
    }
    let is_input = first == Some("-e") && args.len() >= 2;
    let max_memory = match max_memory {
        Some(size) => size,
        // the variable is only checked where the limit is used
        None if mode == Mode::Check && !is_input => usize::MAX,
        None => memory::default()?,
    };
    if is_input {
        let input = args.remove(1);
        args.remove(0);
        return run_input(&input, mode, Run { args, max_memory, phases });
    }
    let target = match first {
        Some("--") => {
            args.remove(0);
            None
        }
        Some(option) if option.starts_with('-') && option != "-" => {
            return Err(refuse("E0801", &format!("unknown option: {option}"), Some(USAGE)));
        }
        Some(_) => Some(args.remove(0)),
        None => None,
    };
    run_program(target.as_deref(), mode, Run { args, max_memory, phases })
}

/// How a program is run.
struct Run {
    args: Vec<String>,
    max_memory: usize,
    phases: Phases,
}

fn run_program(target: Option<&str>, mode: Mode, mut run: Run) -> Done {
    let mut sources = driver::sources();
    let (texts, base) = files::read_program(target, &mut sources)?;
    run.phases.end("reading the files");
    let prelude = rana_prelude::prelude();
    run.phases.end("reading the prelude");
    let loaded = prelude.load_with(&Case::new(texts, &base, mode), &mut sources, || run.phases.end("parsing"));
    let loaded = loaded.map_err(|f| Stop::failed(&f, &sources))?;
    run.phases.end("checking");
    if mode == Mode::Check {
        show_warnings(&loaded.warnings, &sources);
        println(&loaded.report());
        return Ok(0);
    }
    run.execute(&prelude, loaded, mode, &sources)
}

/// `-e SOURCE`
fn run_input(input: &str, mode: Mode, run: Run) -> Done {
    let mut sources = driver::sources();
    let prelude = rana_prelude::prelude();
    if mode == Mode::Test {
        let (loaded, warnings) = read_tests(&prelude, input, &mut sources).map_err(|f| Stop::failed(&f, &sources))?;
        show_warnings(&warnings, &sources);
        return run.execute(&prelude, loaded, Mode::Test, &sources);
    }
    match Session::new(&prelude).read(input, &mut sources).map_err(|f| Stop::failed(&f, &sources))? {
        Input::Answer { text, warnings } => {
            show_warnings(&warnings, &sources);
            print(&text);
            Ok(0)
        }
        Input::Quit => Ok(0),
        Input::Run(loaded) => run.execute(&prelude, *loaded, Mode::Run, &sources),
    }
}

impl Run {
    /// Runs the entry or the tests of a checked program.
    fn execute(mut self, prelude: &Prelude, loaded: Loaded, mode: Mode, sources: &Sources) -> Done {
        let program = prelude.compile(&loaded).map_err(|e| {
            show_warnings(&loaded.warnings, sources);
            Stop::error(&e, sources)
        })?;
        self.phases.end("compiling");
        let mut machine = Machine::new(&program, false).map_err(|e| {
            eprintln(&e.to_string());
            Stop(3)
        })?;
        machine.program_args = self.args;
        machine.set_max_memory(self.max_memory);
        let is_test = mode == Mode::Test;
        let (run::Finished { result, code }, _) = run::run(&program, machine, is_test, &mut WasmModules::default());
        self.phases.end("running");
        match result {
            Ok(text) => {
                show_warnings(&loaded.warnings, sources);
                if is_test || program.inspect.is_some() {
                    println(&text);
                }
            }
            Err(machine::Error::Exit(_) | machine::Error::Failed | machine::Error::Write(WriteError::BrokenPipe)) => (),
            Err(e) => eprintln(&e.to_string()),
        }
        Ok(code)
    }
}
