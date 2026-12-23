//! The garbage collector: cycles are freed, live data is kept, and marking does not use the stack of Rust.

use rana_machine::{code::*, heap::{kind, Heap}, machine::Machine, programs::{self, *}};

fn size_after(p: &Program, expected: &str) -> (usize, u64) {
    let mut m = Machine::new(p, false).unwrap();
    assert_eq!(m.run(0).unwrap(), expected);
    (m.heap().size(), m.heap().stats().collections)
}

#[test]
fn programs_in_the_checking_mode() {
    let run = |p: Program| {
        let mut m = Machine::new(&p, true).unwrap();
        let r = m.run(0).unwrap();
        assert!(m.heap().stats().collections > 1000);
        r
    };
    assert_eq!(run(programs::fib(12)), "144");
    assert_eq!(run(programs::sum(500)), "125250");
    assert_eq!(run(programs::cycle(500)), "1");
    assert_eq!(run(programs::deep(500)), "500");
}

#[test]
fn dropped_cycles_are_freed() {
    let (small, _) = size_after(&programs::cycle(100_000), "1");
    let (large, collections) = size_after(&programs::cycle(1_000_000), "1");
    assert!(collections > 10);
    assert_eq!(small, large);
}

#[test]
fn a_consumed_lazy_list_is_freed() {
    let (small, _) = size_after(&programs::sum(100_000), "5000050000");
    let (large, _) = size_after(&programs::sum(1_000_000), "500000500000");
    assert_eq!(small, large);
}

#[test]
fn memory_freed_after_deep_recursion_is_used_again() {
    // count n, and count n + (count n + (count n + count n))
    let size = |times: usize| {
        let mut p = programs::deep(100_000);
        let (f, n) = (p.glob(1), p.num(100_000));
        let mut main = p.app(f, &[n]);
        for _ in 1..times {
            let one = p.app(f, &[n]);
            main = p.prim(ADD, &[one, main]);
        }
        p.define(0, main);
        let mut m = Machine::new(&p, false).unwrap();
        m.set_gc_factor(2.0);
        assert_eq!(m.run(0).unwrap(), (100_000 * times).to_string());
        m.heap().size()
    };
    // the limit of the heap is here twice what is alive, so the size may differ by that factor, not by 4
    assert!(size(4) <= 2 * size(1));
}

/// Objects that only one kind of frame on the stack still refers to.
#[test]
fn frames_keep_their_objects() {
    // adder: \1. let [+ r1.0 1] in \1. + r1.0 r0.0. A call of it allocates and gives a function, whose environment
    // does not lead to the caller's
    let check = |build: &dyn Fn(&mut Program, CodeId) -> CodeId, expected: &str| {
        let mut p = Program::new();
        let (main, adder) = (p.declare("main"), p.declare("adder"));
        let (x, one, y, z) = (p.var(1, 0), p.num(1), p.var(1, 0), p.var(0, 0));
        let (more, sum) = (p.prim(ADD, &[x, one]), p.prim(ADD, &[y, z]));
        let g = p.lam(1, sum);
        let body = p.let_(&[more], g);
        let f = p.lam(1, body);
        p.define(adder, f);
        let f = p.glob(adder);
        let c = build(&mut p, f);
        p.define(main, c);
        for check in [false, true] {
            assert_eq!(Machine::new(&p, check).unwrap().run(0).unwrap(), expected);
        }
    };
    // Args: `let y = 2 * 3 in adder 1 (y + y)`: only the frame has the environment with y while `adder 1` runs
    let args = |p: &mut Program, f| {
        let (one, two, three, y) = (p.num(1), p.num(2), p.num(3), p.var(0, 0));
        let call = p.app(f, &[one]);
        let (six, arg) = (p.prim(MUL, &[two, three]), p.prim(ADD, &[y, y]));
        let body = p.app(call, &[arg]);
        p.let_(&[six], body)
    };
    check(&args, "14");
    // Update: `(\1. r0.0) (adder 1) 5`: the thunk of `adder 1` is an argument of a call that is already left
    let update = |p: &mut Program, f| {
        let (x, one, five) = (p.var(0, 0), p.num(1), p.num(5));
        let id = p.lam(1, x);
        let arg = p.app(f, &[one]);
        p.app(id, &[arg, five])
    };
    check(&update, "7");
}

