//! The command `rana`, as in the Scala version (`Main.scala`), without what this prototype leaves out.
//! Exit codes: 2 for errors before the program runs, 3 for runtime errors, n for `Io.exit n`.
//! With the environment variable RANA_PHASES, the time of each phase goes to standard error.
#![forbid(unsafe_code)]

use rana_machine::cases::Case;
use rana_machine::diag::Error;
use rana_machine::driver::{self, Failed, Mode};
use rana_machine::machine::Machine;
use rana_machine::project::{self, VERSION};
use rana_machine::source::Sources;
use rana_machine::{nest, run};
use std::process::exit;
use std::time::Instant;

const USAGE: &str = "usage: rana [run|check|test] [FILE | DIR] [ARG...]
       rana [run|check|test] -- ARG...
       rana --version";

/// What the Scala version has and this one does not.
const LEFT_OUT: [&str; 6] = ["fmt", "repl", "doc", "lsp", "serve", "bundle"];

/// Prints the time since the last phase, if RANA_PHASES is set.
struct Phases {
    last: Instant,
    shown: bool,
}

impl Phases {
    fn end(&mut self, name: &str) {
        if self.shown {
            eprintln!("rana: {name} {:.2} ms", self.last.elapsed().as_secs_f64() * 1e3);
        }
        self.last = Instant::now();
    }
}

fn main() {
    let phases = Phases { last: Instant::now(), shown: std::env::var_os("RANA_PHASES").is_some() };
    let args = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let run = std::thread::Builder::new().stack_size(nest::STACK).spawn(move || command(args, phases));
    exit(run.expect("a thread").join().unwrap_or(3));
}

fn refuse(code: &str, msg: &str) -> i32 {
    eprintln!("error [{code}]: {msg}");
    2
}

fn command(mut args: Vec<String>, mut phases: Phases) -> i32 {
    let mode = match args.first().map(String::as_str) {
        Some("--version") if args.len() == 1 => {
            let language = VERSION.rsplit_once('.').map_or(VERSION, |(short, _)| short);
            println!("rana {VERSION} (Ranuncula {language} Beta)");
            return 0;
        }
        Some(name) if LEFT_OUT.contains(&name) => return refuse("E0801", &format!("`rana {name}` is not in this prototype")),
        Some("run") => Some(Mode::Run),
        Some("check") => Some(Mode::Check),
        Some("test") => Some(Mode::Test),
        _ => None,
    };
    if mode.is_some() {
        args.remove(0);
    }
    let target = match args.first().map(String::as_str) {
        Some("-h" | "--help") => {
            println!("{USAGE}");
            return 0;
        }
        Some("--") => {
            args.remove(0);
            None
        }
        Some(option) if option.starts_with('-') && option != "-" => {
            let code = refuse("E0801", &format!("unknown option: {option}"));
            eprintln!("{USAGE}");
            return code;
        }
        Some(_) => Some(args.remove(0)),
        None => None,
    };
    let mut sources = driver::sources();
    let case = match read(target.as_deref(), &mut sources) {
        Ok((texts, base)) => Case { texts, base, mode: mode.unwrap_or(Mode::Run) },
        Err(code) => return code,
    };
    phases.end("reading the files");
    let prelude = rana_prelude::prelude();
    phases.end("reading the prelude");
    match execute(&prelude, &case, args, &mut sources, &mut phases) {
        Ok(code) => code,
        Err(Failed { error, warnings }) => {
            warnings.iter().for_each(|w| eprintln!("{}", w.render(&sources)));
            eprintln!("{}", error.render(&sources));
            2
        }
    }
}

type Texts = Vec<(String, String)>;

/// The sources of a file or a folder with their names, and the folder where the paths in them start.
fn read(target: Option<&str>, sources: &mut Sources) -> Result<(Texts, String), i32> {
    let target = target.unwrap_or(".");
    let is_folder = std::path::Path::new(target).is_dir();
    if let Some(warning) = project::old_extension(target, is_folder) {
        eprintln!("{warning}");
    }
    let files = if is_folder { project::files_in(target, ".rana") } else { vec![target.to_string()] };
    let mut texts = Vec::new();
    for file in files {
        let bytes = std::fs::read(&file).map_err(|e| {
            let reason = match e.kind() {
                std::io::ErrorKind::NotFound => "No such file or directory".to_string(),
                std::io::ErrorKind::PermissionDenied => "Permission denied".to_string(),
                _ => e.to_string(),
            };
            refuse("E0803", &format!("cannot read the file: {file}: {reason}"))
        })?;
        let text = project::decode(&file, &bytes, sources).map_err(|e| {
            eprintln!("{}", e.render(sources));
            2
        })?;
        texts.push((file, text));
    }
    if texts.is_empty() {
        let code = refuse("E0804", "no .rana files to load");
        eprintln!("{USAGE}");
        return Err(code);
    }
    let folder = std::path::Path::new(target).parent().and_then(|p| p.to_str()).filter(|p| !p.is_empty());
    let base = if is_folder { target } else { folder.unwrap_or(".") };
    Ok((texts, base.to_string()))
}

fn execute(
    prelude: &driver::Prelude,
    case: &Case,
    args: Vec<String>,
    sources: &mut Sources,
    phases: &mut Phases,
) -> Result<i32, Failed> {
    let loaded = prelude.load_with(case, sources, || phases.end("parsing"))?;
    phases.end("checking");
    let show_warnings = |sources: &Sources| loaded.warnings.iter().for_each(|w| eprintln!("{}", w.render(sources)));
    if case.mode == Mode::Check {
        show_warnings(sources);
        println!("{}", loaded.report());
        return Ok(0);
    }
    let program = prelude.compile(&loaded).map_err(|error: Error| Failed { error, warnings: loaded.warnings.clone() })?;
    phases.end("compiling");
    let mut machine = Machine::new(&program, false);
    machine.program_args = args;
    let is_test = case.mode == Mode::Test;
    let run::Outcome { result, code, .. } = run::run(&program, machine, is_test);
    phases.end("running");
    match result {
        Ok(text) => {
            show_warnings(sources);
            if is_test || program.inspect.is_some() {
                println!("{text}");
            }
        }
        Err(rana_machine::machine::Error::Exit(_)) => (),
        Err(e) => eprintln!("{e}"),
    }
    Ok(code)
}
