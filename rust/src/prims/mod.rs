//! The built-in functions (`eval/Prims.scala`, `eval/Coll.scala`). Those that call functions of the program are in
//! `library.rs`.
//!
//! The machine evaluates the arguments first, as far as the table says, so a built-in only reads them and makes its
//! result. Its arguments are in the frame `args`. New objects stay alive until it returns, because the functions
//! that make them put them in `tmp`. An object number read from a slot is resolved first (`child`, `items`), since
//! a collection removes the `IND`s.

mod at_once;
pub(crate) mod io;
mod data;
mod json;
mod regex;
pub(crate) mod rng;
pub(crate) mod show;

use crate::effects::io as effect;
use crate::external;
use crate::heap::{kind, Id};
use crate::room::{self, out_of_memory};
use crate::machine::{fail_code, unsupported, Error, Host, Frame, Machine, Step, Val};
use crate::num::{self, Literal, Q};
use crate::syntax::lexer;
use crate::{path, text, time, url};
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::{Signed, ToPrimitive};
use std::cmp::Ordering;

/// How an argument is evaluated before the call.
pub const LAZY: u32 = 0;
pub const WHNF: u32 = 1;
/// The cells of a list.
pub const CELLS: u32 = 2;
/// The cells, then the elements.
pub const ELEMENTS: u32 = 3;
/// The whole value.
pub const DEEP: u32 = 4;

/// The operations on two i64 that the machine does itself.
#[derive(Clone, Copy)]
pub enum Fast {
    Add,
    Sub,
    Mul,
    Eq,
    Lt,
    Gt,
    Le,
    Ge,
    Compare,
}

#[derive(Clone, Copy)]
pub struct PrimInfo {
    pub name: &'static str,
    pub arity: u32,
    /// 4 bits for each argument.
    pub modes: u32,
    pub fast: Option<Fast>,
    /// Applied to its arguments it is a computation; `call` runs it.
    pub action: bool,
    /// The action returns a `Result`; an `Err` goes to `Fail.fail`.
    pub fails: bool,
    pub stdio: bool,
    /// The name in `Machine::texts`.
    pub key: u32,
    pub call: fn(&mut Machine) -> Step,
}

pub const ALL: usize = 0;
pub const RESUME: usize = 1;
pub const ACT_FAILED: usize = 2;
pub const DISPLAY: usize = 3;
pub const EXTERN_CALL: usize = 4;

enum Class {
    Pure,
    /// An operation on standard input or output.
    Stdio,
    Act,
    /// An operation that can fail.
    Fails,
}
use Class::*;

type Row = (&'static str, &'static str, Class, fn(&mut Machine) -> Step);

