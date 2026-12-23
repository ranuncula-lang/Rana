//! `rana fmt`, `rana doc` and `rana -e`. The expected texts are those of the Scala version.

use rana_machine::cases::Case;
use rana_machine::driver::{self, Mode, Prelude};
use rana_machine::external::NoModules;
use rana_machine::machine::Machine;
use rana_machine::repl::{Input, Session};
use rana_machine::{doc, fmt, run};
use std::path::Path;

#[test]
fn formats_the_examples() {
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/fmt");
    for name in ["basic", "crlf", "lambda", "layout", "rows", "single"] {
        let read = |ext| std::fs::read_to_string(folder.join(name).with_extension(ext)).unwrap();
        let expected = read("expected");
        assert_eq!(fmt::format(&read("rana")), expected, "{name}");
        assert_eq!(fmt::format(&expected), expected, "{name} again");
    }
}

#[test]
fn documents_a_program() {
    let text = ";;; A shape.\n;;; Two lines.\ntype Shape: | Dot | Box Num,\n\n;;; The size.\nsize: Shape -> Num,\n\
                size: \\s. case s | Dot -> 0 | Box n -> n,\n_hidden: 1,\n";
    let case = Case::new(vec![("a.rana".into(), text.into())], ".", Mode::Check);
    let doc = doc::of_program(&Prelude::new().unwrap(), &case, false, &mut driver::sources()).ok().unwrap();
    let expected = "# a.rana\n\n## Namespace `Main`\n\n### `Shape`\n\n```\nMain.Shape: Type\nMain.Dot: Main.Shape\n\
                    Main.Box: Num -> Main.Shape\n```\n\nA shape.\nTwo lines.\n\n### `size`\n\n```\n\
                    Main.size: Main.Shape -> Num\n```\n\nThe size.\n";
    assert_eq!(doc, expected);
}

#[test]
fn comments_of_the_prelude_are_found_by_full_name() {
    let comments = doc::prelude_comments();
    let expected = "Handles `Random` with the sequence decided by the seed: the same seed gives the same numbers.";
    assert_eq!(comments["Random.with-seed"], [expected]);
}

/// What `rana -e` shows for an input.
fn answer(prelude: &Prelude, input: &str) -> String {
    let mut sources = driver::sources();
    match Session::new(prelude).read(input, &mut sources) {
        Ok(Input::Answer { text, .. }) => text,
        Ok(Input::Run(loaded)) => {
            let program = prelude.compile(&loaded).unwrap();
            run::run(&program, Machine::new(&program, false).unwrap(), false, &mut NoModules).0.result.unwrap()
        }
        Ok(Input::Quit) => String::new(),
        Err(failed) => failed.error.render(&sources),
    }
}

#[test]
fn reads_one_input() {
    let prelude = Prelude::new().unwrap();
    let cases = [
        ("+ 1 2", "3"),
        ("[1 2 3], ;; a comment", "[1 2 3]"),
        ("  ", ""),
        ("y: x, x: 1", ";; x y\n"),
        (":type \\x. x", "a -> a\n"),
        ("(1", "<repl>:1:1: syntax error [E0808]: the input ends before this bracket, string or `\\(` is closed\n  (1\n  ^"),
        ("1), x: (2", "<repl>:1:2: syntax error [E0809]: this `)` closes no bracket\n  1), x: (2\n   ^"),
        ("+ 1 nope", "<repl>:1:5: type error [E0447]: the name `nope` is not defined\n  + 1 nope\n      ^"),
    ];
    for (input, expected) in cases {
        assert_eq!(answer(&prelude, input), expected, "{input}");
    }
}
