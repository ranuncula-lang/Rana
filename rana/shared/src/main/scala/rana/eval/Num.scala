package rana.eval

import rana.platform.Platform.{Big, big}

/** Num: exact rationals. An integer that fits in a Long (except Long.MinValue) is a Small; every other value is a
  * Ratio of two big integers (reduced, denominator positive). The big integers come from the platform layer
  * (java.math.BigInteger on the JVM, JS BigInt in the browser). */
sealed abstract class Num extends Value
final class Small(val v: Long) extends Num
final class Ratio(val n: Big, val d: Big) extends Num

object Num:
  private val cache: Array[Small] = Array.tabulate(1280)(i => new Small(i - 256))
  def small(v: Long): Small = if v >= -256 && v < 1024 then cache((v + 256).toInt) else new Small(v)
  val zero: Small = small(0)
  val one: Small = small(1)

  /** an integer given as a big integer */
  def ofBig(b: Big): Num = if big.fitsLong(b) then small(big.toLong(b)) else new Ratio(b, big.one)

  /** n/d reduced. d != 0 */
  def make(n0: Big, d0: Big): Num =
    var n = n0
    var d = d0
    if big.signum(d) < 0 then { n = big.neg(n); d = big.neg(d) }
    val g = big.gcd(n, d)
    if !big.isOne(g) then { n = big.quot(n, g); d = big.quot(d, g) }
    if big.isOne(d) then ofBig(n) else new Ratio(n, d)

  private def num(a: Num): Big = a match
    case s: Small => big.ofLong(s.v)
    case r: Ratio => r.n
  private def den(a: Num): Big = a match
    case _: Small => big.one
    case r: Ratio => r.d

  def add(a: Num, b: Num): Num = (a, b) match
    case (x: Small, y: Small) =>
      val r = x.v + y.v
      if ((x.v ^ r) & (y.v ^ r)) < 0 || r == Long.MinValue then ofBig(big.add(big.ofLong(x.v), big.ofLong(y.v))) else small(r)
    case _ => make(big.add(big.mul(num(a), den(b)), big.mul(num(b), den(a))), big.mul(den(a), den(b)))

  def neg(a: Num): Num = a match
    case x: Small => small(-x.v)
    case r: Ratio => new Ratio(big.neg(r.n), r.d)

  def sub(a: Num, b: Num): Num = add(a, neg(b))

  def mul(a: Num, b: Num): Num = (a, b) match
    case (x: Small, y: Small) =>
      val lo = x.v * y.v
      val fits = (math.abs(x.v) < 0x7fffffffL && math.abs(y.v) < 0x7fffffffL) || x.v == 0 || (lo / x.v == y.v && lo != Long.MinValue)
      if fits then small(lo)
      else ofBig(big.mul(big.ofLong(x.v), big.ofLong(y.v)))
    case _ => make(big.mul(num(a), num(b)), big.mul(den(a), den(b)))

  /** exact division; division by 0 gives 0 (reference "Rules of arithmetic") */
  def div(a: Num, b: Num): Num =
    if isZero(b) then zero
    else (a, b) match
      case (x: Small, y: Small) if y.v != 0 && x.v % y.v == 0 => small(x.v / y.v)
      case _ => make(big.mul(num(a), den(b)), big.mul(den(a), num(b)))

  def isZero(a: Num): Boolean = a match
    case s: Small => s.v == 0
    case _ => false

  def compare(a: Num, b: Num): Int = (a, b) match
    case (x: Small, y: Small) => java.lang.Long.compare(x.v, y.v)
    case _ => big.compare(big.mul(num(a), den(b)), big.mul(num(b), den(a)))

  def equal(a: Num, b: Num): Boolean = (a, b) match
    case (x: Small, y: Small) => x.v == y.v
    case (x: Ratio, y: Ratio) => big.compare(x.n, y.n) == 0 && big.compare(x.d, y.d) == 0
    case _ => false

  /** truncate toward zero */
  def trunc(a: Num): Num = a match
    case s: Small => s
    case r: Ratio => ofBig(big.quot(r.n, r.d))

  /** the literal forms 12, -3, 1/3, 0.25, 1_000 (underscores are removed by the lexer) */
  def parse(text: String): Num =
    val slash = text.indexOf('/')
    if slash >= 0 then make(big.parse(text.substring(0, slash)), big.parse(text.substring(slash + 1)))
    else
      val dot = text.indexOf('.')
      if dot < 0 then ofBig(big.parse(text))
      else
        val frac = text.substring(dot + 1)
        make(big.parse(text.substring(0, dot) + frac), big.pow10(frac.length))

  /** the inspect form: integers, finite decimals (0.25), otherwise n/d */
  def show(a: Num): String = a match
    case s: Small => s.v.toString
    case r: Ratio if big.isOne(r.d) => big.show(r.n)
    case r: Ratio =>
      // a finite decimal when the denominator has no prime factors other than 2 and 5
      var d = r.d
      var twos = 0
      var fives = 0
      val two = big.ofLong(2)
      val five = big.ofLong(5)
      while big.isZero(big.rem(d, two)) do { d = big.quot(d, two); twos += 1 }
      while big.isZero(big.rem(d, five)) do { d = big.quot(d, five); fives += 1 }
      if !big.isOne(d) then big.show(r.n) + "/" + big.show(r.d)
      else
        val k = math.max(twos, fives)
        val scaled = big.quot(big.mul(r.n, big.pow10(k)), r.d)
        val neg = big.signum(scaled) < 0
        val digits = big.show(if neg then big.neg(scaled) else scaled)
        val padded = if digits.length <= k then "0" * (k - digits.length + 1) + digits else digits
        (if neg then "-" else "") + padded.substring(0, padded.length - k) + "." + padded.substring(padded.length - k)
