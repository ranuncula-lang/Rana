//! Exact fractions (`eval/Num.scala`), number literals (`syntax/NumLit.scala`) and the text of a Float
//! (`FloatV.repr`). The machine computes with i64 itself and comes here for everything else.

use crate::room;
use num_bigint::{BigInt, Sign};
use num_integer::Integer;
use num_traits::{One, Pow, Signed, ToPrimitive, Zero};
use std::cmp::Ordering;

/// n / d, reduced, d > 0.
#[derive(Clone, Debug, PartialEq)]
pub struct Q {
    pub n: BigInt,
    pub d: BigInt,
}

pub fn pow10(k: u32) -> BigInt {
    BigInt::from(10).pow(k)
}

impl From<BigInt> for Q {
    fn from(n: BigInt) -> Q {
        Q { n, d: BigInt::one() }
    }
}

impl From<i64> for Q {
    fn from(n: i64) -> Q {
        BigInt::from(n).into()
    }
}

impl Q {
    /// d is not 0.
    pub fn new(mut n: BigInt, mut d: BigInt) -> Q {
        if d.is_negative() {
            (n, d) = (-n, -d);
        }
        if d.is_one() {
            // the time of `gcd` grows with the square of the length
            return Q { n, d };
        }
        // the division makes a small n and a large d fast
        let g = if n.is_zero() { d.clone() } else { n.gcd(&(&d % &n)) };
        if !g.is_one() {
            (n, d) = (n / &g, d / &g);
        }
        Q { n, d }
    }

    /// The number written as `12` or `-1/3`.
    pub fn exact(s: &str) -> Option<Q> {
        let (n, d) = s.split_once('/').unwrap_or((s, "1"));
        Some(Q::new(n.parse().ok()?, d.parse().ok()?))
    }

    /// The text that `exact` reads.
    pub fn exact_text(&self) -> String {
        if self.is_int() { self.n.to_string() } else { format!("{}/{}", self.n, self.d) }
    }

    /// How many bytes the number takes.
    pub fn size(&self) -> usize {
        usize::try_from((self.n.bits() + self.d.bits()) / 8).unwrap_or(usize::MAX)
    }

    pub fn is_int(&self) -> bool {
        self.d.is_one()
    }

    pub fn is_zero(&self) -> bool {
        self.n.is_zero()
    }

    pub fn neg(&self) -> Q {
        Q { n: -&self.n, d: self.d.clone() }
    }

    pub fn abs(&self) -> Q {
        Q { n: self.n.abs(), d: self.d.clone() }
    }

    pub fn add(&self, o: &Q) -> Q {
        Q::new(&self.n * &o.d + &o.n * &self.d, &self.d * &o.d)
    }

    pub fn sub(&self, o: &Q) -> Q {
        self.add(&o.neg())
    }

    pub fn mul(&self, o: &Q) -> Q {
        Q::new(&self.n * &o.n, &self.d * &o.d)
    }

    /// Division by 0 gives 0.
    pub fn div(&self, o: &Q) -> Q {
        if o.is_zero() { 0.into() } else { Q::new(&self.n * &o.d, &self.d * &o.n) }
    }

    pub fn compare(&self, o: &Q) -> Ordering {
        (&self.n * &o.d).cmp(&(&o.n * &self.d))
    }

    pub fn floor(&self) -> BigInt {
        self.n.div_floor(&self.d)
    }

    pub fn ceil(&self) -> BigInt {
        -(-&self.n).div_floor(&self.d)
    }

    pub fn trunc(&self) -> BigInt {
        &self.n / &self.d
    }

    /// `even`: a half goes to the even neighbour, else away from 0.
    pub fn round(&self, even: bool) -> BigInt {
        let f = self.floor();
        let up = match (&self.n - &f * &self.d).cmp(&(&self.d - (&self.n - &f * &self.d))) {
            Ordering::Less => false,
            Ordering::Greater => true,
            Ordering::Equal if even => f.is_odd(),
            Ordering::Equal => self.n.is_positive(),
        };
        if up { f + 1 } else { f }
    }

    /// Euclidean division (o is not 0): the quotient is an integer, 0 <= remainder < |o|.
    pub fn div_euclid(&self, o: &Q) -> (Q, Q) {
        let mut q = self.div(&o.abs()).floor();
        if o.n.is_negative() {
            q = -q;
        }
        let q = Q::from(q);
        let r = self.sub(&o.mul(&q));
        (q, r)
    }