/// A chain of cells, each in the last slot of the next, that no recursion could mark on a small stack.
#[test]
fn marking_a_long_chain_needs_no_stack() {
    let mark = || {
        let mut h = Heap::new(false);
        let mut last = 0;
        for _ in 0..1_000_000 {
            let id = loop {
                match h.alloc(kind::CON, 0, 2) {
                    Some(id) => break id,
                    None => if !h.next_run(3) { h.raise_limit(1 << 16) },
                }
            };
            h.set(id, 1, last as u64);
            last = id;
        }
        let start = h.begin();
        h.mark_from(last);
        h.finish(start, usize::MAX, 0, 0);
        assert_eq!(h.stats().marked_words, 3_000_000);
    };
    std::thread::Builder::new().stack_size(64 * 1024).spawn(mark).unwrap().join().unwrap();
}

/// A list that stays alive while garbage of other sizes is made between its cells, then is summed.
#[test]
fn live_data_survives_many_collections() {
    // sum xs + sum xs, with xs = range 1 n shared: the whole list is alive during the first sum
    let mut p = programs::sum(200_000);
    let (sum, range) = (2, 1);
    let (f, one, n) = (p.glob(range), p.num(1), p.num(200_000));
    let xs = p.app(f, &[one, n]);
    let (g, z, x) = (p.glob(sum), p.num(0), p.var(0, 0));
    let (a, b) = (p.app(g, &[z, x]), p.app(g, &[z, x]));
    let twice = p.prim(ADD, &[a, b]);
    let main = p.let_(&[xs], twice);
    p.define(0, main);
    let mut m = Machine::new(&p, false).unwrap();
    assert_eq!(m.run(0).unwrap(), (200_000i64 * 200_001).to_string());
    assert!(m.heap().stats().collections >= 2);
}

#[test]
fn big_integers_are_freed() {
    // iterate x -> x * 3 - x * 2 on a number of 1000 digits: garbage of large objects
    let mut p = Program::new();
    let (main, f) = (p.declare("main"), p.declare("f"));
    let (n, x) = (p.var(1, 0), p.var(1, 1));
    let (one, two, three) = (p.num(1), p.num(2), p.num(3));
    let less = p.prim(SUB, &[n, one]);
    let (a, b) = (p.prim(MUL, &[x, three]), p.prim(MUL, &[x, two]));
    let next = p.prim(SUB, &[a, b]);
    let (g, y) = (p.glob(f), p.var(0, 0));
    let again = p.app(g, &[less, y]);
    // force y before the next step
    let step = p.if_lit(y, 0, y, again);
    let step = p.let_(&[next], step);
    let (n0, x0) = (p.var(0, 0), p.var(0, 1));
    let body = p.if_lit(n0, 0, x0, step);
    let lam = p.lam(2, body);
    p.define(f, lam);
    let big = num_bigint::BigInt::from(10).pow(1000);
    let (n, start) = (p.num(30_000), p.num(big.clone()));
    let m = p.app(g, &[n, start]);
    p.define(main, m);
    let (size, collections) = size_after(&p, &big.to_string());
    assert!(collections > 5);
    assert_eq!(size, 1 << 18);
}

/// A value that is evaluated in full: a part that waits for its turn can be evaluated by another part, and then only
/// the list of what is left still refers to its thunk.
#[test]
fn parts_waiting_to_be_evaluated_are_kept() {
    // one n = [n + 1]; main = let y = one 1; x = case y of Cons a _ -> [one a] in Pair x y
    let mut p = Program::new();
    let (main, one) = (p.declare("main"), p.declare("one"));
    let (n, k1, nil) = (p.var(0, 0), p.num(1), p.con(NIL, &[]));
    let more = p.prim(ADD, &[n, k1]);
    let body = p.con(CONS, &[more, nil]);
    let lam = p.lam(1, body);
    p.define(one, lam);
    let g = p.glob(one);
    let y = p.app(g, &[k1]);
    let inner = p.app(g, &[n]);
    let arm = p.con(CONS, &[inner, nil]);
    let (vx, vy) = (p.var(0, 0), p.var(0, 1));
    let x = p.switch(vy, CONS, arm, nil);
    let pair = p.con(p.prelude["Pair"], &[vx, vy]);
    let c = p.let_(&[x, y], pair);
    p.define(main, c);
    for check in [false, true] {
        assert_eq!(Machine::new(&p, check).unwrap().show(0).unwrap(), "Pair [[3]] [2]");
    }
}