/// name; the arguments (l lazy, w evaluated, c cells of a list, e elements of a list, d in full); class; call
#[rustfmt::skip]
const TABLE: &[Row] = &[
    // the machine calls these by number
    ("#all", "c", Pure, |m| { m.next_of_all(m.heap.slot(m.args, 0), m.consts.nil)?; Ok(()) }),
    ("resume", "wl", Pure, |m| computation(m, effect::RESUME)),
    ("#act-failed", "wd", Pure, io::act_failed),
    ("#display", "d", Pure, |m| { let s = m.display(m.heap.slot(m.args, 0))?; m.give_text(&s) }),
    ("#extern-call", "wd", Pure, external::call),
    // for the library
    ("#cells", "c", Pure, |m| m.force_arg(0)),
    ("#singletons", "c", Pure, singletons),
    ("#prepend-reversed", "cw", Pure, prepend_reversed),
    ("#order-is?", "ww", Pure, |m| { let o = m.tag_of(0)? as i64 - 1; let r = m.q(1)?.trunc() == o.into(); m.give_bool(r) }),
    ("#node", "llww", Pure, |m| { let [k, v, l, r] = m.parts(m.args); let t = m.node(k, v, l, r)?; m.give(Val::Obj(t)); Ok(()) }),
    ("#balance", "llww", Pure, |m| { let t = m.balanced(m.parts(m.args))?; m.give(Val::Obj(t)); Ok(()) }),
    ("#map-of-reversed", "e", Pure, map_of_reversed),
    ("#insert-at-once", "wwlw", Pure, at_once::insert),
    ("#sort-at-once", "wc", Pure, at_once::sort),
    // Num
    ("#Num.add", "ww", Pure, |m| num2(m, Q::add)),
    ("#Num.sub", "ww", Pure, |m| num2(m, Q::sub)),
    ("#Num.mul", "ww", Pure, |m| num2(m, Q::mul)),
    ("#Num.divide", "ww", Pure, |m| num2(m, Q::div)),
    ("Num.quot", "ww", Pure, |m| num2(m, |a, b| if b.is_zero() { 0.into() } else { a.div_euclid(b).0 })),
    ("#Num.mod", "ww", Pure, |m| num2(m, |a, b| if b.is_zero() { 0.into() } else { a.div_euclid(b).1 })),
    ("Num.checked-div", "ww", Pure, |m| checked(m, Q::div)),
    ("Num.checked-mod", "ww", Pure, |m| checked(m, |a, b| a.div_euclid(b).1)),
    ("#Num.pow", "ww", Pure, |m| {
        let (b, e) = (m.q(0)?, m.q(1)?.trunc());
        match b.pow(&e) { Some(q) => m.give_q(&q), None => out_of_memory() }
    }),
    ("#Num.neg", "w", Pure, |m| num1(m, Q::neg)),
    ("#Num.eq?", "ww", Pure, |m| num_test(m, Ordering::is_eq)),
    ("#Num.lt?", "ww", Pure, |m| num_test(m, Ordering::is_lt)),
    ("#Num.gt?", "ww", Pure, |m| num_test(m, Ordering::is_gt)),
    ("#Num.le?", "ww", Pure, |m| num_test(m, Ordering::is_le)),
    ("#Num.ge?", "ww", Pure, |m| num_test(m, Ordering::is_ge)),
    ("#Num.compare", "ww", Pure, |m| { let o = m.q(0)?.compare(&m.q(1)?); m.give_order(o) }),
    ("#Num.to-text", "w", Pure, |m| { let s = m.q(0)?.show(); m.give_text(&s) }),
    ("Num.to-float", "w", Pure, |m| { let x = m.q(0)?.to_f64(); m.give_float(x) }),
    ("Num.to-fixed", "ww", Pure, |m| { let s = m.q(1)?.to_fixed(digits(&m.q(0)?.trunc())?); m.give_text(&s) }),
    ("Num.integer?", "w", Pure, |m| { let r = m.q(0)?.is_int(); m.give_bool(r) }),
    ("Num.numerator", "w", Pure, |m| num1(m, |q| q.n.clone().into())),
    ("Num.denominator", "w", Pure, |m| num1(m, |q| q.d.clone().into())),
    ("#Num.trunc", "w", Pure, |m| num1(m, |q| q.trunc().into())),
    ("#Num.floor", "w", Pure, |m| num1(m, |q| q.floor().into())),
    ("#Num.ceil", "w", Pure, |m| num1(m, |q| q.ceil().into())),
    ("#Num.round", "w", Pure, |m| num1(m, |q| q.round(true).into())),
    ("#Num.round-away", "w", Pure, |m| num1(m, |q| q.round(false).into())),
    // Float
    ("#Float.add", "ww", Pure, |m| float2(m, |a, b| a + b)),
    ("#Float.sub", "ww", Pure, |m| float2(m, |a, b| a - b)),
    ("#Float.mul", "ww", Pure, |m| float2(m, |a, b| a * b)),
    ("#Float.div", "ww", Pure, |m| float2(m, |a, b| a / b)),
    ("#Float.mod", "ww", Pure, |m| float2(m, |a, b| { let q = b.abs(); a - q * (a / q).floor() })),
    ("#Float.pow", "ww", Pure, |m| float2(m, pow)),
    ("Math.pow", "ww", Pure, |m| float2(m, pow)),
    ("#Float.neg", "w", Pure, |m| { let x = m.f(0)?; m.give_bits(x.to_bits() ^ 1 << 63) }),
    ("#Float.abs", "w", Pure, |m| { let x = m.f(0)?; m.give_bits(x.to_bits() & !(1 << 63)) }),
    ("#Float.eq?", "ww", Pure, |m| float_test(m, |a, b| a == b)),
    ("#Float.lt?", "ww", Pure, |m| float_test(m, |a, b| a < b)),
    ("#Float.gt?", "ww", Pure, |m| float_test(m, |a, b| a > b)),
    ("#Float.le?", "ww", Pure, |m| float_test(m, |a, b| a <= b)),
    ("#Float.ge?", "ww", Pure, |m| float_test(m, |a, b| a >= b)),
    ("Float.total-compare", "ww", Pure, |m| { let o = m.f(0)?.total_cmp(&m.f(1)?); m.give_order(o) }),
    ("#Float.to-text", "w", Pure, |m| { let s = num::float_text(m.f(0)?); m.give_text(&s) }),
    ("#Float.inspect", "w", Pure, |m| { let s = num::float_inspect(m.f(0)?); m.give_text(&s) }),
    ("Float.to-fixed", "ww", Pure, float_to_fixed),
    ("Float.to-num", "w", Pure, |m| { let q = Q::of_f64(m.f(0)?); m.give_q(&q) }),
    ("#Float.nan", "", Pure, |m| m.give_float(f64::NAN)),
    ("#Float.inf", "", Pure, |m| m.give_float(f64::INFINITY)),
    ("#Math.pi", "", Pure, |m| m.give_float(std::f64::consts::PI)),
    ("#Math.e", "", Pure, |m| m.give_float(std::f64::consts::E)),
    // `libm`, so that every host gives the same result
    ("#Math.sqrt", "w", Pure, |m| float1(m, f64::sqrt)),
    ("#Math.exp", "w", Pure, |m| float1(m, libm::exp)),
    ("#Math.log", "w", Pure, |m| float1(m, libm::log)),
    ("#Math.sin", "w", Pure, |m| float1(m, libm::sin)),
    ("#Math.cos", "w", Pure, |m| float1(m, libm::cos)),
    ("#Math.tan", "w", Pure, |m| float1(m, libm::tan)),
    ("#Math.floor", "w", Pure, |m| float1(m, f64::floor)),
    ("#Math.ceil", "w", Pure, |m| float1(m, f64::ceil)),
    ("#Math.round", "w", Pure, |m| float1(m, f64::round_ties_even)),
    ("#Math.round-away", "w", Pure, |m| float1(m, f64::round)),
    // Text
    ("#Text.concat", "ww", Pure, |m| {
        let (mut s, end) = (m.s(0)?, m.s(1)?);
        room::add(&mut s, &end)?;
        m.give_text(&s)
    }),
    ("#Text.length", "w", Pure, |m| { let n = text::length(&m.s(0)?); m.give_count(n) }),
    ("#Text.eq?", "ww", Pure, |m| text_test(m, |a, b| a == b)),
    ("#Text.lt?", "ww", Pure, |m| text_test(m, |a, b| a < b)),
    ("#Text.gt?", "ww", Pure, |m| text_test(m, |a, b| a > b)),
    ("#Text.le?", "ww", Pure, |m| text_test(m, |a, b| a <= b)),
    ("#Text.ge?", "ww", Pure, |m| text_test(m, |a, b| a >= b)),
    ("#Text.compare", "ww", Pure, |m| { let o = m.s(0)?.cmp(&m.s(1)?); m.give_order(o) }),
    ("#Text.empty?", "w", Pure, |m| { let r = m.s(0)?.is_empty(); m.give_bool(r) }),
    ("#Text.quote", "w", Pure, io::quote),
    ("#Text.reverse", "w", Pure, |m| text1(m, |s| text::graphemes(s).rev().collect())),
    ("#inspect-field", "w", Pure, inspect_field),
    ("#Test.eq-reason", "www", Pure, |m| {
        let s = format!("{}: actual {}, expected {}", m.s(0)?, m.s(1)?, m.s(2)?);
        m.give_text(&s)
    }),
    ("Text.get", "ww", Pure, |m| {
        let (i, s) = (m.index(0)?, m.s(1)?);
        let g = i.and_then(|i| text::graphemes(&s).nth(i).map(String::from));
        m.give_maybe_text(g)
    }),
    ("Text.slice", "www", Pure, |m| {
        let (a, b, s) = (m.index(0)?, m.index(1)?, m.s(2)?);
        let at = text::bounds(&s);
        let r = match (a, b) {
            (Some(a), Some(b)) if a <= b && b < at.len() => Some(s[at[a] as usize..at[b] as usize].to_string()),
            _ => None,
        };
        m.give_maybe_text(r)
    }),
    ("Text.code-points", "w", Pure, |m| { let s = m.s(0)?; m.give_ints(s.chars().map(|c| c as i64)) }),
    ("Text.from-code-points", "e", Pure, from_code_points),
    ("Text.to-num", "w", Pure, |m| match num::literal(&m.s(0)?) {
        Literal::Num(q) => { let x = m.new_q(&q)?; m.give_ok(x) }
        Literal::TooBig => m.give_error("OutOfRange"),
        _ => m.give_error("InvalidNumber"),
    }),
    ("Text.join", "we", Pure, |m| { let s = m.join_texts(1, &m.s(0)?)?; m.give_text(&s) }),
    ("Text.split", "ww", Pure, |m| m.give_texts(text::split(&m.s(0)?, &m.s(1)?))),
    ("Text.lines", "w", Pure, |m| m.give_texts(text::lines(&m.s(0)?))),
    ("Text.words", "w", Pure, |m| m.give_texts(text::words(&m.s(0)?))),
    ("Text.graphemes", "w", Pure, |m| m.give_texts(text::graphemes(&m.s(0)?))),
    ("Text.trim", "w", Pure, |m| text1(m, |s| s.trim_matches(text::SPACE).to_string())),
    ("Text.trim-start", "w", Pure, |m| text1(m, |s| s.trim_start_matches(text::SPACE).to_string())),
    ("Text.trim-end", "w", Pure, |m| text1(m, |s| s.trim_end_matches(text::SPACE).to_string())),
    ("Text.upper", "w", Pure, |m| text1(m, text::upper)),
    ("Text.lower", "w", Pure, |m| text1(m, text::lower)),
    ("Text.starts-with?", "ww", Pure, |m| text_test(m, text::starts_with)),
    ("Text.ends-with?", "ww", Pure, |m| text_test(m, text::ends_with)),
    ("Text.contains?", "ww", Pure, |m| text_test(m, |p, s| text::index_of(p, s).is_some())),
    ("Text.index-of", "ww", Pure, |m| {
        let i = text::index_of(&m.s(0)?, &m.s(1)?).map(|i| m.new_int(i as i64)).transpose()?;
        m.give_maybe(i)
    }),
    ("Text.replace", "www", Pure, |m| {
        let (from, to, s) = (m.s(0)?, m.s(1)?, m.s(2)?);
        if from.is_empty() { return m.give_text(&s); }
        let mut r = String::new();
        for (i, part) in text::split(&from, &s).enumerate() {
            room::add(&mut r, if i > 0 { &to } else { "" })?;
            room::add(&mut r, part)?;
        }
        m.give_text(&r)
    }),
    ("Text.repeat", "ww", Pure, |m| {
        let (n, s) = (m.q(0)?.trunc(), m.s(1)?);
        if !n.is_positive() || s.is_empty() { return m.give_text(""); }
        match n.to_usize().and_then(|n| n.checked_mul(s.len())) {
            Some(size) if size <= room::MAX_BYTES => {
                room::check(size)?;
                m.give_text(&s.repeat(size / s.len()))
            }
            _ => out_of_memory(),
        }
    }),
    ("Text.pad-start", "www", Pure, |m| pad(m, |fill, s| fill + s)),
    ("Text.pad-end", "www", Pure, |m| pad(m, |fill, s| s.to_string() + &fill)),
    // Path
    ("Path.join", "ww", Pure, |m| text2(m, path::join)),
    ("Path.join-all", "e", Pure, |m| {
        let s = m.list_of_texts(0)?.iter().fold(String::new(), |a, b| path::join(&a, b));
        m.give_text(&s)
    }),
    ("Path.split", "w", Pure, |m| { let l = path::split(&m.short(0)?); m.give_texts(&l) }),
    ("Path.parent", "w", Pure, |m| { let r = path::parent(&m.s(0)?); m.give_maybe_text(r) }),
    ("Path.name", "w", Pure, |m| { let r = path::name(&m.s(0)?); m.give_maybe_text(r) }),
    ("Path.stem", "w", Pure, |m| { let r = path::stem(&m.s(0)?); m.give_maybe_text(r) }),
    ("Path.extension", "w", Pure, |m| { let r = path::extension(&m.s(0)?); m.give_maybe_text(r) }),
    ("Path.with-name", "ww", Pure, |m| text2(m, path::with_name)),
    ("Path.with-stem", "ww", Pure, |m| text2(m, path::with_stem)),
    ("Path.with-extension", "ww", Pure, |m| text2(m, path::with_extension)),
    ("Path.absolute?", "w", Pure, |m| { let r = path::absolute(&m.s(0)?); m.give_bool(r) }),
    ("Path.normalize", "w", Pure, |m| { let s = path::normalize(&m.short(0)?); m.give_text(&s) }),
    ("Path.relative-to", "ww", Pure, |m| { let r = path::relative_to(&m.short(0)?, &m.short(1)?); m.give_maybe_text(r) }),
    ("Path.under?", "ww", Pure, |m| text_test(m, |b, p| path::relative_to(b, p).is_some())),
    // Array
    ("Array.empty", "", Pure, |m| m.give_array(&[])),
    ("Array.of", "c", Pure, |m| { let xs = m.items(m.child(m.args, 0))?; m.give_array(&xs) }),
    ("Array.push", "lw", Pure, |m| {
        let mut xs = m.array(1)?;
        xs.push(m.child(m.args, 0));
        m.give_array(&xs)
    }),
    ("Array.get", "ww", Pure, |m| { let (i, xs) = (m.index(0)?, m.array(1)?); m.give_maybe(i.and_then(|i| xs.get(i).copied())) }),
    ("Array.set", "wlw", Pure, |m| {
        let (i, mut xs) = (m.index(0)?, m.array(2)?);
        let Some(i) = i.filter(|&i| i < xs.len()) else { return m.give_maybe(None) };
        xs[i] = m.child(m.args, 1);
        let a = m.new_array(&xs)?;
        m.give_maybe(Some(a))
    }),
    ("#Array.length", "w", Pure, |m| { let n = m.array(0)?.len(); m.give_count(n) }),
    ("#Array.to-list", "w", Pure, |m| { let xs = m.array(0)?; m.give_list(xs.into_iter()) }),
    // Bytes
    ("#Bytes.length", "w", Pure, |m| { let n = m.b(0)?.len(); m.give_count(n) }),
    ("Bytes.get", "ww", Pure, |m| {
        let x = m.index(0)?.and_then(|i| Some(*m.b(1).ok()?.get(i)?)).map(|x| m.new_int(x as i64)).transpose()?;
        m.give_maybe(x)
    }),
    ("Bytes.slice", "www", Pure, |m| {
        let (from, to, b) = (m.index(0)?, m.index(1)?, m.b(2)?);
        match from.zip(to).and_then(|(from, to)| b.get(from..to)) {
            Some(b) => { let b = m.new_bytes(b)?; m.give_maybe(Some(b)) }
            None => m.give_maybe(None),
        }
    }),
    ("#Bytes.concat", "ww", Pure, |m| {
        let (a, b) = (m.b(0)?, m.b(1)?);
        room::check(a.len() + b.len())?;
        m.give_bytes(&[a, b].concat())
    }),
    ("Bytes.of", "e", Pure, |m| {
        let mut b = Vec::new();
        for x in m.items(m.child(m.args, 0))? {
            b.push(m.num(x)?.trunc().mod_floor(&256.into()).to_u8().unwrap());
        }
        m.give_bytes(&b)
    }),
    ("Bytes.to-nums", "w", Pure, |m| { let b = m.b(0)?; m.give_ints(b.iter().map(|&x| x as i64)) }),
    ("Bytes.of-text", "w", Pure, io::bytes_of_text),
    ("Bytes.to-text", "w", Pure, |m| match String::from_utf8(m.b(0)?) {
        Ok(s) => { let t = m.new_text(&s)?; m.give_ok(t) }
        Err(_) => m.give_error("InvalidUtf8"),
    }),
    ("Bytes.to-hex", "w", Pure, |m| { let s: String = m.b(0)?.iter().map(|x| format!("{x:02x}")).collect(); m.give_text(&s) }),
    ("Bytes.of-hex", "w", Pure, |m| {
        let digits: Option<Vec<u8>> = m.s(0)?.chars().map(|c| Some(c.to_digit(16)? as u8)).collect();
        match digits.filter(|d| d.len() % 2 == 0) {
            Some(d) => { let b: Vec<_> = d.chunks(2).map(|c| c[0] * 16 + c[1]).collect(); let b = m.new_bytes(&b)?; m.give_ok(b) }
            None => m.give_error("InvalidNumber"),
        }
    }),
    ("#Bytes.eq?", "ww", Pure, |m| { let r = m.b(0)? == m.b(1)?; m.give_bool(r) }),
    ("#Bytes.compare", "ww", Pure, |m| { let o = m.b(0)?.cmp(&m.b(1)?); m.give_order(o) }),
    ("#Bytes.inspect", "w", Pure, |m| {
        let mut s = "Bytes.of [".to_string();
        for (i, x) in m.b(0)?.iter().enumerate() {
            room::add(&mut s, &if i > 0 { format!(" {x}") } else { x.to_string() })?;
        }
        room::add(&mut s, "]")?;
        m.give_text(&s)
    }),
    // List, Map, Set
    ("#List.back-info", "wc", Pure, |m| {
        let list = m.child(m.args, 1);
        let count = m.elements(list).count();
        let n = m.q(0)?.trunc().max(0.into()).to_usize().unwrap_or(usize::MAX);
        let mut last = list;
        for _ in n..count {
            last = m.child(last, 1);
        }
        let count = m.new_int(count as i64)?;
        m.give_pair(count, last)
    }),
    ("Map.empty", "", Pure, |m| { m.give(Val::Obj(m.consts.tip)); Ok(()) }),
    ("Set.empty", "", Pure, |m| { m.give(Val::Obj(m.consts.tip)); Ok(()) }),
    ("Map.singleton", "wl", Pure, |m| singleton(m, m.child(m.args, 1))),
    ("Set.singleton", "w", Pure, |m| singleton(m, m.consts.unit)),
    ("#Map.size", "w", Pure, |m| { let n = m.size(m.child(m.args, 0)); m.give_count(n as usize) }),
    ("#Set.size", "w", Pure, |m| { let n = m.size(m.child(m.args, 0)); m.give_count(n as usize) }),
    ("Map.to-pairs", "w", Pure, |m| {
        let mark = m.tmp.len();
        let mut acc = m.consts.nil;
        for (k, v) in m.entries()?.into_iter().rev() {
            let pair = m.con(m.known.pair, &[k, v])?;
            acc = m.con(m.known.cons, &[pair, acc])?;
            m.tmp.truncate(mark);
            m.tmp.push(acc);
        }
        m.give(Val::Obj(acc));
        Ok(())
    }),
    ("Map.keys", "w", Pure, |m| { let l = m.entries()?; m.give_list(l.iter().map(|e| e.0)) }),
    ("#Set.to-list", "w", Pure, |m| { let l = m.entries()?; m.give_list(l.iter().map(|e| e.0)) }),
    ("#Map.values", "w", Pure, |m| { let l = m.entries()?; m.give_list(l.iter().map(|e| e.1)) }),
    // evaluation order, randomness
    ("strict", "wl", Pure, |m| m.force_arg(1)),
    ("#strict", "wl", Pure, |m| m.force_arg(1)),
    ("strict-deep", "d", Pure, |m| m.force_arg(0)),
    ("Debug.trace", "wl", Pure, io::trace),
    ("Random.seed-of", "w", Pure, |m| {
        let n = m.q(0)?.trunc().mod_floor(&(BigInt::from(1) << 64));
        m.give_seed(rng::seed_of(n.to_u64().unwrap()))
    }),
    ("#Random.int", "www", Pure, |m| {
        let (a, b, s) = (m.q(0)?.trunc(), m.q(1)?.trunc(), m.seed(2)?);
        let (n, s) = rng::int(a, b, s);
        let (n, s) = (m.new_q(&n.into())?, m.new_seed(s)?);
        m.give_pair(n, s)
    }),
    ("#Random.float", "w", Pure, |m| {
        let (x, s) = rng::float(m.seed(0)?);
        let (x, s) = (m.new_float(x.to_bits())?, m.new_seed(s)?);
        m.give_pair(x, s)
    }),
    ("#Regex.pattern", "w", Pure, regex::text_of),
    ("#Regex.checked", "w", Pure, regex::checked),
    ("Regex.compile", "w", Pure, regex::compile),
    ("Regex.matches?", "ww", Pure, regex::matches),
    ("Regex.find", "ww", Pure, regex::find),
    ("Regex.find-all", "ww", Pure, regex::find_all),
    ("Regex.groups", "ww", Pure, regex::groups),
    ("Regex.named-groups", "ww", Pure, regex::named_groups),
    ("Regex.replace", "www", Pure, regex::replace),
    ("Regex.split", "ww", Pure, regex::split),
    // Json, Url, Time
    ("#Json.parse", "w", Pure, json::parse),
    ("#Json.write", "d", Pure, |m| json::write(m, false)),
    ("#Json.write-pretty", "d", Pure, |m| json::write(m, true)),
    ("#Json.of-float", "w", Pure, json::of_float),
    ("#Url.parse", "w", Pure, data::url_parse),
    ("#Url.write", "d", Pure, data::url_write),
    ("#Url.segments", "w", Pure, |m| { let l = url::segments(&m.short(0)?); m.give_texts(&l) }),
    ("#Url.encode", "w", Pure, |m| { let s = url::encode(&m.short(0)?); m.give_text(&s) }),
    ("#Url.decode", "w", Pure, data::url_decode),
    ("#Time.of-ms", "ww", Pure, data::time_of_ms),
    ("#Time.to-ms", "wd", Pure, data::time_to_ms),
    ("#Time.weekday", "d", Pure, data::weekday),
    ("#Time.parse-iso", "w", Pure, data::time_parse_iso),
    ("#Time.write-iso", "ww", Pure, |m| { let s = time::write_iso(&m.q(0)?, &m.q(1)?); m.give_text(&s) }),
    // computations
    ("#Eff.pure", "l", Pure, |m| computation(m, effect::PURE)),
    ("#Eff.then", "ll", Pure, |m| computation(m, effect::THEN)),
    ("#Io.all", "l", Pure, |m| computation(m, effect::ALL)),
    ("#Eff.add-io", "l", Pure, |m| m.force_arg(0)),
    ("Eff.run", "l", Pure, |m| { m.push_base(Host::None)?; m.push(Frame::Exec)?; m.force_arg(0) }),
    ("Test.run-io", "el", Pure, io::run_io),
    ("Io.print", "w", Stdio, io::print),
    ("Io.println", "w", Stdio, io::println),
    ("Io.eprint", "w", Stdio, io::eprint),
    ("Io.eprintln", "w", Stdio, io::eprintln),
    ("Io.read-line", "", Stdio, io::read_line),
    ("Io.read-all", "", Stdio, io::read_all),
    ("Io.read-all-bytes", "", Act, io::read_all_bytes),
    ("Io.args", "", Act, io::args),
    ("Io.exit", "w", Act, io::exit),
    ("#entry-failed", "w", Act, io::entry_failed),
    ("Io.env", "w", Act, io::env),
    ("Io.exists?", "w", Act, io::exists),
    ("Io.file?", "w", Act, io::is_file),
    ("Io.dir?", "w", Act, io::is_dir),
    ("Io.current-dir", "", Act, io::current_dir),
    ("Io.now", "", Act, io::now),
    ("Io.monotonic", "", Act, io::monotonic),
    ("Io.utc-offset", "", Act, io::utc_offset),
    ("#Io.sleep", "w", Act, io::sleep),
    ("#Io.seed", "", Act, io::seed),
    ("Io.read-file", "w", Fails, io::read_file),
    ("Io.read-bytes", "w", Fails, io::read_bytes),
    ("Io.write-file", "ww", Fails, io::write_file),
    ("Io.write-bytes", "ww", Fails, io::write_bytes),
    ("Io.remove-file", "w", Fails, io::remove_file),
    ("Io.make-dir", "w", Fails, io::make_dir),
    ("Io.list-dir", "w", Fails, io::list_dir),
    ("Io.real-path", "w", Fails, io::real_path),
    ("Io.glob", "w", Fails, io::glob),
    ("Io.run", "wew", Fails, io::run),
];

