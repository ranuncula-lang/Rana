//! Programs that the Scala version compiled (`programs/*.rir`, from `rana.DumpCode --used`): reading the files,
//! effects and built-ins. `programs/*.out` is what the released Rana prints.

use rana_machine::{code::*, external::NoModules, load::load, machine::Machine, run::capture};

/// The outcome, which must be the same in the checking mode of the garbage collector (with a collection before
/// each `every`th allocation).
fn outcome(p: &Program, every: u32) -> String {
    let run = |m| capture(p, m, false, Vec::new(), &mut NoModules);
    let (text, _) = run(Machine::new(p, false).unwrap());
    let mut m = Machine::new(p, true).unwrap();
    m.set_check_interval(every);
    let (checked, m) = run(m);
    assert_eq!(text, checked);
    assert!(m.heap().stats().collections > 0);
    text
}

#[test]
fn programs_print_what_the_released_rana_prints() {
    let effects = load(include_bytes!("../programs/effects.rir")).unwrap();
    assert_eq!(outcome(&effects, 1) + "\n", format!("output {}", include_str!("../programs/effects.out")));
    let library = load(include_bytes!("../programs/library.rir")).unwrap();
    assert_eq!(outcome(&library, 1) + "\n", format!("output {}", include_str!("../programs/library.out")));
    let resume = load(include_bytes!("../programs/resume100k.rir")).unwrap();
    assert_eq!(outcome(&resume, 9973), "output 100000");
    let fib = load(include_bytes!("../programs/fib32.rir")).unwrap();
    assert_eq!(capture(&fib, Machine::new(&fib, false).unwrap(), false, Vec::new(), &mut NoModules).0, "output 2178309");
}

#[test]
fn files_of_another_format_or_damaged_files_are_refused() {
    let file = include_bytes!("../programs/effects.rir").to_vec();
    assert_eq!(load(b"no").unwrap_err(), load(b"").unwrap_err());
    let mut other = file.clone();
    assert_eq!(other[4], 1, "the format follows RIR\\n");
    other[4] = 2;
    assert_eq!(load(&other).unwrap_err(), "the file has the format 2, and this program reads the format 1");
    for n in 0..file.len() {
        assert!(load(&file[..n]).is_err(), "the first {n} bytes");
    }
    // a changed byte is refused or gives another program, but never stops the loader
    for i in 5..file.len() {
        for x in [0, 1, 0x7f, 0x80, 0xff] {
            let mut damaged = file.clone();
            damaged[i] = x;
            let _ = load(&damaged);
        }
    }
}