    /// `None` when the result would be too large. A negative power of 0 is 0.
    pub fn pow(&self, e: &BigInt) -> Option<Q> {
        if e.is_zero() || *self == 1.into() {
            return Some(1.into());
        }
        if self.is_zero() {
            return Some(0.into());
        }
        if *self == (-1).into() {
            return Some(if e.is_even() { 1.into() } else { self.clone() });
        }
        let k = e.abs().to_u32().filter(|&k| k <= i32::MAX as u32)?;
        let bits = (self.n.bits() + self.d.bits()).checked_mul(k as u64).filter(|&bits| bits <= 1 << 31)?;
        room::check((bits / 8) as usize).ok()?;
        let (n, d) = (Pow::pow(&self.n, k), Pow::pow(&self.d, k));
        Some(if e.is_negative() { Q::new(d, n) } else { Q { n, d } })
    }

    /// Integers, finite decimals (0.25), otherwise n/d.
    pub fn show(&self) -> String {
        if self.is_int() {
            return self.n.to_string();
        }
        match self.decimal() {
            Some((scaled, places)) => point(&scaled, places),
            None => format!("{}/{}", self.n, self.d),
        }
    }

    /// n and k if the number is n / 10^k, with the smallest k.
    pub fn decimal(&self) -> Option<(BigInt, usize)> {
        let twos = self.d.trailing_zeros().unwrap_or(0);
        let mut rest = &self.d >> twos;
        let mut fives = 0;
        // strip powers of 5 by squaring, so that a large power is fast
        let mut powers = vec![(1u64, BigInt::from(5))];
        while (&rest % &powers.last().unwrap().1).is_zero() {
            let (e, p) = powers.last().unwrap();
            rest /= p;
            fives += e;
            let next = (2 * e, p * p);
            powers.push(next);
        }
        for (e, p) in powers.iter().rev() {
            if (&rest % p).is_zero() {
                rest /= p;
                fives += e;
            }
        }
        if !rest.is_one() {
            return None;
        }
        let k = twos.max(fives) as usize;
        let scaled = if twos >= fives { &self.n * BigInt::from(5).pow((twos - fives) as u32) } else { &self.n << (fives - twos) };
        Some((scaled, k))
    }

    /// Decimal with n fractional digits (ties to even).
    pub fn to_fixed(&self, n: u32) -> String {
        let scaled = Q::new(&self.n * pow10(n), self.d.clone()).round(true);
        if n == 0 { scaled.to_string() } else { point(&scaled, n as usize) }
    }

    /// The nearest Float (ties to even); infinity when out of range.
    pub fn to_f64(&self) -> f64 {
        if self.is_int() {
            return self.n.to_f64().unwrap();
        }
        let a = self.n.abs();
        // the smallest exponent of a Float is -1074
        let shift = (64 - (a.bits() as i64 - self.d.bits() as i64)).min(1074);
        let (x, y) = if shift >= 0 { (a << shift, self.d.clone()) } else { (a, &self.d << -shift) };
        let (q, r) = x.div_rem(&y);
        let f = if q.bits() <= 53 {
            // subnormal, or just above: round to a multiple of 2^-1074
            scale(Q { n: x, d: y }.round(true).to_f64().unwrap(), -1074)
        } else {
            // one more bit says whether there is a rest
            let q: BigInt = (q << 1) + if r.is_zero() { 0 } else { 1 };
            scale(q.to_f64().unwrap(), -shift as i32 - 1)
        };
        if self.n.is_negative() { -f } else { f }
    }

    /// The exact value of a finite Float; nan and infinity give 0.
    pub fn of_f64(f: f64) -> Q {
        if !f.is_finite() {
            return 0.into();
        }
        let bits = f.to_bits();
        let e = (bits >> 52 & 0x7ff) as i64;
        let m = bits & ((1 << 52) - 1) | if e > 0 { 1 << 52 } else { 0 };
        let m = BigInt::from(if f < 0.0 { -(m as i64) } else { m as i64 });
        let shift = e.max(1) - 1075;
        if shift >= 0 { (m << shift).into() } else { Q::new(m, BigInt::one() << -shift) }
    }
}

/// x * 2^k without rounding twice.
fn scale(x: f64, k: i32) -> f64 {
    libm::scalbn(x, k)
}

/// The digits of n with a point before the last k (k > 0).
fn point(n: &BigInt, k: usize) -> String {
    let digits = format!("{:0>1$}", n.magnitude().to_string(), k + 1);
    let (a, b) = digits.split_at(digits.len() - k);
    format!("{}{a}.{b}", if n.sign() == Sign::Minus { "-" } else { "" })
}

