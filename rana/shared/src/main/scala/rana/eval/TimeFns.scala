package rana.eval

import rana.platform.Platform.{Big, big}

/** Dates and times (A77): UNIX milliseconds (Num) and the fields of `Time.DateTime`, in the proleptic Gregorian
  * calendar without leap seconds. Days are counted with big integers, so any year works. */
object TimeFns:
  final class Bad(val msg: String) extends Exception(msg, null, false, false)
  private def bad(msg: String): Nothing = throw new Bad(msg)

  private def b(v: Long): Big = big.ofLong(v)
  private val msPerDay = b(86400000L)
  private val msPerMinute = b(60000L)

  /** the fields of a date and time */
  final case class Fields(year: Big, month: Int, day: Int, hour: Int, minute: Int, second: Int, ms: Int)

  private def leap(y: Big): Boolean =
    def divisible(k: Long) = big.isZero(big.rem(y, b(k)))
    divisible(4) && (!divisible(100) || divisible(400))
  def daysInMonth(y: Big, m: Int): Int = m match
    case 2 => if leap(y) then 29 else 28
    case 4 | 6 | 9 | 11 => 30
    case _ => 31

  /** days from 1970-01-01 (H. Hinnant's days_from_civil); m in 1..12, d any */
  def daysFromCivil(y0: Big, m: Int, d: Big): Big =
    val y = if m <= 2 then big.sub(y0, big.one) else y0
    val era = Num.fdiv(y, b(400))
    val yoe = big.toLong(big.sub(y, big.mul(era, b(400))))
    val doy = (153L * (if m > 2 then m - 3 else m + 9) + 2) / 5
    val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    big.add(big.add(big.mul(era, b(146097)), b(doe - 719468 - 1)), d)

  /** the year, month and day of a day counted from 1970-01-01 (civil_from_days) */
  def civilFromDays(z0: Big): (Big, Int, Int) =
    val z = big.add(z0, b(719468))
    val era = Num.fdiv(z, b(146097))
    val doe = big.toLong(big.sub(z, big.mul(era, b(146097))))
    val yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    val doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    val mp = (5 * doy + 2) / 153
    val d = (doy - (153 * mp + 2) / 5 + 1).toInt
    val m = (if mp < 10 then mp + 3 else mp - 9).toInt
    val y = big.add(b(yoe), big.mul(era, b(400)))
    (if m <= 2 then big.add(y, big.one) else y, m, d)

  /** the offset as whole minutes: a fraction is cut toward negative infinity */
  def offsetMinutes(off: Num): Big = Num.floorB(off)

  /** Time.of-ms: the fields of the time `ms` (cut toward negative infinity) seen at the offset */
  def ofMs(off: Num, ms: Num): Fields =
    val local = big.add(Num.floorB(ms), big.mul(offsetMinutes(off), msPerMinute))
    val days = Num.fdiv(local, msPerDay)
    val t = big.toLong(big.sub(local, big.mul(days, msPerDay)))
    val (y, m, d) = civilFromDays(days)
    Fields(y, m, d, (t / 3600000).toInt, (t / 60000 % 60).toInt, (t / 1000 % 60).toInt, (t % 1000).toInt)

  /** the field as a whole number in lo..hi, or InvalidTime */
  def field(name: String, v: Num, lo: Long, hi: Long): Int =
    if !Num.isInt(v) then bad(s"the $name ${Num.show(v)} is not a whole number")
    val x = Num.floorB(v)
    if !big.fitsLong(x) || big.toLong(x) < lo || big.toLong(x) > hi then bad(s"the $name ${Num.show(v)} is out of range")
    big.toLong(x).toInt

  /** checks the fields (A77-3) */
  def fields(year: Num, month: Num, day: Num, hour: Num, minute: Num, second: Num, ms: Num): Fields =
    if !Num.isInt(year) then bad(s"the year ${Num.show(year)} is not a whole number")
    val y = Num.floorB(year)
    val m = field("month", month, 1, 12)
    val dim = daysInMonth(y, m)
    if !Num.isInt(day) then bad(s"the day ${Num.show(day)} is not a whole number")
    val dB = Num.floorB(day)
    if !big.fitsLong(dB) || big.toLong(dB) < 1 || big.toLong(dB) > dim then
      bad(s"the day ${Num.show(day)} is not in ${yearText(y)}-${two(m)}, which has $dim days")
    Fields(y, m, big.toLong(dB).toInt, field("hour", hour, 0, 23), field("minute", minute, 0, 59),
      field("second", second, 0, 59), field("ms", ms, 0, 999))

  /** Time.to-ms */
  def toMs(off: Num, f: Fields): Num =
    val days = daysFromCivil(f.year, f.month, b(f.day))
    val inDay = ((f.hour * 60L + f.minute) * 60 + f.second) * 1000 + f.ms
    Num.ofBig(big.sub(big.add(big.mul(days, msPerDay), b(inDay)), big.mul(offsetMinutes(off), msPerMinute)))

  /** Time.weekday: 1 (Monday) to 7 (Sunday). Only the year, the month and the day count; a month or a day out of
    * range is carried (month 13 is January of the next year, day 0 the last day of the month before). */
  def weekday(year: Num, month: Num, day: Num): Int =
    val m0 = big.sub(Num.floorB(month), big.one)
    val y = big.add(Num.floorB(year), Num.fdiv(m0, b(12)))
    val m = big.toLong(big.sub(m0, big.mul(Num.fdiv(m0, b(12)), b(12)))).toInt + 1
    val days = daysFromCivil(y, m, Num.floorB(day))
    big.toLong(big.sub(big.add(days, b(3)), big.mul(Num.fdiv(big.add(days, b(3)), b(7)), b(7)))).toInt + 1

  // ---------------- ISO 8601 ----------------

  private def two(v: Int): String = if v < 10 then "0" + v else v.toString
  private def yearText(y: Big): String =
    if big.signum(y) >= 0 && big.compare(y, b(9999)) <= 0 then
      val s = big.show(y); "0" * (4 - s.length) + s
    else
      val neg = big.signum(y) < 0
      val s = big.show(if neg then big.neg(y) else y)
      (if neg then "-" else "+") + "0" * math.max(0, 6 - s.length) + s

  /** Time.write-iso */
  def writeIso(off: Num, ms: Num): String =
    val f = ofMs(off, ms)
    val o = offsetMinutes(off)
    val sb = new StringBuilder
    sb ++= yearText(f.year) += '-' ++= two(f.month) += '-' ++= two(f.day) += 'T' ++= two(f.hour) += ':' ++=
      two(f.minute) += ':' ++= two(f.second) += '.'
    sb ++= (if f.ms < 10 then "00" else if f.ms < 100 then "0" else "") + f.ms
    if big.isZero(o) then sb += 'Z'
    else
      val neg = big.signum(o) < 0
      val a = if neg then big.neg(o) else o
      val h = big.quot(a, b(60))
      val mi = big.toLong(big.rem(a, b(60))).toInt
      val hs = big.show(h)
      sb += (if neg then '-' else '+') ++= (if hs.length < 2 then "0" + hs else hs) += ':' ++= two(mi)
    sb.toString

  /** Time.parse-iso: YYYY-MM-DD, or with Thh:mm:ss, a fraction of 1 to 9 digits and Z or ±hh:mm */
  def parseIso(s: String): Num =
    def syntax(): Nothing =
      bad(s"${Prims.quoteText(s)} is not a date (YYYY-MM-DD) or a date and time (YYYY-MM-DDThh:mm:ss) of ISO 8601")
    var i = 0
    def digits(n: Int): Int =
      if i + n > s.length || !(i until i + n).forall(k => s.charAt(k) >= '0' && s.charAt(k) <= '9') then syntax()
      val v = s.substring(i, i + n).toInt
      i += n
      v
    def ch(c: Char): Unit = if i < s.length && s.charAt(i) == c then i += 1 else syntax()
    val y = digits(4); ch('-'); val mo = digits(2); ch('-'); val d = digits(2)
    var h, mi, se, ms = 0
    var off = 0L
    if i < s.length then
      ch('T'); h = digits(2); ch(':'); mi = digits(2); ch(':'); se = digits(2)
      if i < s.length && s.charAt(i) == '.' then
        i += 1
        val start = i
        while i < s.length && s.charAt(i) >= '0' && s.charAt(i) <= '9' do i += 1
        val frac = s.substring(start, i)
        if frac.isEmpty || frac.length > 9 then syntax()
        ms = (frac + "00").substring(0, 3).toInt
      if i < s.length then
        if s.charAt(i) == 'Z' then i += 1
        else if s.charAt(i) == '+' || s.charAt(i) == '-' then
          val neg = s.charAt(i) == '-'
          i += 1
          val oh = digits(2); ch(':'); val om = digits(2)
          if oh > 23 || om > 59 then bad(s"the offset ${s.substring(i - 6, i)} is out of range")
          off = (oh * 60L + om) * (if neg then -1 else 1)
        else syntax()
      if i < s.length then syntax()
    val f = fields(Num.small(y), Num.small(mo), Num.small(d), Num.small(h), Num.small(mi), Num.small(se), Num.small(ms))
    toMs(Num.small(off), f)
