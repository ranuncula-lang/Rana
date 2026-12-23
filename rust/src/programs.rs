//! The measured programs. Each is the code `rana.DumpIr` prints for `programs/*.rana` (saved beside them as `*.ir`),
//! with these differences, which `tests/programs.rs` states and checks:
//!
//! 1. `Select` is not used. `(select x t | f)` on a `Bool` is `(switch x True => t | f)`, and
//!    `(select x n | (\2. c))` on a `List` is `(switch x Cons/2 => c | n)`. The machine takes the same steps.
//! 2. `a < b` is compiled to `#Num.compare` and a `Select` with the arms of `Order`, where the arms for `Eq` and
//!    `Gt` are the same code. Here it is the built-in `#Num.lt?` and one `Switch`.
//! 3. `main` is only the number, without `Io.println` and the conversion to text.
//!
//! `load.rs` reads the code of the Scala version without any of these differences.

use crate::code::{Program, CONS, NIL, TRUE};

pub const ADD: &str = "#Num.add";
pub const SUB: &str = "#Num.sub";
pub const MUL: &str = "#Num.mul";
pub const LT: &str = "#Num.lt?";
pub const EQ: &str = "#Num.eq?";

/// A: `fib n`.
pub fn fib(n: i64) -> Program {
    let mut p = Program::new();
    let main = p.declare("Main.main");
    let fib = p.declare("Main.fib");
    let test = { let (v, two) = (p.var(0, 0), p.num(2)); p.prim(LT, &[v, two]) };
    let call = |p: &mut Program, k: i64| {
        let (f, v, k) = (p.glob(fib), p.var(0, 0), p.num(k));
        let arg = p.prim(SUB, &[v, k]);
        p.app(f, &[arg])
    };
    let (a, b) = (call(&mut p, 1), call(&mut p, 2));
    let sum = p.prim(ADD, &[a, b]);
    let v = p.var(0, 0);
    let body = p.switch(test, TRUE, v, sum);
    let lam = p.lam(1, body);
    p.define(fib, lam);
    let (f, n) = (p.glob(fib), p.num(n));
    let m = p.app(f, &[n]);
    p.define(main, m);
    p
}

/// B: the sum of the lazy list 1 ..= n.
pub fn sum(n: i64) -> Program {
    let mut p = Program::new();
    let main = p.declare("Main.main");
    let range = p.declare("Main.range");
    let sum = p.declare("Main.sum");
    {
        let test = { let (b, a) = (p.var(0, 1), p.var(0, 0)); p.prim(LT, &[b, a]) };
        let next = { let (a, one) = (p.var(0, 0), p.num(1)); p.prim(ADD, &[a, one]) };
        let (f, b) = (p.glob(range), p.var(0, 1));
        let rest = p.app(f, &[next, b]);
        let a = p.var(0, 0);
        let cons = p.con(CONS, &[a, rest]);
        let nil = p.con(NIL, &[]);
        let body = p.switch(test, TRUE, nil, cons);
        let lam = p.lam(2, body);
        p.define(range, lam);
    }
    {
        let added = { let (acc, x) = (p.var(2, 0), p.var(1, 0)); p.prim(ADD, &[acc, x]) };
        let test = { let (s, z) = (p.var(0, 0), p.num(0)); p.prim(EQ, &[s, z]) };
        let (f, z, r) = (p.glob(sum), p.num(0), p.var(1, 1));
        let on_zero = p.app(f, &[z, r]);
        let (f, s, r) = (p.glob(sum), p.var(0, 0), p.var(1, 1));
        let other = p.app(f, &[s, r]);
        let inner = p.switch(test, TRUE, on_zero, other);
        let on_cons = p.let_(&[added], inner);
        let (xs, acc) = (p.var(0, 1), p.var(0, 0));
        let body = p.switch(xs, CONS, on_cons, acc);
        let lam = p.lam(2, body);
        p.define(sum, lam);
    }
    let (f, a, b) = (p.glob(range), p.num(1), p.num(n));
    let xs = p.app(f, &[a, b]);
    let (f, z) = (p.glob(sum), p.num(0));
    let m = p.app(f, &[z, xs]);
    p.define(main, m);
    p
}