pub fn table() -> Vec<PrimInfo> {
    let info = |(name, args, class, call): &Row| {
        let mode = |c| ["l", "w", "c", "e", "d"].iter().position(|x| *x == c).unwrap() as u32;
        PrimInfo {
            name,
            arity: args.len() as u32,
            modes: args.split("").filter(|c| !c.is_empty()).enumerate().map(|(i, c)| mode(c) << (4 * i)).sum(),
            fast: match *name {
                "#Num.add" => Some(Fast::Add),
                "#Num.sub" => Some(Fast::Sub),
                "#Num.mul" => Some(Fast::Mul),
                "#Num.eq?" => Some(Fast::Eq),
                "#Num.lt?" => Some(Fast::Lt),
                "#Num.gt?" => Some(Fast::Gt),
                "#Num.le?" => Some(Fast::Le),
                "#Num.ge?" => Some(Fast::Ge),
                "#Num.compare" => Some(Fast::Compare),
                _ => None,
            },
            action: !matches!(class, Pure),
            fails: matches!(class, Fails),
            stdio: matches!(class, Stdio),
            key: 0,
            call: *call,
        }
    };
    TABLE.iter().map(info).collect()
}

pub fn arity(name: &str) -> Option<u32> {
    TABLE.iter().find(|r| r.0 == name).map(|r| r.1.len() as u32)
}

