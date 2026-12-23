//! Runs a test of `tests/cases` from its sources and prints the result as `CaseRunner` of the Scala version compares it:
//! `output` and what the program wrote, or `error` and the message. Lines that start with `;; ` in the test say
//! whether it is a run, a check or a test; standard input and the arguments are given here. The warnings go to standard
//! error.
//! usage: rana-case [--check-gc[=N]] FILE|FOLDER [ARGUMENT...]
#![forbid(unsafe_code)]

use rana_cli::modules::WasmModules;
use rana_machine::{cases, driver, nest, run};
use std::io::Read;

fn main() {
    let args: Vec<String> = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let run = std::thread::Builder::new().stack_size(nest::STACK).spawn(move || run_case(&args)).expect("a thread");
    std::process::exit(if run.join().is_ok() { 0 } else { 1 });
}

fn run_case(args: &[String]) {
    let (check_gc, rest) = match args {
        [flag, rest @ ..] if flag == "--check-gc" => (1, rest),
        [flag, rest @ ..] if flag.starts_with("--check-gc=") => (flag[11..].parse().expect("a number"), rest),
        rest => (0, rest),
    };
    let [path, args @ ..] = rest else { panic!("usage: rana-case [--check-gc[=N]] FILE|FOLDER [ARGUMENT...]") };
    let mut sources = driver::sources();
    let text = match cases::read(path, &mut sources) {
        Err(e) => format!("error {}", e.render(&sources)),
        Ok(case) => {
            let mut input = Vec::new();
            std::io::stdin().read_to_end(&mut input).expect("standard input");
            let mut modules = WasmModules::default();
            let answer = run::capture_sources(&rana_prelude::prelude(), &case, args.to_vec(), input, check_gc, &mut modules);
            answer.warnings.iter().for_each(|w| eprintln!("{w}"));
            answer.text
        }
    };
    println!("{text}");
}
