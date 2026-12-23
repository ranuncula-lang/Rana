//! What pages use: the tokens for colouring, and `Io` without files.

use rana_machine::cases::Case;
use rana_machine::console::Console;
use rana_machine::driver::{self, Mode, Prelude};
use rana_machine::external::Answer;
use rana_machine::highlight::{token_end, tokens, KINDS};
use rana_machine::machine::Machine;
use rana_machine::page::{Ask, RANDOM_BYTES};
use rana_machine::run::Run;

fn kinds(source: &str) -> String {
    let chars: Vec<char> = source.chars().collect();
    let shown = |t: rana_machine::highlight::Token| {
        format!("{}:{}", chars[t.start..t.end].iter().collect::<String>(), KINDS[t.kind as usize])
    };
    tokens(&chars).into_iter().map(shown).collect::<Vec<_>>().join(" ")
}

#[test]
fn sources_are_split_into_tokens() {
    let cases = [
        (r"\x.body", r"\:symbol x:identifier .:symbol body:identifier"),
        ("1..5 a.b.c List.map Json.Null _x _ ..r", "1:number ..:symbol 5:number a:identifier .:symbol b:identifier .:symbol c:identifier List.map:identifier Json.Null:type _x:private _:wildcard ..:symbol r:identifier"),
        (r#""a\n\(f ")" (x))\u{1F600}""#, r#""a:string \n:escape \(:interpolation f:identifier ")":string (:symbol x:identifier ):symbol ):interpolation \u{1F600}:escape ":string"#),
        ("\"open \\(x", r#""open :string \(:interpolation x:identifier"#),
        ("\"end \\", r#""end :string \:escape"#),
        ("#!rana\n;;; doc\n; no\n%{\"a\" -1} -> do", "#!rana:comment ;;; doc:doc-comment ; no:comment %{:sugar \"a\":string -1:number }:symbol ->:symbol do:keyword"),
    ];
    for (source, expected) in cases {
        assert_eq!(kinds(source), expected, "{source}");
    }
    // none of this uses the stack
    kinds(&"\"\\(".repeat(200_000));
    kinds(&"a.".repeat(200_000));
}

#[test]
fn a_token_ends_after_its_start() {
    let chars: Vec<char> = "ab cd".chars().collect();
    let tokens = tokens(&chars);
    assert_eq!([0, 1, 2, 3, 5].map(|at| token_end(&tokens, &chars, at)), [2, 2, 3, 5, 5]);
}

/// Runs a program as in a page, with these answers, and returns what it asked for and what it wrote.
fn run_in_page(body: &str, answers: &[(Ask, Answer)]) -> String {
    let prelude = Prelude::new().unwrap();
    let text = format!("project {{ entry: Main.main, }},\nmain: do {{ {body} }},\n");
    let mut sources = driver::sources();
    let loaded = prelude.load(&Case::new(vec![("main.rana".into(), text)], ".", Mode::Run), &mut sources);
    let loaded = loaded.unwrap_or_else(|failed| panic!("{}", failed.error.render(&sources)));
    let program = prelude.compile(&loaded).unwrap_or_else(|e| panic!("{}", e.render(&sources)));
    let mut machine = Machine::new(&program, true).unwrap();
    machine.set_check_interval(50);
    machine.use_page();
    machine.consoles = vec![Console::captured(Vec::new(), false)];
    let mut run = Run::new(&program, machine, false);
    let mut answers = answers.iter();
    loop {
        if let Some(finished) = run.go() {
            assert!(answers.next().is_none(), "an answer that was not asked for");
            let written = run.machine.consoles[0].captured.take().unwrap().text;
            let error = finished.result.err().map_or(String::new(), |e| e.to_string());
            return written + &error;
        }
        let (ask, answer) = answers.next().expect("an answer");
        assert_eq!(run.machine.ask(), Some(*ask));
        run.machine.answer(match answer {
            Answer::Bytes(bytes) => Answer::Bytes(bytes.clone()),
            _ => Answer::Trap("no answer".into()),
        });
    }
}

#[test]
fn a_page_answers_for_the_clock() {
    let number = |x: f64| Answer::Bytes(x.to_le_bytes().to_vec());
    let body = "a <- Io.now, b <- Io.monotonic, c <- Io.utc-offset, d <- Random.with-io (Random.int 1 1), Io.println (inspect [a b c d]),";
    let answers = [
        (Ask::Now, number(1.7e12)),
        (Ask::Monotonic, number(2.5)),
        (Ask::UtcOffset, number(540.0)),
        (Ask::Random, Answer::Bytes(vec![0; RANDOM_BYTES])),
    ];
    assert_eq!(run_in_page(body, &answers), "[1700000000000 2.5 540 1]\n");
    let refused = [(Ask::Now, Answer::Trap(String::new()))];
    assert_eq!(run_in_page("a <- Io.now, Io.println (inspect a),", &refused), "runtime error [R0001]: no answer");
}

#[test]
fn a_page_has_no_files() {
    let body = "a <- Io.exists? \"Cargo.toml\", b <- Io.current-dir, c <- Io.env \"PATH\", Io.println (inspect a), Io.println b, Io.println (inspect c), d <- Fail.to-result (Io.read-file \"Cargo.toml\"), Io.println (inspect d),";
    let expected = "False\n/\nNone\nErr (IoError \"Cargo.toml: not available in the browser version\")\n";
    assert_eq!(run_in_page(body, &[]), expected);
}