/// An object for a built-in that is not in the table: the parts of `(has ...)` values, whose names carry numbers,
/// or one that this version does not have yet.
pub fn dynamic(m: &mut Machine, name: &str, arity: u32) -> Result<Id, Box<Error>> {
    if let Some(k) = name.strip_prefix("#extern:") {
        return external::value_of(m, k.parse().unwrap());
    }
    let mut add = |arity, modes, call| {
        // the names of the built-ins that a program uses live as long as the process
        let info = PrimInfo { name: name.to_string().leak(), arity, modes, call, ..m.prims[RESUME] };
        m.prims.push(info);
        m.prims.len() as u32 - 1
    };
    let numbers = |s: &str| s.split(',').filter(|n| !n.is_empty()).map(|n| n.parse().unwrap()).collect::<Vec<i64>>();
    // `slots`: what the function knows before its arguments
    let (prim, slots) = if let Some(i) = name.strip_prefix("#has-get:") {
        let get = |m: &mut Machine| {
            let Val::Int(i) = m.arg(0) else { unreachable!() };
            let x = *m.array(1)?.get(i as usize).unwrap();
            m.force(x);
            Ok(())
        };
        (add(2, WHNF | WHNF << 4, get), numbers(i))
    } else if name.starts_with("#has-pack:") {
        let pack = |m: &mut Machine| {
            let xs: Vec<_> = (0..m.heap.len(m.args)).map(|i| m.child(m.args, i)).collect();
            m.give_array(&xs)
        };
        (add(arity, 0, pack), Vec::new())
    } else if let Some(ix) = name.strip_prefix("#has-narrow:") {
        let narrow = |m: &mut Machine| {
            let n = m.heap.len(m.args) - 1;
            let from = m.array(n)?;
            let mut xs = vec![from[0]];
            for i in 0..n {
                let Val::Int(i) = m.arg(i) else { unreachable!() };
                xs.push(from[i as usize]);
            }
            m.give_array(&xs)
        };
        let ix = numbers(ix);
        assert!(ix.len() < 8, "too many parts of a (has ...) value");
        (add(ix.len() as u32 + 1, WHNF << (4 * ix.len()), narrow), ix)
    } else {
        let p = add(arity.max(1), 0, |m| unsupported(m.prims[m.prim as usize].name));
        if arity == 0 {
            return m.delayed_call(p);
        }
        (p, Vec::new())
    };
    let f = m.alloc(kind::PRIM, prim, slots.len())?;
    m.tmp.push(f);
    for (i, n) in slots.into_iter().enumerate() {
        let n = m.new_int(n)?;
        m.heap.set(f, i, n as u64);
    }
    Ok(f)
}

