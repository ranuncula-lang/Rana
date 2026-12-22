//! usage: rana-machine PROGRAM N [--check-gc] [--stats] [--gc-factor=F]
//! PROGRAM is A (fib), B (sum of a lazy list), C (dropped cycles), D (deep recursion) or E (a long live list).
#![forbid(unsafe_code)]

use rana_machine::{machine::Machine, programs};
use std::process::exit;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let flag = |name: &str| args.iter().any(|a| a == name);
    let program = match args.first().zip(args.get(1)) {
        Some((name, n)) => name.chars().next().zip(n.parse().ok()).and_then(|(l, n)| programs::by_letter(l, n)),
        None => None,
    };
    let Some(program) = program else {
        eprintln!("usage: rana-machine A|B|C|D|E N [--check-gc] [--stats] [--gc-factor=F]");
        exit(2);
    };
    let start = std::time::Instant::now();
    let mut m = Machine::new(&program, flag("--check-gc"));
    if let Some(f) = args.iter().find_map(|a| a.strip_prefix("--gc-factor=")?.parse().ok()) {
        m.set_gc_factor(f);
    }
    let r = m.run(0);
    let time = start.elapsed();
    match &r {
        Ok(text) => println!("{text}"),
        Err(e) => eprintln!("runtime error: {e}"),
    }
    if flag("--stats") {
        let s = m.heap().stats();
        eprintln!(
            "run {:.1} ms, gc {:.1} ms ({:.1}%), {} collections, {} words marked, heap {} KiB, stack {} frames",
            time.as_secs_f64() * 1e3,
            s.nanos as f64 / 1e6,
            s.nanos as f64 / time.as_nanos() as f64 * 100.0,
            s.collections,
            s.marked_words,
            m.heap().size() / 128,
            m.max_stack()
        );
    }
    exit(r.is_err() as i32);
}
