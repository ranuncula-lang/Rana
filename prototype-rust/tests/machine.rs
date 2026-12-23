//! The rules of the machine: sharing, updates, tail calls, failures and all nodes.

use rana_machine::{
    code::*,
    machine::{Error, Machine},
    programs::{self, *},
};

/// The result, which must be the same in the checking mode of the garbage collector.
fn run(p: &Program) -> Result<String, Error> {
    let r = Machine::new(p, false).unwrap().run(0);
    assert_eq!(r, Machine::new(p, true).unwrap().run(0));
    r
}

/// A program whose `main` is the code that `f` builds.
fn main_of(f: impl FnOnce(&mut Program) -> CodeId) -> Program {
    let mut p = Program::new();
    let main = p.declare("main");
    let c = f(&mut p);
    p.define(main, c);
    p
}

fn result(f: impl FnOnce(&mut Program) -> CodeId) -> Result<String, Error> {
    run(&main_of(f))
}

/// The code of a runtime error.
fn code(r: Result<String, Error>) -> &'static str {
    r.unwrap_err().code()
}

#[test]
fn measured_programs() {
    assert_eq!(run(&programs::fib(20)).unwrap(), "6765");
    assert_eq!(run(&programs::sum(1000)).unwrap(), "500500");
    assert_eq!(run(&programs::sum(0)).unwrap(), "0");
    assert_eq!(run(&programs::cycle(1000)).unwrap(), "1");
    assert_eq!(run(&programs::deep(1000)).unwrap(), "1000");
}

#[test]
fn recursion_deeper_than_the_stack_of_rust() {
    // a thread with 64 KiB of stack: the machine must not recurse in Rust
    let t = std::thread::Builder::new().stack_size(64 * 1024);
    let r = t.spawn(|| Machine::new(&programs::deep(300_000), false).unwrap().run(0).unwrap()).unwrap().join().unwrap();
    assert_eq!(r, "300000");
}

/// loop: \n. switch (= n 0) True => 0 | loop (- n 1)
fn tail_loop(n: i64) -> Program {
    let mut p = Program::new();
    let main = p.declare("main");
    let f = p.declare("loop");
    let (v, z) = (p.var(0, 0), p.num(0));
    let test = p.prim(EQ, &[v, z]);
    let one = p.num(1);
    let less = p.prim(SUB, &[v, one]);
    let g = p.glob(f);
    let again = p.app(g, &[less]);
    let body = p.switch(test, TRUE, z, again);
    let lam = p.lam(1, body);
    p.define(f, lam);
    let n = p.num(n);
    let m = p.app(g, &[n]);
    p.define(main, m);
    p
}

#[test]
fn tail_calls_use_constant_stack() {
    let depth = |p: &Program| {
        let mut m = Machine::new(p, false).unwrap();
        m.run(0).unwrap();
        m.max_stack()
    };
    assert_eq!(depth(&tail_loop(10)), depth(&tail_loop(10_000)));
    // the arms of a matched constructor and the forwarding of update frames
    assert_eq!(depth(&programs::sum(10)), depth(&programs::sum(10_000)));
    assert_eq!(depth(&programs::cycle(10)), depth(&programs::cycle(10_000)));
}

/// chain: \n x. switch (= n 0) True => x | let [chain (- n 1) x] in r0.0
/// Every step returns a new thunk in tail position, so without forwarding there would be one update frame per step.
#[test]
fn consecutive_update_frames_are_forwarded() {
    let program = |n: i64| {
        let mut p = Program::new();
        let main = p.declare("main");
        let f = p.declare("chain");
        let (v, z) = (p.var(0, 0), p.num(0));
        let test = p.prim(EQ, &[v, z]);
        let (n1, one) = (p.var(1, 0), p.num(1));
        let less = p.prim(SUB, &[n1, one]);
        let (g, x1) = (p.glob(f), p.var(1, 1));
        let next = p.app(g, &[less, x1]);
        let bound = p.var(0, 0);
        let again = p.let_(&[next], bound);
        let x = p.var(0, 1);
        let body = p.switch(test, TRUE, x, again);
        let lam = p.lam(2, body);
        p.define(f, lam);
        let (n, seven) = (p.num(n), p.num(7));
        let m = p.app(g, &[n, seven]);
        p.define(main, m);
        p
    };
    let (mut a, mut b) = (Machine::new(&program(10), false).unwrap(), Machine::new(&program(10_000), false).unwrap());
    assert_eq!((a.run(0).unwrap(), b.run(0).unwrap()), ("7".into(), "7".into()));
    assert_eq!(a.max_stack(), b.max_stack());
}

#[test]
fn a_thunk_is_evaluated_once() {
    // d n = let x = d (n - 1) in x + x: 2^60 additions without sharing
    let mut p = Program::new();
    let main = p.declare("main");
    let d = p.declare("d");
    let (v, z) = (p.var(0, 0), p.num(0));
    let test = p.prim(EQ, &[v, z]);
    let (n1, one) = (p.var(1, 0), p.num(1));
    let less = p.prim(SUB, &[n1, one]);
    let g = p.glob(d);
    let rec = p.app(g, &[less]);
    let x = p.var(0, 0);
    let twice = p.prim(ADD, &[x, x]);
    let other = p.let_(&[rec], twice);
    let body = p.switch(test, TRUE, one, other);
    let lam = p.lam(1, body);
    p.define(d, lam);
    let n = p.num(60);
    let m = p.app(g, &[n]);
    p.define(main, m);
    assert_eq!(run(&p).unwrap(), (1i64 << 60).to_string());
}

