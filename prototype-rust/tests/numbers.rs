//! Integers: i64 while they fit, big integers beyond, with the same results as num-bigint.

use num_bigint::BigInt;
use rana_machine::{code::*, machine::Machine, programs::*};

/// The result, which must be the same in the checking mode of the garbage collector.
fn run(p: &Program) -> String {
    let r = Machine::new(p, false).unwrap().run(0).unwrap();
    assert_eq!(r, Machine::new(p, true).unwrap().run(0).unwrap());
    r
}

fn eval(prim: &str, a: &BigInt, b: &BigInt) -> String {
    let mut p = Program::new();
    let main = p.declare("main");
    let (x, y) = (p.num(a.clone()), p.num(b.clone()));
    let c = p.prim(prim, &[x, y]);
    p.define(main, c);
    run(&p)
}

/// Values around the limits of i64 and of one digit, and some far beyond.
fn values() -> Vec<BigInt> {
    let two = BigInt::from(2);
    let powers = [0, 1, 31, 32, 62, 63, 64, 65, 127, 128, 200].map(|k| two.pow(k));
    let near = powers.iter().flat_map(|p| [p - 1, p.clone(), p + 1]);
    let positive: Vec<BigInt> = near.collect();
    positive.iter().cloned().chain(positive.iter().map(|x| -x)).collect()
}

#[test]
fn all_pairs_agree_with_num_bigint() {
    for a in &values() {
        for b in &values() {
            assert_eq!(eval(ADD, a, b), (a + b).to_string());
            assert_eq!(eval(SUB, a, b), (a - b).to_string());
            assert_eq!(eval(MUL, a, b), (a * b).to_string());
            assert_eq!(eval(LT, a, b), if a < b { "True" } else { "False" });
            assert_eq!(eval(EQ, a, b), if a == b { "True" } else { "False" });
        }
    }
}

#[test]
fn a_result_that_fits_again_equals_the_small_integer() {
    // (2^64 - (2^64 - 5)) is 5: matched by the literal 5 and equal to 5
    let big = BigInt::from(2).pow(64);
    let mut p = Program::new();
    let main = p.declare("main");
    let (x, y) = (p.num(big.clone()), p.num(big.clone() - 5));
    let five = p.prim(SUB, &[x, y]);
    let (yes, no) = (p.num(1), p.num(0));
    let inner = p.if_lit(x, big, yes, no);
    let c = p.if_lit(five, 5, inner, no);
    p.define(main, c);
    assert_eq!(run(&p), "1");
}

/// fact n, which passes from i64 to big integers at 21
pub fn factorial(n: i64) -> Program {
    let mut p = Program::new();
    let main = p.declare("main");
    let f = p.declare("fact");
    let (v, one) = (p.var(0, 0), p.num(1));
    let less = p.prim(SUB, &[v, one]);
    let g = p.glob(f);
    let rec = p.app(g, &[less]);
    let other = p.prim(MUL, &[v, rec]);
    let body = p.if_lit(v, 0, one, other);
    let lam = p.lam(1, body);
    p.define(f, lam);
    let n = p.num(n);
    let m = p.app(g, &[n]);
    p.define(main, m);
    p
}

#[test]
fn factorial_crosses_the_limit() {
    for n in [20, 21, 30, 300] {
        let expected: BigInt = (1..=n).map(BigInt::from).product();
        assert_eq!(run(&factorial(n)), expected.to_string());
    }
}