impl Machine {
    /// A function that knows its first arguments, which are integers, or a computation if it needs no others.
    pub(crate) fn add_partial(&mut self, name: &str, arity: usize, action: bool, known: &[i64], call: fn(&mut Machine) -> Step) -> Result<Id, Box<Error>> {
        let key = self.key(name);
        // the names of the functions that a program declares live as long as the process
        let name = name.to_string().leak();
        let arity_with_known = (known.len() + arity) as u32;
        self.prims.push(PrimInfo { name, arity: arity_with_known, modes: 0, action, key, call, ..self.prims[RESUME] });
        let prim = self.prims.len() as u32 - 1;
        let is_computation = action && arity == 0;
        let (kind, aux) = if is_computation { (kind::IO, effect::ACT | prim << 8) } else { (kind::PRIM, prim) };
        let numbers: Vec<Id> = known.iter().map(|n| self.new_int(*n)).collect::<Result<_, _>>()?;
        let id = self.alloc(kind, aux, known.len())?;
        for (i, n) in numbers.into_iter().enumerate() {
            self.heap.set(id, i, n as u64);
        }
        Ok(self.keep(id))
    }
}

pub(crate) fn wrong<T>(what: &str) -> Result<T, Box<Error>> {
    fail_code("R0999", format!("internal error: not {what}"))
}


/// A number of fractional digits.
fn digits(n: &BigInt) -> Result<u32, Box<Error>> {
    match n.to_i64() {
        _ if n.is_negative() => Ok(0),
        Some(n) if n <= 100_000 => Ok(n as u32),
        _ => out_of_memory(),
    }
}

// ---------------- reading arguments and making results ----------------

impl Machine {
    pub(crate) fn child(&self, id: Id, i: usize) -> Id {
        self.heap.resolve(self.heap.slot(id, i))
    }

    /// The evaluated argument i.
    pub(crate) fn arg(&self, i: usize) -> Val {
        self.evaluated(self.heap.slot(self.args, i)).unwrap()
    }

    fn arg_of(&self, i: usize, kind: u8, what: &str) -> Result<Id, Box<Error>> {
        match self.arg(i) {
            Val::Obj(id) if self.heap.kind(id) == kind => Ok(id),
            _ => wrong(what),
        }
    }

    pub(crate) fn q_of(&self, v: Val) -> Option<Q> {
        if let Val::Obj(id) = v {
            if self.heap.kind(id) == kind::RATIO {
                let part = |i| self.big(self.evaluated(self.heap.slot(id, i)).unwrap()).unwrap();
                return Some(Q { n: part(0), d: part(1) });
            }
        }
        self.big(v).map(Q::from)
    }

    fn num(&self, id: Id) -> Result<Q, Box<Error>> {
        room::check(8 * self.heap.len(self.heap.resolve(id)))?;
        self.q_of(self.evaluated(id).unwrap()).map_or_else(|| wrong("a Num"), Ok)
    }

    pub(crate) fn q(&self, i: usize) -> Result<Q, Box<Error>> {
        self.num(self.heap.slot(self.args, i))
    }

    fn f(&self, i: usize) -> Result<f64, Box<Error>> {
        Ok(f64::from_bits(self.heap.word(self.arg_of(i, kind::FLOAT, "a Float")?, 0)))
    }

    pub(crate) fn str_of(&self, id: Id) -> String {
        String::from_utf8(self.heap.bytes(id)).expect("a text is UTF-8")
    }

    /// `str_of` for a text of any size.
    pub(crate) fn text_of(&self, id: Id) -> Result<String, Box<Error>> {
        room::check(8 * self.heap.len(id))?;
        Ok(self.str_of(id))
    }

    pub(crate) fn s(&self, i: usize) -> Result<String, Box<Error>> {
        self.text_of(self.arg_of(i, kind::TEXT, "a Text")?)
    }

    fn b(&self, i: usize) -> Result<Vec<u8>, Box<Error>> {
        let id = self.arg_of(i, kind::BYTES, "a Bytes")?;
        room::check(8 * self.heap.len(id))?;
        Ok(self.heap.bytes(id))
    }

    pub(crate) fn array(&self, i: usize) -> Result<Vec<Id>, Box<Error>> {
        let a = self.arg_of(i, kind::ARRAY, "an Array")?;
        room::check(8 * self.heap.len(a))?;
        Ok((0..self.heap.len(a)).map(|i| self.child(a, i)).collect())
    }

    fn seed(&self, i: usize) -> Result<rng::Seed, Box<Error>> {
        let s = self.arg_of(i, kind::SEED, "a Seed")?;
        Ok(std::array::from_fn(|i| self.heap.word(s, i)))
    }

    fn tag_of(&self, i: usize) -> Result<u16, Box<Error>> {
        Ok(self.heap.aux(self.arg_of(i, kind::CON, "a value built by a constructor")?) as u16)
    }