#[test]
fn a_value_that_needs_itself_is_an_error() {
    // let x = x in x
    assert_eq!(code(result(|p| { let x = p.var(0, 0); p.let_(&[x], x) })), "R0004");
    // let x = x + 1 in x
    let strict = |p: &mut Program| {
        let (x, one) = (p.var(0, 0), p.num(1));
        let rhs = p.prim(ADD, &[x, one]);
        p.let_(&[rhs], x)
    };
    assert_eq!(code(result(strict)), "R0004");
    // let x = y; y = x in x
    assert_eq!(code(result(|p| { let (x, y) = (p.var(0, 0), p.var(0, 1)); p.let_(&[y, x], x) })), "R0004");
    // a global that is itself
    let mut p = Program::new();
    let main = p.declare("main");
    let c = p.glob(main);
    p.define(main, c);
    assert_eq!(code(run(&p)), "R0004");
}

#[test]
fn an_unused_failure_is_not_evaluated() {
    // let x = x in Cons x x: the fields stay lazy
    let r = result(|p| {
        let x = p.var(0, 0);
        let pair = p.con(CONS, &[x, x]);
        p.let_(&[x], pair)
    });
    assert_eq!(r.unwrap(), "Cons");
}

#[test]
fn a_failure_leaves_the_thunks_evaluable() {
    // bad = 1 2 (not a function); main = bad + 1
    let mut p = Program::new();
    let main = p.declare("main");
    let bad = p.declare("bad");
    let (one, two) = (p.num(1), p.num(2));
    let c = p.app(one, &[two]);
    p.define(bad, c);
    let b = p.glob(bad);
    let m = p.prim(ADD, &[b, one]);
    p.define(main, m);
    for check in [false, true] {
        let mut m = Machine::new(&p, check).unwrap();
        for _ in 0..3 {
            // not R0004 the second time
            assert_eq!(code(m.run(0)), "R0005");
            assert_eq!(code(m.run(1)), "R0005");
        }
    }
}

#[test]
fn partial_and_extra_arguments() {
    // (\2. (\1. - r1.0 (+ r1.1 r0.0))) 10 1 2 = 10 - (1 + 2)
    let f = |p: &mut Program| {
        let (a, b, c) = (p.var(1, 0), p.var(1, 1), p.var(0, 0));
        let inner = p.prim(ADD, &[b, c]);
        let body = p.prim(SUB, &[a, inner]);
        let g = p.lam(1, body);
        p.lam(2, g)
    };
    let nums = |p: &mut Program| [p.num(10), p.num(1), p.num(2)];
    assert_eq!(result(|p| { let (f, n) = (f(p), nums(p)); p.app(f, &n) }).unwrap(), "7");
    // one argument at a time
    let one_by_one = |p: &mut Program| {
        let (f, n) = (f(p), nums(p));
        n.iter().fold(f, |f, &x| p.app(f, &[x]))
    };
    assert_eq!(result(one_by_one).unwrap(), "7");
    // the function is a known global, with extra arguments
    let mut p = Program::new();
    let (main, g) = (p.declare("main"), p.declare("f"));
    let code = f(&mut p);
    p.define(g, code);
    let (h, n) = (p.glob(g), nums(&mut p));
    let twice = { let a = p.app(h, &n); let b = p.app(h, &n); p.prim(MUL, &[a, b]) };
    p.define(main, twice);
    assert_eq!(run(&p).unwrap(), "49");
    // built-ins and constructors as functions
    let prim = |p: &mut Program| {
        let (f, n) = ({ let i = p.prim_index(SUB, 2); p.lit(Lit::Prim(i)) }, nums(p));
        let g = p.app(f, &n[..1]);
        p.app(g, &n[1..2])
    };
    assert_eq!(result(prim).unwrap(), "9");
    let con = |p: &mut Program| {
        let (f, n) = (p.lit(Lit::Con(CONS)), nums(p));
        let g = p.app(f, &n[..1]);
        let k = p.app(g, &n[1..2]);
        let (x, y) = (p.var(0, 0), p.var(0, 1));
        let on_cons = p.prim(SUB, &[x, y]);
        p.switch(k, CONS, on_cons, n[0])
    };
    assert_eq!(result(con).unwrap(), "9");
}

#[test]
fn literals_and_type_errors() {
    let pick = |v: i64| move |p: &mut Program| { let (x, a, b) = (p.num(v), p.num(10), p.num(20)); p.if_lit(x, 5, a, b) };
    assert_eq!(result(pick(5)).unwrap(), "10");
    assert_eq!(result(pick(6)).unwrap(), "20");
    assert_eq!(code(result(|p| { let n = p.num(1); p.switch(n, TRUE, n, n) })), "R0001");
    assert_eq!(code(result(|p| { let (t, n) = (p.con(TRUE, &[]), p.num(1)); p.if_lit(t, 1, n, n) })), "R0001");
    assert_eq!(code(result(|p| { let (t, n) = (p.con(TRUE, &[]), p.num(1)); p.prim(ADD, &[n, t]) })), "R0999");
    assert_eq!(result(|p| { let x = p.var(0, 0); p.lam(1, x) }).unwrap(), "<function>");
}
