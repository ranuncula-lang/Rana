//! The limit of the nesting (`src/nest.rs`): a program at the limit is refused with E0601, whatever part reaches it.

use rana_machine::cases::{self, Case};
use rana_machine::driver::{self, Prelude};
use rana_machine::nest;
use std::path::Path;

/// `ok`, or the error of the checks and of the compilation.
fn check(prelude: &Prelude, case: &Case) -> String {
    let mut sources = driver::sources();
    let compiled = match prelude.load(case, &mut sources) {
        Err(failed) => Err(failed.error),
        Ok(loaded) => prelude.compile(&loaded).map(|_| ()),
    };
    compiled.map_or_else(|e| e.render(&sources), |()| "ok".into())
}

/// Each program, checked with low limits, so that every walk is the one that reaches the limit in some of them.
#[test]
fn low_limits_give_the_error_or_the_same_answer() {
    let cases = Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/cases");
    let mut paths: Vec<_> = std::fs::read_dir(cases).unwrap().map(|entry| entry.unwrap().path()).collect();
    paths.sort();
    let threads: Vec<_> = (0..4)
        .map(|part| {
            let paths: Vec<_> = paths.iter().skip(part).step_by(4).cloned().collect();
            let work = move || {
                let prelude = Prelude::new().unwrap();
                let wrong: Vec<_> = paths.iter().flat_map(|path| wrong_answers(&prelude, path)).collect();
                assert!(wrong.is_empty(), "{} wrong:\n{}", wrong.len(), wrong.join("\n"));
            };
            std::thread::Builder::new().stack_size(nest::STACK).spawn(work).unwrap()
        })
        .collect();
    threads.into_iter().for_each(|t| t.join().unwrap());
}

fn wrong_answers(prelude: &Prelude, path: &Path) -> Vec<String> {
    let path = path.to_str().unwrap();
    let Ok(case) = cases::read(path, &mut driver::sources()) else { return Vec::new() };
    let expected = check(prelude, &case);
    let mut wrong = Vec::new();
    for limit in (2..40).chain((40..160).step_by(9)) {
        nest::set_limit(limit);
        let found = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| check(prelude, &case)));
        nest::set_limit(nest::LIMIT);
        match found {
            // the note of an error is left out if its own check reaches the limit
            Ok(found) if expected.starts_with(&found) || found.contains("[E0601]") => (),
            Ok(found) => wrong.push(format!("{path} at {limit}: {found}")),
            Err(_) => wrong.push(format!("{path} at {limit}: a panic")),
        }
    }
    wrong
}

/// Forms of nesting: what opens and closes a level, what is inside, and a depth that the Scala version accepts.
const FORMS: [(&str, &str, &str, &str, usize); 12] = [
    ("main: ", "(", "1", ")", 1000),
    ("main: 1, x: ", "[", "1", "]", 1000),
    ("main: ", "(+ 1 ", "1", ")", 1000),
    ("main: ", "{ a: ", "1", ", a, }", 1000),
    ("main: ", "\"\\(", "\"a\"", ")\"", 1000),
    ("main: 1, f: ", "\\a. ", "a", "", 300),
    ("main: ", "(\\y. ", "1", ") 1", 500),
    ("main: ", "(case 1 | 1 -> ", "1", " | _ -> 0)", 300),
    ("main: 1, f: \\x. case x | ", "[", "a", "] ", 300),
    ("main: 1, f: \\x. 1, f: ", "(List ", "Num", ")", 1000),
    ("main: 1, type T: | T (", "Num -> ", "Num", "", 1000),
    ("main: 1", " |> + 1", "", "", 1000),
];

fn nested(form: usize, depth: usize) -> Case {
    let (start, open, inside, close, _) = FORMS[form];
    let end = match form {
        8 => "-> 1 | _ -> 0",
        9 => " -> Num",
        10 => ")",
        _ => "",
    };
    let body = format!("{start}{}{inside}{}{end}", open.repeat(depth), close.repeat(depth));
    let text = format!("project {{ entry: Main.main, }},\n{body},\n");
    Case { texts: vec![("t.rana".into(), text)], base: String::new(), mode: driver::Mode::Run }
}

#[test]
fn deep_programs_are_accepted_or_refused() {
    let work = || {
        let prelude = Prelude::new().unwrap();
        for form in 0..FORMS.len() {
            let accepted = FORMS[form].4;
            // the limit of a browser, and that of this program
            for limit in [2_100, nest::LIMIT] {
                nest::set_limit(limit);
                assert_eq!(check(&prelude, &nested(form, accepted)), "ok", "{:?}", FORMS[form]);
                assert!(check(&prelude, &nested(form, 50_000)).contains("[E0601]"), "{:?}", FORMS[form]);
            }
        }
    };
    std::thread::Builder::new().stack_size(nest::STACK).spawn(work).unwrap().join().unwrap();
}

/// The optimizer copies the last arm at every level, so the code doubles.
#[test]
fn code_that_grows_exponentially_is_refused() {
    let case = |depth: usize| {
        let body = format!("{}1{}", "(case 1 | 2 if = 1 2 -> 1 | _ -> ".repeat(depth), ")".repeat(depth));
        let text = format!("project {{ entry: Main.main, }},\nmain: {body},\n");
        Case { texts: vec![("t.rana".into(), text)], base: String::new(), mode: driver::Mode::Run }
    };
    let work = move || {
        let prelude = Prelude::new().unwrap();
        assert_eq!(check(&prelude, &case(10)), "ok");
        assert!(check(&prelude, &case(200)).contains("[E0601]"));
    };
    std::thread::Builder::new().stack_size(nest::STACK).spawn(work).unwrap().join().unwrap();
}