    /// A position: `None` if it is not an integer or cannot be one.
    fn index(&self, i: usize) -> Result<Option<usize>, Box<Error>> {
        Ok(match self.arg(i) {
            Val::Int(n) => usize::try_from(n).ok(),
            _ => self.q(i).map(|_| None)?,
        })
    }

    /// The elements of a list whose cells are evaluated.
    pub(crate) fn elements(&self, list: Id) -> impl Iterator<Item = Id> + '_ {
        let mut cell = self.heap.resolve(list);
        std::iter::from_fn(move || {
            if self.heap.len(cell) < 2 {
                return None;
            }
            let x = self.child(cell, 0);
            cell = self.child(cell, 1);
            Some(x)
        })
    }

    /// `elements` as a vector.
    pub(crate) fn items(&self, list: Id) -> Result<Vec<Id>, Box<Error>> {
        let mut out = Vec::new();
        if !room::grow(&mut out, self.elements(list).count(), 0) {
            return out_of_memory();
        }
        out.extend(self.elements(list));
        Ok(out)
    }

    fn text_in(&self, id: Id) -> Result<Id, Box<Error>> {
        if self.heap.kind(id) == kind::TEXT { Ok(id) } else { wrong("a Text") }
    }

    /// The texts of the list i with a text between them.
    pub(crate) fn join_texts(&self, i: usize, between: &str) -> Result<String, Box<Error>> {
        let mut out = String::new();
        for (n, id) in self.elements(self.child(self.args, i)).enumerate() {
            room::add(&mut out, if n > 0 { between } else { "" })?;
            room::add(&mut out, &self.text_of(self.text_in(id)?)?)?;
        }
        Ok(out)
    }

    /// A text whose parts become texts of their own, like the names in a path.
    fn short(&self, i: usize) -> Result<String, Box<Error>> {
        let s = self.s(i)?;
        room::check(16 * s.len())?;
        Ok(s)
    }

    pub(crate) fn list_of_texts(&self, i: usize) -> Result<Vec<String>, Box<Error>> {
        let items = self.items(self.child(self.args, i))?;
        // one text can be there many times, and a `String` takes more than its bytes
        room::check(items.iter().map(|id| 8 * self.heap.len(*id) + 16).sum())?;
        items.into_iter().map(|id| Ok(self.str_of(self.text_in(id)?))).collect()
    }

    fn keep(&mut self, id: Id) -> Id {
        self.tmp.push(id);
        id
    }

    pub(crate) fn built_in(&mut self, i: usize) -> Result<Id, Box<Error>> {
        if self.prims[i].arity > 0 {
            return self.alloc(kind::PRIM, i as u32, 0);
        }
        if self.prims[i].action {
            return self.alloc(kind::IO, effect::ACT | (i as u32) << 8, 0);
        }
        // a constant
        (self.prims[i].call)(self).unwrap();
        self.object(self.v)
    }

    /// A function that makes the computation of an operation, or the computation of one without arguments.
    pub(crate) fn operation(&mut self, key: u32, arity: u32) -> Result<Id, Box<Error>> {
        if arity == 0 {
            return self.alloc(kind::IO, effect::OP | key << 8, 0);
        }
        let make = |m: &mut Machine| {
            // the frame of arguments becomes the computation
            m.heap.set_kind(m.args, kind::IO);
            m.heap.set_aux(m.args, effect::OP | m.prims[m.prim as usize].key << 8);
            m.give(Val::Obj(m.args));
            Ok(())
        };
        let info = PrimInfo { name: "", arity, modes: 0, key, call: make, ..self.prims[RESUME] };
        self.prims.push(info);
        self.alloc(kind::PRIM, self.prims.len() as u32 - 1, 0)
    }

    // the objects that these make are kept until the built-in returns; their parts must be reachable

    pub(crate) fn object(&mut self, v: Val) -> Result<Id, Box<Error>> {
        match v {
            Val::Obj(id) => Ok(id),
            Val::Int(n) => self.new_int(n),
        }
    }

    pub(crate) fn new_int(&mut self, n: i64) -> Result<Id, Box<Error>> {
        let id = self.alloc(kind::INT, 0, 1)?;
        self.heap.set(id, 0, n as u64);
        Ok(self.keep(id))
    }

    pub(crate) fn int_object(&mut self, n: &BigInt) -> Result<Id, Box<Error>> {
        let v = self.integer(n)?;
        let id = self.object(v)?;
        Ok(self.keep(id))
    }

    pub(crate) fn new_q(&mut self, q: &Q) -> Result<Id, Box<Error>> {
        let n = self.int_object(&q.n)?;
        if q.is_int() {
            return Ok(n);
        }
        let d = self.int_object(&q.d)?;
        let id = self.alloc(kind::RATIO, 0, 2)?;
        self.heap.set(id, 0, n as u64);
        self.heap.set(id, 1, d as u64);
        Ok(self.keep(id))
    }

    pub(crate) fn new_float(&mut self, bits: u64) -> Result<Id, Box<Error>> {
        let id = self.alloc(kind::FLOAT, 0, 1)?;
        self.heap.set(id, 0, bits);
        Ok(self.keep(id))
    }

    fn new_block(&mut self, kind: u8, b: &[u8]) -> Result<Id, Box<Error>> {
        let slots = b.len().div_ceil(8);
        self.check_room(slots)?;
        let id = self.alloc(kind, b.len() as u32, slots)?;
        self.heap.set_bytes(id, b);
        Ok(self.keep(id))
    }

    pub(crate) fn new_text(&mut self, s: &str) -> Result<Id, Box<Error>> {
        self.new_block(kind::TEXT, s.as_bytes())
    }

    pub(crate) fn new_bytes(&mut self, b: &[u8]) -> Result<Id, Box<Error>> {
        self.new_block(kind::BYTES, b)
    }

    fn new_seed(&mut self, s: rng::Seed) -> Result<Id, Box<Error>> {
        let id = self.alloc(kind::SEED, 0, 4)?;
        for (i, w) in s.into_iter().enumerate() {
            self.heap.set(id, i, w);
        }
        Ok(self.keep(id))
    }

    pub(crate) fn new_array(&mut self, xs: &[Id]) -> Result<Id, Box<Error>> {
        self.check_room(xs.len())?;
        let id = self.alloc(kind::ARRAY, 0, xs.len())?;
        for (i, &x) in xs.iter().enumerate() {
            self.heap.set(id, i, x as u64);
        }
        Ok(self.keep(id))
    }

    pub(crate) fn con(&mut self, ctor: u32, fields: &[Id]) -> Result<Id, Box<Error>> {
        let id = self.alloc(kind::CON, ctor << 16 | self.ctors[ctor as usize].tag as u32, fields.len())?;
        for (i, &x) in fields.iter().enumerate() {
            self.heap.set(id, i, x as u64);
        }
        Ok(self.keep(id))
    }

    /// A constructor of the prelude by name.
    pub(crate) fn named(&mut self, name: &str, fields: &[Id]) -> Result<Id, Box<Error>> {
        self.con(self.prelude[name], fields)
    }

    pub(crate) fn list(&mut self, xs: &[Id]) -> Result<Id, Box<Error>> {
        self.list_onto(xs.iter().rev().copied(), self.consts.nil)
    }

    /// Put elements before a list, one after another. Only the finished list is kept.
    fn list_onto(&mut self, xs: impl Iterator<Item = Id>, mut list: Id) -> Result<Id, Box<Error>> {
        let mark = self.tmp.len();
        for x in xs {
            list = self.con(self.known.cons, &[x, list])?;
            self.tmp.truncate(mark);
            self.tmp.push(list);
        }
        Ok(list)
    }

    pub(crate) fn texts(&mut self, l: impl IntoIterator<Item: AsRef<str>>) -> Result<Id, Box<Error>> {
        self.new_list(l, |m, s| m.new_text(s.as_ref()))
    }

    /// A list of objects that are made one after another. The rest of the list is set later, so nothing has to hold
    /// all of them.
    fn new_list<T>(&mut self, l: impl IntoIterator<Item = T>, make: fn(&mut Machine, T) -> Result<Id, Box<Error>>) -> Result<Id, Box<Error>> {
        let mark = self.tmp.len();
        let (mut first, mut last) = (self.consts.nil, None);
        for part in l {
            let x = make(self, part)?;
            let cell = self.con(self.known.cons, &[x, self.consts.nil])?;
            match last {
                Some(last) => self.heap.set(last, 1, cell as u64),
                None => first = cell,
            }
            last = Some(cell);
            self.tmp.truncate(mark);
            self.tmp.push(first);
        }
        Ok(first)
    }

    fn give_object(&mut self, id: Id) -> Step {
        let v = self.evaluated(id).unwrap();
        self.give(v);
        Ok(())
    }

    /// Go on by evaluating an argument.
    pub(crate) fn force_arg(&mut self, i: usize) -> Step {
        self.force(self.heap.slot(self.args, i));
        Ok(())
    }

    pub(crate) fn give_q(&mut self, q: &Q) -> Step {
        let v = if q.is_int() { self.integer(&q.n)? } else { Val::Obj(self.new_q(q)?) };
        self.give(v);
        Ok(())
    }

    fn give_count(&mut self, n: usize) -> Step {
        self.give(Val::Int(n as i64));
        Ok(())
    }

    fn give_float(&mut self, x: f64) -> Step {
        // every nan is the same one; only `~` and `abs` change its sign. The test is on integers: the optimizer takes
        // `if x.is_nan() { NAN } else { x }` for x, which has the sign that the processor chose
        let bits = x.to_bits();
        self.give_bits(if bits << 1 > 0x7ff0_0000_0000_0000 << 1 { 0x7ff8_0000_0000_0000 } else { bits })
    }

    fn give_bits(&mut self, bits: u64) -> Step {
        let id = self.new_float(bits)?;
        self.give_object(id)
    }

    pub(crate) fn give_bool(&mut self, b: bool) -> Step {
        self.give(self.bool(b));
        Ok(())
    }

    fn give_order(&mut self, o: Ordering) -> Step {
        self.give(self.order(o));
        Ok(())
    }

    pub(crate) fn give_unit(&mut self) -> Step {
        self.give_object(self.consts.unit)
    }

    pub(crate) fn give_text(&mut self, s: &str) -> Step {
        let id = self.new_text(s)?;
        self.give_object(id)
    }

    pub(crate) fn give_bytes(&mut self, b: &[u8]) -> Step {
        let id = self.new_bytes(b)?;
        self.give_object(id)
    }

    pub(crate) fn give_seed(&mut self, s: rng::Seed) -> Step {
        let id = self.new_seed(s)?;
        self.give_object(id)
    }

    fn give_array(&mut self, xs: &[Id]) -> Step {
        let id = self.new_array(xs)?;
        self.give_object(id)
    }

    fn give_list(&mut self, xs: impl DoubleEndedIterator<Item = Id>) -> Step {
        let id = self.list_onto(xs.rev(), self.consts.nil)?;
        self.give_object(id)
    }

    pub(crate) fn give_texts(&mut self, l: impl IntoIterator<Item: AsRef<str>>) -> Step {
        let id = self.texts(l)?;
        self.give_object(id)
    }

    fn give_ints(&mut self, ns: impl Iterator<Item = i64>) -> Step {
        let list = self.new_list(ns, |m, n| m.new_int(n))?;
        self.give_object(list)
    }

    pub(crate) fn give_maybe(&mut self, x: Option<Id>) -> Step {
        let id = match x {
            Some(x) => self.con(self.known.some, &[x])?,
            None => self.consts.none,
        };
        self.give_object(id)
    }

    pub(crate) fn give_maybe_text(&mut self, s: Option<String>) -> Step {
        let t = s.map(|s| self.new_text(&s)).transpose()?;
        self.give_maybe(t)
    }

    fn give_pair(&mut self, a: Id, b: Id) -> Step {
        let id = self.con(self.known.pair, &[a, b])?;
        self.give_object(id)
    }

    fn give_ok(&mut self, x: Id) -> Step {
        let id = self.con(self.known.ok, &[x])?;
        self.give_object(id)
    }

    /// `Err` with an error of the prelude without fields.
    fn give_error(&mut self, name: &str) -> Step {
        let e = self.named(name, &[])?;
        let id = self.con(self.known.err, &[e])?;
        self.give_object(id)
    }

    /// `Err` with an error of the prelude that has a text.
    fn give_error_text(&mut self, name: &str, text: &str) -> Step {
        let t = self.new_text(text)?;
        let e = self.named(name, &[t])?;
        let id = self.con(self.known.err, &[e])?;
        self.give_object(id)
    }

    // ---------------- trees ----------------

    fn size(&self, t: Id) -> u32 {
        self.heap.aux(t)
    }

    /// A tree from its parts, which must be reachable.
    fn node(&mut self, k: Id, v: Id, l: Id, r: Id) -> Result<Id, Box<Error>> {
        let id = self.alloc(kind::TREE, 1 + self.size(l) + self.size(r), 4)?;
        for (i, x) in [k, v, l, r].into_iter().enumerate() {
            self.heap.set(id, i, x as u64);
        }
        Ok(self.keep(id))
    }

    /// The key, the value and the subtrees of a node, or four arguments.
    fn parts(&self, t: Id) -> [Id; 4] {
        [0, 1, 2, 3].map(|i| self.child(t, i))
    }

    /// A tree from its parts, one of whose subtrees may have become too large (weight-balanced trees with delta 3 and
    /// ratio 2).
    fn balanced(&mut self, [k, v, l, r]: [Id; 4]) -> Result<Id, Box<Error>> {
        let (sl, sr) = (self.size(l), self.size(r));
        if sl + sr <= 1 || sr <= 3 * sl && sl <= 3 * sr {
            return self.node(k, v, l, r);
        }
        if sr > sl {
            let [rk, rv, rl, rr] = self.parts(r);
            if self.size(rl) < 2 * self.size(rr) {
                let a = self.node(k, v, l, rl)?;
                return self.node(rk, rv, a, rr);
            }
            let [mk, mv, ml, mr] = self.parts(rl);
            let a = self.node(k, v, l, ml)?;
            let b = self.node(rk, rv, mr, rr)?;
            self.node(mk, mv, a, b)
        } else {
            let [lk, lv, ll, lr] = self.parts(l);
            if self.size(lr) < 2 * self.size(ll) {
                let a = self.node(k, v, lr, r)?;
                return self.node(lk, lv, ll, a);
            }
            let [mk, mv, ml, mr] = self.parts(lr);
            let a = self.node(lk, lv, ll, ml)?;
            let b = self.node(k, v, mr, r)?;
            self.node(mk, mv, a, b)
        }
    }

    /// A map from pairs whose keys rise. The keys and the values must be reachable.
    fn map_of_sorted(&mut self, pairs: &[(Id, Id)]) -> Result<Id, Box<Error>> {
        // the tree of a range has the middle as its root; the trees below a node are made before it
        enum Work {
            Range(usize, usize),
            Join(usize),
        }
        let kept = self.tmp.len();
        let mut work = vec![Work::Range(0, pairs.len())];
        let mut done: Vec<Id> = Vec::new();
        while let Some(w) = work.pop() {
            match w {
                Work::Range(lo, hi) if lo >= hi => {
                    done.push(self.consts.tip);
                    self.tmp.push(self.consts.tip);
                }
                Work::Range(lo, hi) => {
                    let mid = (lo + hi) / 2;
                    work.extend([Work::Join(mid), Work::Range(mid + 1, hi), Work::Range(lo, mid)]);
                }
                Work::Join(mid) => {
                    let (r, l) = (done.pop().unwrap(), done.pop().unwrap());
                    let t = self.node(pairs[mid].0, pairs[mid].1, l, r)?;
                    // after what was kept before, `tmp` holds what `done` holds
                    self.tmp.truncate(kept + done.len());
                    self.tmp.push(t);
                    done.push(t);
                }
            }
        }
        Ok(done[0])
    }

    /// The keys and values of the tree in the first argument, in order.
    fn entries(&self) -> Result<Vec<(Id, Id)>, Box<Error>> {
        self.entries_of(self.child(self.args, 0))
    }

    fn entries_of(&self, mut t: Id) -> Result<Vec<(Id, Id)>, Box<Error>> {
        let (mut out, mut open) = (Vec::new(), Vec::new());
        if !room::grow(&mut out, self.size(t) as usize, 0) {
            return out_of_memory();
        }
        loop {
            while self.heap.len(t) > 0 {
                open.push(t);
                t = self.child(t, 2);
            }
            let Some(n) = open.pop() else { return Ok(out) };
            out.push((self.child(n, 0), self.child(n, 1)));
            t = self.child(n, 3);
        }
    }
}

