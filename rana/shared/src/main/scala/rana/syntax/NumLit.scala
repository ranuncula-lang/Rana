package rana.syntax

import rana.eval.Num
import rana.platform.Platform.{Big, big}

/** Forms of numeric literals (reference "Numeric literals"). Shared by the lexer and Text.to-num.
  * Decimal, decimal point, exponent (`e`, optional `-`), `0x` hex, `0b` binary, fractions `a/b`, single `_` between
  * digits, a leading `~` or `-`, and a trailing `f` for a Float. */
object NumLit:
  enum Result:
    case N(v: Num)
    case F(v: Double)
    case Bad, ZeroDenominator, TooBig

  val maxExponent = 10000

  private def isDec(c: Char) = c >= '0' && c <= '9'
  private def isHex(c: Char) = isDec(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  private def isBin(c: Char) = c == '0' || c == '1'

  /** from i, digits with single `_` between them: the end and the digits */
  private def group(isD: Char => Boolean, s: String, i: Int): Option[(Int, String)] =
    val n = s.length
    if i >= n || !isD(s(i)) then None
    else
      val b = new StringBuilder
      var j = i
      var go = true
      while go do
        if j < n && isD(s(j)) then { b += s(j); j += 1 }
        else if j < n && s(j) == '_' && j + 1 < n && isD(s(j + 1)) then j += 1
        else go = false
      Some((j, b.toString))

  private def ofBase(ds: String, base: Int): Big =
    val bits = if base == 16 then 4 else 1
    def go(lo: Int, hi: Int): Big =
      val n = hi - lo
      if n <= 15 then
        var v = 0L
        var i = lo
        while i < hi do { v = v * base + Character.digit(ds.charAt(i), base); i += 1 }
        big.ofLong(v)
      else
        val mid = (lo + hi) >>> 1
        big.add(big.shiftLeft(go(lo, mid), (hi - mid) * bits), go(mid, hi))
    if ds.isEmpty then big.ofLong(0) else go(0, ds.length)

  def parse(s: String): Result =
    import Result.*
    val n = s.length
    val neg = n > 0 && (s(0) == '~' || s(0) == '-')
    val i = if neg then 1 else 0
    def sq(q: Num): Num = if neg then Num.neg(q) else q
    def prefixed(isD: Char => Boolean, base: Int): Result =
      group(isD, s, i + 2) match
        case Some((j, ds)) if j == n => N(sq(Num.ofBig(ofBase(ds, base))))
        case _ => Bad
    if n >= i + 2 && s(i) == '0' && s(i + 1) == 'x' then prefixed(isHex, 16)
    else if n >= i + 2 && s(i) == '0' && s(i + 1) == 'b' then prefixed(isBin, 2)
    else
      group(isDec, s, i) match
        case None => Bad
        case Some((j, intPart)) if j < n && s(j) == '/' =>
          group(isDec, s, j + 1) match
            case Some((k, den)) if k == n =>
              val d = big.parse(den)
              if big.isZero(d) then ZeroDenominator else N(sq(Num.make(big.parse(intPart), d)))
            case _ => Bad
        case Some((j0, intPart)) =>
          var j = j0
          var frac: Option[String] = None
          if j < n && s(j) == '.' then
            group(isDec, s, j + 1) match
              case Some((k, f)) => frac = Some(f); j = k
              case None => return Bad
          var exp: Option[String] = None
          if j < n && s(j) == 'e' then
            val k = if j + 1 < n && s(j + 1) == '-' then j + 2 else j + 1
            group(isDec, s, k) match
              case Some((m, e)) => exp = Some((if k == j + 2 then "-" else "") + e); j = m
              case None => return Bad
          val isFloat = j == n - 1 && s(j) == 'f'
          if j != n && !isFloat then Bad
          else if isFloat then
            val txt = intPart + frac.map("." + _).getOrElse("") + exp.map("e" + _).getOrElse("")
            val f = txt.toDouble
            F(if neg then -f else f)
          else
            val f = frac.getOrElse("")
            val mant = big.parse(intPart + f)
            val expVal = exp.map(x => BigInt(x)).getOrElse(BigInt(0))
            if big.isZero(mant) then N(Num.zero)
            else if expVal.abs > maxExponent then TooBig
            else
              val e = (expVal - f.length).toInt
              N(sq(if e >= 0 then Num.ofBig(big.mul(mant, big.pow10(e))) else Num.make(mant, big.pow10(-e))))