/// The fewest digits that read back as x, as `1.25e3`. Of two that are equally near, the even one.
fn shortest(x: f64) -> String {
    let s = format!("{x:e}");
    let (digits, exp) = s.split_once('e').unwrap();
    let last = digits.as_bytes()[digits.len() - 1];
    if last % 2 == 0 {
        return s;
    }
    // x lies between this number and the one below exactly if its next digit is a 5 and the last one
    let below = format!("{}{}", &digits[..digits.len() - 1], (last - 1) as char);
    let half = format!("{below}{}5", if below.contains('.') { "" } else { "." });
    let count = half.split_once('.').unwrap().1.len();
    let more = count + 30;
    if format!("{x:.count$e}") != format!("{half}e{exp}") || format!("{x:.more$e}") != format!("{half}{:030}e{exp}", 0) {
        return s;
    }
    let below = format!("{below}e{exp}");
    if below.parse() == Ok(x) { below } else { s }
}

/// The fewest digits that read back as x: decimal, or with an exponent from 1e21 on and below 1e-7.
pub fn float_text(x: f64) -> String {
    if x.is_nan() {
        return "nan".to_string();
    }
    if x.is_infinite() {
        return if x > 0.0 { "inf" } else { "-inf" }.to_string();
    }
    if x.is_sign_negative() {
        return format!("-{}", float_text(-x));
    }
    if x == 0.0 {
        return "0.0".to_string();
    }
    let s = shortest(x);
    let (digits, exp) = s.split_once('e').unwrap();
    let digits = digits.replace('.', "");
    let exp: i32 = exp.parse().unwrap();
    if !(1e-7..1e21).contains(&x) {
        let rest = if digits.len() == 1 { "0" } else { &digits[1..] };
        return format!("{}.{rest}e{exp}", &digits[..1]);
    }
    if exp < 0 {
        return format!("0.{}{digits}", "0".repeat((-exp - 1) as usize));
    }
    let whole = exp as usize + 1;
    if digits.len() > whole {
        format!("{}.{}", &digits[..whole], &digits[whole..])
    } else {
        format!("{digits}{}.0", "0".repeat(whole - digits.len()))
    }
}

/// A Float as the Scala version writes it in some messages: with an exponent `E` from 1e7 on and below 1e-3.
pub fn float_plain(x: f64) -> String {
    if x == 0.0 || (1e-3..1e7).contains(&x.abs()) || !x.is_finite() {
        return float_text(x);
    }
    let s = shortest(x);
    let (digits, exp) = s.split_once('e').unwrap();
    let point = if digits.contains('.') { "" } else { ".0" };
    format!("{digits}{point}E{exp}")
}

/// A Float as the program writes it.
pub fn float_inspect(x: f64) -> String {
    if x.is_nan() {
        "Float.nan".to_string()
    } else if x == f64::INFINITY {
        "Float.inf".to_string()
    } else if x == f64::NEG_INFINITY {
        "(~ Float.inf)".to_string()
    } else {
        float_text(x) + "f"
    }
}

/// What a text is as a number literal.
#[derive(Debug, PartialEq)]
pub enum Literal {
    Num(Q),
    Float(f64),
    TooBig,
    ZeroDenominator,
    Bad,
}

pub const MAX_EXPONENT: u32 = 10000;

/// Digits with single `_` between them from the start of s: the digits and the rest.
fn digits(s: &str, radix: u32) -> Option<(String, &str)> {
    let b = s.as_bytes();
    let digit = |i: usize| b.get(i).is_some_and(|c| (*c as char).is_digit(radix));
    let (mut out, mut i) = (String::new(), 0);
    loop {
        if digit(i) {
            out.push(b[i] as char);
            i += 1;
        } else if i > 0 && b.get(i) == Some(&b'_') && digit(i + 1) {
            i += 1;
        } else {
            return if i == 0 { None } else { Some((out, &s[i..])) };
        }
    }
}

pub fn literal(s: &str) -> Literal {
    parse(s).unwrap_or(Literal::Bad)
}