// ---------------- built-ins ----------------

/// Adds the escaped form of a text of any length.
fn add_escaped(out: &mut String, s: &str, escape: fn(&str) -> String) -> Step {
    room::pieces(s).try_for_each(|piece| room::add(out, &escape(piece)))
}

/// The frame of arguments becomes a computation.
fn computation(m: &mut Machine, what: u32) -> Step {
    m.heap.set_kind(m.args, kind::IO);
    m.heap.set_aux(m.args, what);
    m.give(Val::Obj(m.args));
    Ok(())
}

fn num1(m: &mut Machine, f: fn(&Q) -> Q) -> Step {
    let q = f(&m.q(0)?);
    m.give_q(&q)
}

fn num2(m: &mut Machine, f: fn(&Q, &Q) -> Q) -> Step {
    let (a, b) = (m.q(0)?, m.q(1)?);
    room::check(a.size() + b.size())?;
    m.give_q(&f(&a, &b))
}

fn num_test(m: &mut Machine, f: fn(Ordering) -> bool) -> Step {
    let r = f(m.q(0)?.compare(&m.q(1)?));
    m.give_bool(r)
}

fn checked(m: &mut Machine, f: fn(&Q, &Q) -> Q) -> Step {
    let (a, b) = (m.q(0)?, m.q(1)?);
    if b.is_zero() {
        return m.give_error("DivisionByZero");
    }
    let x = m.new_q(&f(&a, &b))?;
    m.give_ok(x)
}

