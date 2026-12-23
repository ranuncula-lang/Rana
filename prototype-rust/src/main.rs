//! usage: rana-machine FILE.rir [ARGUMENT...]     run a program that `rana.DumpCode` wrote
//!        rana-machine PROGRAM N                  run a program built in `programs.rs`: A (fib), B (sum of a lazy
//!                                                list), C (dropped cycles), D (deep recursion), E (a long live list)
//! options, before the rest: --check-gc[=N] (collect before every allocation, or each Nth)  --stats  --gc-factor=F  --test  --capture (print the outcome as text)
#![forbid(unsafe_code)]

use rana_machine::{external::NoModules, load, machine::Error, machine::Machine, programs, run};
use std::process::exit;

const USAGE: &str = "usage: rana-machine [--check-gc[=N]] [--stats] [--gc-factor=F] [--test] [--capture] FILE.rir [ARGUMENT...]
       rana-machine [--check-gc[=N]] [--stats] [--gc-factor=F] A|B|C|D|E N";

fn stop(msg: &str) -> ! {
    eprintln!("{msg}");
    exit(2)
}

fn main() {
    let args: Vec<String> = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let (options, rest) = args.split_at(args.iter().take_while(|a| a.starts_with("--")).count());
    let flag = |name: &str| options.iter().any(|a| a == name);
    let Some(what) = rest.first() else { stop(USAGE) };

    let start = std::time::Instant::now();
    let built = what.chars().next().filter(|_| what.len() == 1).map(|letter| {
        let n = rest.get(1).and_then(|n| n.parse().ok());
        n.and_then(|n| programs::by_letter(letter, n)).unwrap_or_else(|| stop(USAGE))
    });
    let hand = built.is_some();
    let program = built.unwrap_or_else(|| {
        let bytes = std::fs::read(what).unwrap_or_else(|e| stop(&format!("{what}: {e}")));
        load::load(&bytes).unwrap_or_else(|e| stop(&format!("{what}: {e}")))
    });
    let every: Option<u32> = options.iter().find_map(|a| a.strip_prefix("--check-gc=")?.parse().ok());
    let mut m = Machine::new(&program, flag("--check-gc") || every.is_some()).unwrap_or_else(|e| stop(&e.to_string()));
    if let Some(n) = every {
        m.set_check_interval(n.max(1));
    }
    if let Some(f) = options.iter().find_map(|a| a.strip_prefix("--gc-factor=")?.parse().ok()) {
        m.set_gc_factor(f);
    }
    m.program_args = rest[1..].to_vec();
    let ready = start.elapsed();

    let (code, m) = if hand {
        let r = m.run(0);
        match &r {
            Ok(text) => println!("{text}"),
            Err(e) => eprintln!("{e}"),
        }
        (if r.is_ok() { 0 } else { 3 }, m)
    } else if flag("--capture") {
        let mut input = Vec::new();
        let _ = std::io::Read::read_to_end(&mut std::io::stdin(), &mut input);
        let (text, m) = run::capture(&program, m, flag("--test"), input, &mut NoModules);
        println!("{text}");
        (0, m)
    } else {
        let (finished, m) = run::run(&program, m, flag("--test"), &mut NoModules);
        match &finished.result {
            Ok(text) if text.is_empty() => (),
            Ok(text) => println!("{text}"),
            Err(Error::Exit(_) | Error::Failed) => (),
            Err(e) => eprintln!("{e}"),
        }
        (finished.code, m)
    };
    if flag("--stats") {
        let time = start.elapsed();
        let s = m.heap().stats();
        eprintln!(
            "load {:.1} ms, run {:.1} ms, gc {:.1} ms ({:.1}%), {} collections, {} words marked, heap {} KiB, stack {} frames",
            ready.as_secs_f64() * 1e3,
            (time - ready).as_secs_f64() * 1e3,
            s.nanos as f64 / 1e6,
            s.nanos as f64 / time.as_nanos() as f64 * 100.0,
            s.collections,
            s.marked_words,
            m.heap().size() / 128,
            m.max_stack()
        );
    }
    exit(code);
}
