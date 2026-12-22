//! Checks trees that `rana.DumpCheck` of the Scala version wrote.
//! usage: rana-check OUTDIR PRELUDE.rct [PROGRAM.rct...]     writes what is found to OUTDIR/NAME.txt
//!        rana-check --time N PRELUDE.rct                    the time to check the prelude, N times
#![forbid(unsafe_code)]

use rana_machine::check::{read, Checker};
use std::path::Path;
use std::process::exit;
use std::time::Instant;

const USAGE: &str = "usage: rana-check OUTDIR PRELUDE.rct [PROGRAM.rct...]
       rana-check --time N PRELUDE.rct";

/// Trees are walked recursively. The Scala version runs with a stack of this size too.
const STACK: usize = 1 << 30;

fn stop(msg: &str) -> ! {
    eprintln!("{msg}");
    exit(2)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let run = std::thread::Builder::new().stack_size(STACK).spawn(move || match &args[..] {
        [flag, n, prelude] if flag == "--time" => time(n.parse().unwrap_or_else(|_| stop(USAGE)), prelude),
        [out, prelude, programs @ ..] if !out.starts_with("--") => check(Path::new(out), prelude, programs),
        _ => stop(USAGE),
    });
    if run.expect("a thread").join().is_err() {
        exit(1);
    }
}

fn read_tree(path: &str, first_source: usize) -> rana_machine::check::tree::Tree {
    let bytes = std::fs::read(path).unwrap_or_else(|e| stop(&format!("{path}: {e}")));
    read::read(&bytes, first_source).unwrap_or_else(|e| stop(&format!("{path}: {e}")))
}

fn time(n: usize, prelude: &str) {
    for _ in 0..n {
        let tree = read_tree(prelude, 0);
        let mut checker = Checker::new();
        let start = Instant::now();
        checker.check_prelude(tree).expect("a prelude without errors");
        let ms = start.elapsed().as_secs_f64() * 1000.0;
        println!("{ms:.2}");
    }
}

fn check(out: &Path, prelude: &str, programs: &[String]) {
    let write = |path: &str, text: String| {
        let name = Path::new(path).with_extension("txt");
        let path = out.join(name.file_name().unwrap_or_else(|| stop(USAGE)));
        std::fs::write(&path, text).unwrap_or_else(|e| stop(&format!("{}: {e}", path.display())));
    };
    std::fs::create_dir_all(out).unwrap_or_else(|e| stop(&format!("{}: {e}", out.display())));
    let mut checker = Checker::new();
    let checked = checker.check_prelude(read_tree(prelude, 0));
    if let Err(e) = checked {
        write(prelude, checker.error_text(&e));
        stop(&format!("the prelude has the error {}", e.code));
    }
    write(prelude, checker.result_text(0, None));
    let slots = checker.slots.order.len();
    for program in programs {
        let mut c = checker.clone();
        let tree = read_tree(program, c.sources.len());
        let text = match c.check_program(tree) {
            Ok(outcome) => c.result_text(slots, Some(&outcome)),
            Err(e) => c.error_text(&e),
        };
        write(program, text);
    }
}