/// C: make a local function that refers to itself, call it and drop it, n times.
pub fn cycle(n: i64) -> Program {
    let mut p = Program::new();
    let main = p.declare("Main.main");
    let looop = p.declare("Main.loop");
    let is_zero = |p: &mut Program| { let (v, z) = (p.var(0, 0), p.num(0)); p.prim(EQ, &[v, z]) };
    let go = {
        let test = is_zero(&mut p);
        let n = p.var(3, 0);
        let (k, one) = (p.var(0, 0), p.num(1));
        let less = p.prim(SUB, &[k, one]);
        let f = p.var(1, 0);
        let again = p.app(f, &[less]);
        let body = p.switch(test, TRUE, n, again);
        p.lam(1, body)
    };
    let (f, two) = (p.var(0, 0), p.num(2));
    let call = p.app(f, &[two]);
    let made = p.let_(&[go], call);
    let again = |p: &mut Program, depth: u32, idx: u32| {
        let (f, n, one) = (p.glob(looop), p.var(1, 0), p.num(1));
        let less = p.prim(SUB, &[n, one]);
        let acc = p.var(depth, idx);
        p.app(f, &[less, acc])
    };
    let (on_zero, other) = (again(&mut p, 1, 1), again(&mut p, 0, 0));
    let test = is_zero(&mut p);
    let inner = p.switch(test, TRUE, on_zero, other);
    let step = p.let_(&[made], inner);
    let (test, acc) = (is_zero(&mut p), p.var(0, 1));
    let body = p.switch(test, TRUE, acc, step);
    let lam = p.lam(2, body);
    p.define(looop, lam);
    let (f, n, z) = (p.glob(looop), p.num(n), p.num(0));
    let m = p.app(f, &[n, z]);
    p.define(main, m);
    p
}

/// D: non-tail recursion n deep.
pub fn deep(n: i64) -> Program {
    let mut p = Program::new();
    let main = p.declare("Main.main");
    let count = p.declare("Main.count");
    let test = { let (v, z) = (p.var(0, 0), p.num(0)); p.prim(EQ, &[v, z]) };
    let less = { let (v, one) = (p.var(0, 0), p.num(1)); p.prim(SUB, &[v, one]) };
    let f = p.glob(count);
    let rest = p.app(f, &[less]);
    let one = p.num(1);
    let more = p.prim(ADD, &[one, rest]);
    let z = p.num(0);
    let body = p.switch(test, TRUE, z, more);
    let lam = p.lam(1, body);
    p.define(count, lam);
    let (f, n) = (p.glob(count), p.num(n));
    let m = p.app(f, &[n]);
    p.define(main, m);
    p
}

/// E: a list of n elements that stays alive while it is summed twice.
pub fn live(n: i64) -> Program {
    let mut p = sum(n);
    let (main, range, sum) = (0, 1, 2);
    let both = p.declare("Main.both");
    let mut total = || { let (f, z, xs) = (p.glob(sum), p.num(0), p.var(0, 0)); p.app(f, &[z, xs]) };
    let (a, b) = (total(), total());
    let body = p.prim(ADD, &[a, b]);
    let lam = p.lam(1, body);
    p.define(both, lam);
    let (f, one, n) = (p.glob(range), p.num(1), p.num(n));
    let xs = p.app(f, &[one, n]);
    let g = p.glob(both);
    let m = p.app(g, &[xs]);
    p.define(main, m);
    p
}

/// The measured programs by letter: A to E.
pub fn by_letter(letter: char, n: i64) -> Option<Program> {
    match letter {
        'A' => Some(fib(n)),
        'B' => Some(sum(n)),
        'C' => Some(cycle(n)),
        'D' => Some(deep(n)),
        'E' => Some(live(n)),
        _ => None,
    }
}
