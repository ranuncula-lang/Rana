//! The hand-built code has the shape of the code the released Rana makes (`programs/*.ir`, from `rana.DumpIr`).

use rana_machine::{code::*, programs::{self, *}};

fn global(p: &Program, name: &str) -> String {
    p.show(p.globals.iter().find(|g| g.name == name).unwrap().code)
}

/// Print literals and built-ins as `DumpIr` does, by class.
fn classes(shown: &str) -> String {
    let spaced = shown.replace('(', "( ").replace(')', " )").replace(';', " ;");
    let words = spaced.split(' ').map(|w| match w {
        w if w.starts_with("#Num.") => "<PrimV>",
        "Nil" => "prelude:Nil",
        w if w.parse::<i64>().is_ok() => "<Small>",
        w => w,
    });
    words.collect::<Vec<_>>().join(" ").replace("( ", "(").replace(" )", ")").replace(" ;", ";")
}

fn dumped(text: &str, name: &str) -> String {
    let start = format!("{name} = ");
    text.lines().find_map(|l| l.strip_prefix(&start)).unwrap().to_string()
}

/// The released code of a global with a `select` rewritten as the `switch` that replaces it.
fn check(program: &Program, dump: &str, name: &str, rewrites: &[(&str, &str)]) {
    let mut expected = dumped(dump, name);
    for (from, to) in rewrites {
        assert_eq!(expected.matches(from).count(), 1, "{from} in {expected}");
        expected = expected.replacen(from, to, 1);
    }
    assert_eq!(classes(&global(program, name)), expected);
}

const SUM: &str = "(<PrimV> (Main.fib (<PrimV> r0.0 <Small>)) (Main.fib (<PrimV> r0.0 <Small>)))";
const CONS_ARM: &str = "(Cons r0.0 (Main.range (<PrimV> r0.0 <Small>) r0.1))";

#[test]
fn fib_has_the_released_shape() {
    let dump = include_str!("../programs/fib32.ir");
    let three = format!("(select (<PrimV> r0.0 <Small>) r0.0 | {SUM} | {SUM})");
    let two = format!("(switch (<PrimV> r0.0 <Small>) #0/0 => r0.0 | {SUM})");
    check(&programs::fib(32), dump, "Main.fib", &[(&three, &two)]);
    check(&programs::fib(32), dump, "Main.main", &[("(<PrimV> (<PrimV> (Main.fib <Small>)))", "(Main.fib <Small>)")]);
}

#[test]
fn sum_has_the_released_shape() {
    let (p, dump) = (programs::sum(1_000_000), include_str!("../programs/sum.ir"));
    let three = format!("(select (<PrimV> r0.1 r0.0) prelude:Nil | {CONS_ARM} | {CONS_ARM})");
    let two = format!("(switch (<PrimV> r0.1 r0.0) #0/0 => prelude:Nil | {CONS_ARM})");
    check(&p, dump, "Main.range", &[(&three, &two)]);
    // the arms change places: Switch binds the fields of the constructor it tests
    let on_cons = "(let [(<PrimV> r2.0 r1.0)] in (select (<PrimV> r0.0 <Small>) (Main.sum <Small> r1.1) | (Main.sum r0.0 r1.1)))";
    let switched = on_cons.replace("(select (<PrimV> r0.0 <Small>) ", "(switch (<PrimV> r0.0 <Small>) #0/0 => ");
    let (from, to) = (format!("(select r0.1 r0.0 | (\\2. {on_cons}))"), format!("(switch r0.1 #1/2 => {switched} | r0.0)"));
    check(&p, dump, "Main.sum", &[(&from, &to)]);
}

#[test]
fn cycle_and_deep_have_the_released_shape() {
    let dump = include_str!("../programs/cycle.ir");
    let to_switch = |after: &str| {
        (format!("(select (<PrimV> r0.0 <Small>) {after}"), format!("(switch (<PrimV> r0.0 <Small>) #0/0 => {after}"))
    };
    let r = [to_switch("r0.1 |"), to_switch("r3.0 |"), to_switch("(Main.loop (<PrimV> r1.0 <Small>) r1.1) |")];
    let r: Vec<_> = r.iter().map(|(a, b)| (a.as_str(), b.as_str())).collect();
    check(&programs::cycle(1_000_000), dump, "Main.loop", &r);

    let (from, to) = to_switch("<Small> |");
    check(&programs::deep(1_000_000), include_str!("../programs/deep.ir"), "Main.count", &[(&from, &to)]);
}

#[test]
fn show_prints_literals_and_iflit() {
    let mut p = Program::new();
    let (x, a, b) = (p.num(3), p.num(1), p.con(NIL, &[]));
    let c = p.if_lit(x, 3, a, b);
    assert_eq!(p.show(c), "(iflit 3 => 1 | Nil)");
    let c = p.prim(MUL, &[x, a]);
    assert_eq!(p.show(c), "(#Num.mul 3 1)");
}
