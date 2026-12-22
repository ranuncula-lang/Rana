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

  def num(a: Num): Big = a match
    case s: Small => big.ofLong(s.v)
    case r: Ratio => r.n
  def den(a: Num): Big = a match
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

  /** strip all factors of 2 and 5 from positive d: (twos, fives, remaining odd/non-5 factor) */
  def factor25(d0: Big): (Int, Int, Big) =
    var d = d0
    val twos = big.lowestSetBit(d)
    if twos > 0 then d = big.shiftRight(d, twos)
    var fives = 0
    val five = big.ofLong(5)
    if big.isZero(big.rem(d, five)) then
      // binary stripping of powers of 5 so large negative powers of 5 are also fast
      val pows = scala.collection.mutable.ArrayBuffer[(Int, Big)]()
      var p = five
      var e = 1
      while big.isZero(big.rem(d, p)) do
        pows += ((e, p))
        d = big.quot(d, p)
        fives += e
        p = big.mul(p, p)
        e *= 2
      var i = pows.length - 1
      while i >= 0 do
        val (ek, pk) = pows(i)
        if big.isZero(big.rem(d, pk)) then
          d = big.quot(d, pk)
          fives += ek
        i -= 1
    (twos, fives, d)

  /** the inspect form: integers, finite decimals (0.25), otherwise n/d */
  def show(a: Num): String = a match
    case s: Small => s.v.toString
    case r: Ratio if big.isOne(r.d) => big.show(r.n)
    case r: Ratio =>
      // a finite decimal when the denominator has no prime factors other than 2 and 5
      val (twos, fives, d) = factor25(r.d)
      if !big.isOne(d) then big.show(r.n) + "/" + big.show(r.d)
      else
        val k = math.max(twos, fives)
        val scaled =
          if twos >= fives then big.mul(r.n, big.pow(big.ofLong(5), twos - fives))
          else big.shiftLeft(r.n, fives - twos)
        val neg = big.signum(scaled) < 0
        val digits = big.show(if neg then big.neg(scaled) else scaled)
        val padded = if digits.length <= k then "0" * (k - digits.length + 1) + digits else digits
        (if neg then "-" else "") + padded.substring(0, padded.length - k) + "." + padded.substring(padded.length - k)

  def isInt(a: Num): Boolean = a match
    case _: Small => true
    case r: Ratio => big.isOne(r.d)
  def sign(a: Num): Int = a match
    case s: Small => java.lang.Long.signum(s.v)
    case r: Ratio => big.signum(r.n)
  def abs(a: Num): Num = if sign(a) < 0 then neg(a) else a
  private val zeroB = big.ofLong(0)

  /** floor division of big integers (b > 0 or b < 0) */
  def fdiv(a: Big, b: Big): Big =
    val q = big.quot(a, b)
    val r = big.rem(a, b)
    if !big.isZero(r) && (big.signum(r) != big.signum(b)) then big.sub(q, big.one) else q
  def floorB(a: Num): Big = fdiv(num(a), den(a))
  def ceilB(a: Num): Big = big.neg(fdiv(big.neg(num(a)), den(a)))
  def floor(a: Num): Num = if isInt(a) then a else ofBig(floorB(a))
  def ceil(a: Num): Num = if isInt(a) then a else ofBig(ceilB(a))
  private val half: Num = make(big.one, big.ofLong(2))
  def roundB(a: Num, even: Boolean): Big =
    if isInt(a) then num(a)
    else
      val f = floorB(a)
      val c = compare(sub(a, ofBig(f)), half)
      if c < 0 then f
      else if c > 0 then big.add(f, big.one)
      else if even then (if big.isZero(big.rem(f, big.ofLong(2))) then f else big.add(f, big.one))
      else if sign(a) > 0 then big.add(f, big.one)
      else f
  def round(a: Num, even: Boolean): Num = ofBig(roundB(a, even))
  def truncB(a: Num): Big = big.quot(num(a), den(a))

  /** Euclidean division (b != 0): q an integer, 0 <= r < |b| */
  def ediv(a: Num, b: Num): (Num, Num) =
    val q = ofBig(big.mul(big.ofLong(sign(b)), floorB(div(a, abs(b)))))
    (q, sub(a, mul(b, q)))

  def ofLong(v: Long): Num = if v == Long.MinValue then ofBig(big.ofLong(v)) else small(v)

  /** the nearest Float (ties to even); infinity when out of range */
  def toFloat(q: Num): Double = q match
    case s: Small => s.v.toDouble
    case _ if isInt(q) => big.toDouble(num(q))
    case _ =>
      val neg = sign(q) < 0
      val a = if neg then big.neg(num(q)) else num(q)
      val b = den(q)
      val minNormal = make(big.one, big.shiftLeft(big.one, 1022))
      if compare(abs(q), minNormal) < 0 then
        val n = roundB(mul(abs(q), ofBig(big.shiftLeft(big.one, 1074))), true)
        val f = big.toDouble(n) * java.lang.Math.pow(2, -1074)
        if neg then -f else f
      else
        val shift = 64 - (big.bitLength(a) - big.bitLength(b))
        val (a2, b2) = if shift >= 0 then (big.shiftLeft(a, shift), b) else (a, big.shiftLeft(b, -shift))
        val quo0 = big.quot(a2, b2)
        val rem = big.rem(a2, b2)
        val quo = if !big.isZero(rem) then big.add(big.shiftLeft(quo0, 1), big.one) else big.shiftLeft(quo0, 1)
        val f = java.lang.Math.scalb(big.toDouble(quo), -shift - 1)
        if neg then -f else f

  /** the exact value of a finite Float; nan and infinity give 0 */
  def ofFloat(f: Double): Num =
    if f.isNaN || f.isInfinite || f == 0.0 then zero
    else
      val e = java.lang.Math.getExponent(f)
      // f = m * 2^(e-52) with m a 53-bit integer (for normal numbers)
      val sh = if e < -1022 then -1074 else e - 52
      val m = java.lang.Math.scalb(f, -sh) // exact integer
      val mb = big.ofDouble(m)
      if sh >= 0 then ofBig(big.shiftLeft(mb, sh)) else make(mb, big.shiftLeft(big.one, -sh))

  /** decimal with n fractional digits (ties to even; no - for 0) */
  def toFixed(n: Int, q: Num): String =
    val scaled = roundB(mul(q, ofBig(big.pow10(n))), true)
    val neg = big.signum(scaled) < 0
    var ds = big.show(if neg then big.neg(scaled) else scaled)
    if ds.length <= n then ds = "0" * (n - ds.length + 1) + ds
    val ip = ds.substring(0, ds.length - n)
    val fp = ds.substring(ds.length - n)
    (if neg then "-" else "") + ip + (if n > 0 then "." + fp else "")

  /** b to the power e (an integer): negative gives the reciprocal; 0 to a negative power is 0 */
  def pow(b: Num, e: Big, tooBig: () => Nothing): Num =
    if big.isZero(e) then one
    else if isZero(b) then zero
    else if equal(b, one) then one
    else if equal(b, small(-1)) then (if big.isZero(big.rem(e, big.ofLong(2))) then one else b)
    else
      val ae = if big.signum(e) < 0 then big.neg(e) else e
      if big.bitLength(ae) > 31 then tooBig()
      val kLong = big.toLong(ae)
      if kLong > Int.MaxValue then tooBig()
      val k = kLong.toInt
      val bits = (big.bitLength(num(b)).toLong + big.bitLength(den(b))) * kLong
      if bits > (1L << 31) then tooBig()
      val r = make(big.pow(num(b), k), big.pow(den(b), k))
      if big.signum(e) > 0 then r else div(one, r)
