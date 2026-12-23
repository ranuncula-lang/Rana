//! Inserting and sorting in one step (`prims/at_once.rs`) gives what the library gives. A comparison that the program
//! writes itself always takes the way of the library.

use rana_machine::cases::Case;
use rana_machine::driver::{self, Mode, Prelude};
use rana_machine::external::NoModules;
use rana_machine::machine::Machine;
use rana_machine::run::capture;

/// What a program prints, with a collection before every third allocation.
fn output(body: &str) -> String {
    let prelude = Prelude::new().unwrap();
    let text = format!("project {{ entry: Main.main, }},\n{body}\n");
    let mut sources = driver::sources();
    let loaded = prelude.load(&Case::new(vec![("main.rana".into(), text)], ".", Mode::Run), &mut sources);
    let loaded = loaded.unwrap_or_else(|failed| panic!("{}", failed.error.render(&sources)));
    let program = prelude.compile(&loaded).unwrap_or_else(|e| panic!("{}", e.render(&sources)));
    let mut machine = Machine::new(&program, true).unwrap();
    machine.set_check_interval(3);
    capture(&program, machine, false, Vec::new(), &mut NoModules).0
}

/// Lists whose items the comparison of `Num` and `Text` sees as small and large, evaluated and not.
const LISTS: &str = r#"
small: [5 3 -2 5 0 9 -7 3 1 4 1 5 9 2 6],
mixed: [5 1/2 100000000000000000000 -3 1/3 -100000000000000000000 5 0.5],
late: map (\x. * x 7) small,
texts: ["b" "" "ab" "abcdefgh" "abcdefghi" "abcdefgh\u{0}" "\u{0}" "é" "z" "😀" "\u{FFFF}" "a" "abcdefgz" "b"],
by-hand: (a -> a -> Order) -> a -> a -> Order,
by-hand: \f a b. f a b,
"#;

#[test]
fn sorting_gives_what_the_library_gives() {
    for list in ["small", "mixed", "late", "texts", "(reverse texts)", "(List.range 1 40)", "(List.take 1 small)"] {
        let body = format!("{LISTS}main: do {{ Io.println (inspect (List.sort {list})), Io.println (inspect (List.sort-by (by-hand compare) {list})), }},");
        let shown = output(&body);
        let lines: Vec<&str> = shown.trim_start_matches("output ").lines().collect();
        assert_eq!(lines.len(), 2, "{shown}");
        assert_eq!(lines[0], lines[1], "{list}");
    }
}

#[test]
fn trees_hold_what_was_inserted() {
    for (list, sorted) in [("small", "[-7 -2 0 1 2 3 4 5 6 9]"), ("late", "[-49 -14 0 7 14 21 28 35 42 63]")] {
        let body = format!("{LISTS}main: Io.println (inspect (to-list (fold (\\s x. Set.insert x s) Set.empty {list}))),");
        assert_eq!(output(&body), format!("output {sorted}"));
    }
    for list in ["small", "mixed", "texts", "(List.range 1 60)", "(reverse (List.range 1 60))"] {
        // the last value of each key stays, and every key is found
        let body = format!("{LISTS}m: fold (\\m x. Map.insert x (inspect x) m) (Map.insert (List.sort {list} |> last-of) \"old\" Map.empty) {list},
last-of: List a -> a,\nlast-of: \\xs. case reverse xs | [x .._] -> x | [] -> last-of xs,
main: Io.println (inspect [(= (Map.keys m) (List.unique (List.sort {list}))) (List.all? (\\x. = (Map.get x m) (Some (inspect x))) {list})]),");
        assert_eq!(output(&body), "output [True True]", "{list}");
    }
}

#[test]
fn an_item_that_fails_is_an_error() {
    let body = "bad: Num -> Num,\nbad: \\n. ^ n 100000000000,\nmain: Io.println (inspect (List.sort [3 (bad 2)])),";
    let shown = output(body);
    assert!(shown.contains("R0001"), "{shown}");
}
