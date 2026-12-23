//! Computations: handlers, resumptions and the frames that they keep.

use rana_machine::{code::*, load::load, machine::Machine, programs::*};

/// main = Eff.run (handle (loop n) | Ask.ask _ resume -> arm | pure x -> x), with loop n = 0 -> pure 7 | n -> Ask.ask
/// 1 >>= \x. loop (n - x)
fn asking(n: i64, arm: impl FnOnce(&mut Program) -> CodeId) -> Program {
    let mut p = Program::new();
    let (main, f) = (p.declare("main"), p.declare("loop"));
    let (one, seven, v, ask) = (p.num(1), p.num(7), p.var(0, 0), p.op("Ask.ask", 1));
    let g = p.glob(f);
    let done = p.prim("#Eff.pure", &[seven]);
    let asked = p.app(ask, &[one]);
    let (m, x) = (p.var(1, 0), p.var(0, 0));
    let less = p.prim(SUB, &[m, x]);
    let next = p.app(g, &[less]);
    let next = p.lam(1, next);
    let more = p.prim("#Eff.then", &[asked, next]);
    let body = p.if_lit(v, 0, done, more);
    let lam = p.lam(1, body);
    p.define(f, lam);
    let n = p.num(n);
    let comp = p.app(g, &[n]);
    let body = arm(&mut p);
    let (arm, id) = (p.lam(2, body), p.lam(1, v));
    let handled = p.handle(comp, &[("Ask.ask", arm, false)], Some((id, true)));
    let c = p.prim("Eff.run", &[handled]);
    p.define(main, c);
    p
}

/// resume with the argument of the operation
fn resume(p: &mut Program) -> CodeId {
    let (x, r) = (p.var(0, 0), p.var(0, 1));
    p.app(r, &[x])
}

/// The result, which must be the same in the checking mode.
fn run(p: &Program) -> String {
    let show = |mut m: Machine| m.run(0).unwrap_or_else(|e| e.to_string());
    let r = show(Machine::new(p, false).unwrap());
    assert_eq!(r, show(Machine::new(p, true).unwrap()));
    r
}

#[test]
fn used_resumptions_are_freed_and_the_stack_stays_flat() {
    assert_eq!(run(&asking(50, resume)), "7");
    let size = |n| {
        let mut m = Machine::new(&asking(n, resume), false).unwrap();
        assert_eq!(m.run(0).unwrap(), "7");
        (m.max_stack(), m.heap().size())
    };
    assert_eq!(size(100_000), size(1_000_000));
}

#[test]
fn a_resumption_is_used_at_most_once() {
    // resume x >>= \_. resume x
    let twice = |p: &mut Program| {
        let first = resume(p);
        let (x, r) = (p.var(1, 0), p.var(1, 1));
        let second = p.app(r, &[x]);
        let second = p.lam(1, second);
        p.prim("#Eff.then", &[first, second])
    };
    assert!(run(&asking(1, twice)).starts_with("runtime error [R0009]: `resume` was used twice"));
    // never: the rest of the computation is dropped
    let never = |p: &mut Program| {
        let n = p.num(8);
        p.prim("#Eff.pure", &[n])
    };
    assert_eq!(run(&asking(3, never)), "8");
}

#[test]
fn an_operation_without_a_handler_is_an_error() {
    let mut p = Program::new();
    let main = p.declare("main");
    let (op, n) = (p.op("Ask.ask", 1), p.num(1));
    let asked = p.app(op, &[n]);
    let c = p.prim("Eff.run", &[asked]);
    p.define(main, c);
    assert_eq!(run(&p), "runtime error [R0001]: the operation `Ask.ask` is not handled (no `handle` for it)");
}

#[test]
fn many_operations_need_no_stack_of_rust() {
    let p = load(include_bytes!("../programs/resume100k.rir")).unwrap();
    let main = p.entry.unwrap() as usize;
    let go = move || Machine::new(&p, false).unwrap().run_io(main).unwrap();
    std::thread::Builder::new().stack_size(128 * 1024).spawn(go).unwrap().join().unwrap();
}

/// Eff.run (#Io.all [c, c, c]) with c = pure 1 >>= \x. pure (x + 1): only the frame of `#Io.all` has the list.
#[test]
fn the_rest_of_a_list_of_computations_is_kept() {
    let mut p = Program::new();
    let (main, f) = (p.declare("main"), p.declare("c"));
    let (one, x, y) = (p.num(1), p.var(0, 0), p.var(1, 0));
    let sum = p.prim(ADD, &[x, y]);
    let (a, b) = (p.prim("#Eff.pure", &[one]), p.prim("#Eff.pure", &[sum]));
    let next = p.lam(1, b);
    let body = p.prim("#Eff.then", &[a, next]);
    let lam = p.lam(1, body);
    p.define(f, lam);
    let g = p.glob(f);
    let mut list = p.con(NIL, &[]);
    for n in [30, 20, 10] {
        let n = p.num(n);
        let c = p.app(g, &[n]);
        list = p.con(CONS, &[c, list]);
    }
    let all = p.prim("#Io.all", &[list]);
    let c = p.prim("Eff.run", &[all]);
    p.define(main, c);
    for check in [false, true] {
        assert_eq!(Machine::new(&p, check).unwrap().show(0).unwrap(), "[11 21 31]");
    }
}