fn float1(m: &mut Machine, f: fn(f64) -> f64) -> Step {
    let x = f(m.f(0)?);
    m.give_float(x)
}

fn float2(m: &mut Machine, f: fn(f64, f64) -> f64) -> Step {
    let x = f(m.f(0)?, m.f(1)?);
    m.give_float(x)
}

fn float_test(m: &mut Machine, f: fn(f64, f64) -> bool) -> Step {
    let r = f(m.f(0)?, m.f(1)?);
    m.give_bool(r)
}

/// As `Math.pow` of Java, which differs from C for a base of 1 or -1.
fn pow(a: f64, b: f64) -> f64 {
    if b.is_nan() || a.abs() == 1.0 && b.is_infinite() { f64::NAN } else { libm::pow(a, b) }
}

fn float_to_fixed(m: &mut Machine) -> Step {
    let (n, x) = (m.q(0)?.trunc(), m.f(1)?);
    if !x.is_finite() {
        return m.give_text(&num::float_text(x));
    }
    let s = Q::of_f64(x.abs()).to_fixed(digits(&n)?);
    let minus = x < 0.0 && s.contains(|c| ('1'..='9').contains(&c));
    m.give_text(&if minus { format!("-{s}") } else { s })
}

fn text1(m: &mut Machine, f: fn(&str) -> String) -> Step {
    let s = f(&m.s(0)?);
    m.give_text(&s)
}

fn text2(m: &mut Machine, f: fn(&str, &str) -> String) -> Step {
    let s = f(&m.s(0)?, &m.s(1)?);
    m.give_text(&s)
}

fn text_test(m: &mut Machine, f: fn(&str, &str) -> bool) -> Step {
    let r = f(&m.s(0)?, &m.s(1)?);
    m.give_bool(r)
}

fn pad(m: &mut Machine, f: fn(String, &str) -> String) -> Step {
    let (width, fill, s) = (m.q(0)?.trunc(), m.s(1)?, m.s(2)?);
    let missing = width - text::length(&s);
    if !missing.is_positive() || fill.is_empty() {
        return m.give_text(&s);
    }
    match missing.to_usize().filter(|&n| n <= room::MAX_BYTES) {
        Some(n) => {
            room::check((n / text::length(&fill) + 1).saturating_mul(fill.len()))?;
            m.give_text(&f(text::padding(n, &fill), &s))
        }
        None => out_of_memory(),
    }
}

fn from_code_points(m: &mut Machine) -> Step {
    let char_of = |id| match m.evaluated(id) {
        Some(Val::Int(n)) => u32::try_from(n).ok().and_then(char::from_u32),
        _ => None,
    };
    let mut s = Some(String::new());
    for id in m.elements(m.child(m.args, 0)) {
        let (Some(text), Some(c)) = (&mut s, char_of(id)) else {
            s = None;
            break;
        };
        room::lengthen(text, 4)?;
        text.push(c);
    }
    match s {
        Some(s) => {
            let t = m.new_text(&s)?;
            m.give_ok(t)
        }
        None => m.give_error("OutOfRange"),
    }
}

fn inspect_field(m: &mut Machine) -> Step {
    let s = m.s(0)?;
    let alone = s.is_empty() || text::is_one_atom(&s).unwrap_or_else(|| lexer::is_one_atom(&s));
    m.give_text(&if alone { s } else { format!("({s})") })
}

fn singletons(m: &mut Machine) -> Step {
    let mark = m.tmp.len();
    let mut all = m.consts.nil;
    for x in m.items(m.child(m.args, 0))?.into_iter().rev() {
        let one = m.con(m.known.cons, &[x, m.consts.nil])?;
        all = m.con(m.known.cons, &[one, all])?;
        m.tmp.truncate(mark);
        m.tmp.push(all);
    }
    m.give_object(all)
}

fn prepend_reversed(m: &mut Machine) -> Step {
    let xs = m.items(m.child(m.args, 0))?;
    let id = m.list_onto(xs.into_iter(), m.child(m.args, 1))?;
    m.give_object(id)
}

fn singleton(m: &mut Machine, v: Id) -> Step {
    let t = m.node(m.child(m.args, 0), v, m.consts.tip, m.consts.tip)?;
    m.give_object(t)
}

/// A map from pairs whose keys fall.
fn map_of_reversed(m: &mut Machine) -> Step {
    let items = m.items(m.child(m.args, 0))?;
    let mut pairs = Vec::new();
    if !room::grow(&mut pairs, items.len(), 0) {
        return out_of_memory();
    }
    pairs.extend(items.into_iter().map(|p| (m.child(p, 0), m.child(p, 1))));
    pairs.reverse();
    let t = m.map_of_sorted(&pairs)?;
    m.give_object(t)
}