fn parse(s: &str) -> Option<Literal> {
    let (neg, s) = match s.strip_prefix(['~', '-']) {
        Some(r) => (true, r),
        None => (false, s),
    };
    let num = |q: Q| Some(Literal::Num(if neg { q.neg() } else { q }));
    for (prefix, radix) in [("0x", 16), ("0b", 2)] {
        if let Some(r) = s.strip_prefix(prefix) {
            let (d, rest) = digits(r, radix)?;
            return if rest.is_empty() { num(BigInt::parse_bytes(d.as_bytes(), radix)?.into()) } else { None };
        }
    }
    let (whole, mut rest) = digits(s, 10)?;
    if let Some(r) = rest.strip_prefix('/') {
        let (den, end) = digits(r, 10)?;
        let den: BigInt = den.parse().ok()?;
        return match end {
            "" if den.is_zero() => Some(Literal::ZeroDenominator),
            "" => num(Q::new(whole.parse().ok()?, den)),
            _ => None,
        };
    }
    let mut fraction = String::new();
    if let Some(r) = rest.strip_prefix('.') {
        (fraction, rest) = digits(r, 10)?;
    }
    let mut exponent = BigInt::zero();
    if let Some(r) = rest.strip_prefix('e') {
        let (minus, r) = match r.strip_prefix('-') {
            Some(r) => (true, r),
            None => (false, r),
        };
        let (e, r) = digits(r, 10)?;
        exponent = e.parse().ok()?;
        if minus {
            exponent = -exponent;
        }
        rest = r;
    }
    match rest {
        "" => {}
        "f" => {
            let x: f64 = format!("{whole}.{fraction}e{exponent}").parse().ok()?;
            return Some(Literal::Float(if neg { -x } else { x }));
        }
        _ => return None,
    }
    let mantissa: BigInt = (whole + &fraction).parse().ok()?;
    if mantissa.is_zero() {
        return Some(Literal::Num(0.into()));
    }
    if exponent.abs() > MAX_EXPONENT.into() {
        return Some(Literal::TooBig);
    }
    let e = exponent.to_i64()? - fraction.len() as i64;
    let power = pow10(e.unsigned_abs() as u32);
    num(if e >= 0 { (mantissa * power).into() } else { Q::new(mantissa, power) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn q(s: &str) -> Q {
        match literal(s) {
            Literal::Num(q) => q,
            l => panic!("{s}: {l:?}"),
        }
    }

    #[test]
    fn of_two_equally_near_texts_of_a_float_the_even_one() {
        for (x, text) in [(74505162.0 / 32768.0, "2273.7171020507812"), (9007199254740993.0, "9007199254740992.0"), (0.3, "0.3"), (1.1, "1.1")] {
            assert_eq!(float_text(x), text);
        }
    }

    #[test]
    fn literals_and_their_text() {
        for (s, shown) in [
            ("1_000", "1000"), ("~5", "-5"), ("0xff", "255"), ("-0b101", "-5"), ("6/4", "1.5"), ("1/3", "1/3"),
            ("0.250", "0.25"), ("12e2", "1200"), ("125e-3", "0.125"), ("-1/40", "-0.025"), ("0e99999", "0"),
        ] {
            assert_eq!(q(s).show(), shown, "{s}");
        }
        for s in ["", "-", "1_", "_1", "1__0", "1.", "1e", "0x", "1x", "1.5/2", " 1"] {
            assert_eq!(literal(s), Literal::Bad, "{s}");
        }
        assert_eq!((literal("1.5f"), literal("1e10001")), (Literal::Float(1.5), Literal::TooBig));
        assert_eq!((literal("-1_2e1f"), literal("1/0")), (Literal::Float(-120.0), Literal::ZeroDenominator));
        assert_eq!(Q::new(1.into(), pow10(300)).show(), format!("0.{}1", "0".repeat(299)));
    }

    #[test]
    fn rounding() {
        let r = |s: &str| (q(s).floor(), q(s).ceil(), q(s).trunc(), q(s).round(true), q(s).round(false));
        assert_eq!(r("5/2"), (2.into(), 3.into(), 2.into(), 2.into(), 3.into()));
        assert_eq!(r("-5/2"), ((-3).into(), (-2).into(), (-2).into(), (-2).into(), (-3).into()));
        assert_eq!(r("-7/3"), ((-3).into(), (-2).into(), (-2).into(), (-2).into(), (-2).into()));
        assert_eq!((q("-7").div_euclid(&q("2")), q("7").div_euclid(&q("-2"))), ((q("-4"), q("1")), (q("-3"), q("1"))));
        assert_eq!((q("2.675").to_fixed(2), q("-0.001").to_fixed(2)), ("2.68".to_string(), "0.00".to_string()));
    }

    #[test]
    fn floats() {
        for x in [0.1, 1.5, 1e300, 5e-324, 2.2250738585072014e-308, 1.7976931348623157e308, -3.7, 123456789.125] {
            assert_eq!(Q::of_f64(x).to_f64(), x, "{x}");
        }
        assert_eq!(q("1/3").to_f64(), 1.0 / 3.0);
        assert_eq!(Q::new(1.into(), pow10(400)).to_f64(), 0.0);
        assert_eq!(Q::new(pow10(400), 3.into()).to_f64(), f64::INFINITY);
        for (x, s) in [(1e21, "1.0e21"), (1e20, "100000000000000000000.0"), (1.25e-7, "0.000000125"), (1.25e-8, "1.25e-8"), (0.001, "0.001"), (5e-324, "5.0e-324"), (99e-9, "9.9e-8")] {
            assert_eq!(float_text(x), s);
        }
    }
}
