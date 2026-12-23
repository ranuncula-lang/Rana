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
    Case::new(vec![("t.rana".into(), text)], "", driver::Mode::Run)
}

#[test]
fn deep_programs_are_accepted_or_refused() {
    let work = || {
        let prelude = Prelude::new().unwrap();
        for (form, shape) in FORMS.iter().enumerate() {
            // the limit of a browser, and that of this program
            for limit in [2_100, nest::LIMIT] {
                nest::set_limit(limit);
                assert_eq!(check(&prelude, &nested(form, shape.4)), "ok", "{shape:?}");
                assert!(check(&prelude, &nested(form, 50_000)).contains("[E0601]"), "{shape:?}");
            }
        }
    };
    std::thread::Builder::new().stack_size(nest::STACK).spawn(work).unwrap().join().unwrap();
}

/// A `case` in the last arm of a `case`, many times. The last arm has two places in the code: after a pattern that does
/// not match, and after a guard that is false.
#[test]
fn nested_cases_do_not_multiply_the_code() {
    let arms = [
        "(case x | 2 if = x 2 -> 1 | _ -> ",
        "(case [x] | [1 y] -> 0 | [2] -> 0 | [y] if = y 3 -> 2 | _ -> ",
        "(case x | 1 if = x 2 -> 0 | 3 -> 0 | _ -> ",
        "(case < x 0 | True -> 0 | False -> ",
        "(\\y. case y | 2 if = x 2 -> 1 | _ -> ",
    ];
    let nodes = move |arm: &str, depth: usize| {
        let end = if arm.contains("\\y") { ") x" } else { ")" };
        let body = format!("{}x{}", arm.repeat(depth), end.repeat(depth));
        let text = format!("project {{ entry: Main.main, }},\nf: \\x. {body},\nmain: f 1,\n");
        let case = Case::new(vec![("t.rana".into(), text)], "", driver::Mode::Run);
        let prelude = Prelude::new().unwrap();
        let loaded = prelude.load(&case, &mut driver::sources()).unwrap_or_else(|e| panic!("{:?}", e.error));
        prelude.compile(&loaded).unwrap_or_else(|e| panic!("{:?}", e)).nodes.len()
    };
    let work = move || {
        for arm in arms {
            let [none, some, many] = [0, 20, 100].map(|depth| nodes(arm, depth));
            assert!(many - none <= 6 * (some - none), "{arm}: {none} {some} {many}");
        }
    };
    std::thread::Builder::new().stack_size(nest::STACK).spawn(work).unwrap().join().unwrap();
}
