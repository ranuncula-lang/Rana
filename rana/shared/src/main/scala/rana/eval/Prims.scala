package rana.eval

import rana.Diag
import rana.core.CtorInfo
import rana.platform.{Platform, SysErr}
import rana.platform.Platform.{Big, big}
import rana.text.{Grapheme, PathFns, TextFns, UnicodeData, Xoshiro}

/** Built-ins (the names the prelude uses, as in the OCaml version's prims.ml, coll.ml and extern.ml). */
object Prims:
  def strictBits(arity: Int, lazyArgs: List[Int]): Int =
    (0 until arity).foldLeft(0)((m, i) => if lazyArgs.contains(i) then m else m | (1 << i))

  def ctorFn(info: CtorInfo): PrimDef = new PrimDef(info.name, info.arity, 0, (_, a) => new Con(info, a))

  private def outOfMemory(): Nothing = Diag.runtimeCode("R0001", "out of memory")

  // ---- reading arguments (strict arguments are already evaluated) ----
  private def num(m: Machine, t: Thunk): Num = m.force(t) match
    case n: Num => n
    case v => Diag.internal(s"not a Num: ${Show.kind(v)}")
  private def flt(m: Machine, t: Thunk): Double = m.force(t) match
    case f: FloatV => f.v
    case v => Diag.internal(s"not a Float: ${Show.kind(v)}")
  private def txt(m: Machine, t: Thunk): String = m.force(t) match
    case s: Text => s.s
    case v => Diag.internal(s"not a Text: ${Show.kind(v)}")
  private def byt(m: Machine, t: Thunk): Array[Byte] = m.force(t) match
    case b: BytesV => b.b
    case v => Diag.internal(s"not a Bytes: ${Show.kind(v)}")
  private def arr(m: Machine, t: Thunk): Array[Thunk] = m.force(t) match
    case a: ArrayV => a.a
    case v => Diag.internal(s"not an Array: ${Show.kind(v)}")
  /** counts and sizes: truncated toward 0 */
  private def int(m: Machine, t: Thunk): Big = Num.truncB(num(m, t))
  /** positions: None if not an integer */
  private def index(m: Machine, t: Thunk): Option[Big] = num(m, t) match
    case s: Small => Some(big.ofLong(s.v))
    case q if Num.isInt(q) => Some(Num.num(q))
    case _ => None
  private def smallInt(b: Big): Option[Int] =
    if big.fitsLong(b) then { val l = big.toLong(b); if l >= Int.MinValue && l <= Int.MaxValue then Some(l.toInt) else None } else None
  private def idx(m: Machine, t: Thunk): Option[Int] = index(m, t).flatMap(smallInt)
  private def digitsCount(n: Big): Int =
    if big.signum(n) < 0 then 0 else if big.compare(n, big.ofLong(100000)) > 0 then outOfMemory() else big.toLong(n).toInt

  private def canon(x: Double): Double = if x.isNaN then Double.NaN else x
  def roundEven(x: Double): Double = if x.isNaN || x.isInfinite then x else Math.rint(x)
  def roundAway(x: Double): Double =
    if x.isNaN || x.isInfinite || x == Math.floor(x) then x
    else
      val a = Math.abs(x)
      val f = Math.floor(a)
      Math.copySign(if a - f >= 0.5 then f + 1 else f, x)
  private def totalKey(x: Double): Long =
    val k = java.lang.Double.doubleToRawLongBits(x)
    if k < 0 then k ^ Long.MaxValue else k

  def floatText(x: Double): String = FloatV.repr(x)
  /** Float.to-fixed: the exact binary value rounded to n fractional digits (ties to even) */
  def floatToFixed(n0: Big, x: Double): String =
    if x.isNaN then "nan" else if x == Double.PositiveInfinity then "inf" else if x == Double.NegativeInfinity then "-inf"
    else
      val n = digitsCount(n0)
      val body = Num.toFixed(n, Num.ofFloat(Math.abs(x)))
      if x < 0 && body.exists(c => c >= '1' && c <= '9') then "-" + body else body

  /** the inspect form of Text: quotes, escapes, invisible characters as \u{..} */
  def quoteText(s: String): String =
    val sb = new java.lang.StringBuilder(s.length + 2)
    sb.append('"')
    var i = 0
    while i < s.length do
      val c = s.codePointAt(i)
      c match
        case 0x22 => sb.append("\\\"")
        case 0x5c => sb.append("\\\\")
        case 0x0a => sb.append("\\n")
        case 0x09 => sb.append("\\t")
        case 0x0d => sb.append("\\r")
        case 0x20 | 0x200d | 0xfe0f => sb.appendCodePoint(c)
        case _ if c >= 0xe0020 && c <= 0xe007f => sb.appendCodePoint(c)
        case _ if c < 0x20 || (c >= 0x7f && c <= 0x9f) || Grapheme.inRanges(UnicodeData.invisible, c) =>
          sb.append("\\u{").append(Integer.toHexString(c).toUpperCase).append('}')
        case _ => sb.appendCodePoint(c)
      i += Character.charCount(c)
    sb.append('"')
    sb.toString

  /** whether the text reads as one atom (the bracket rule of reference "inspect format") */
  def isOneAtom(s: String): Boolean =
    val n = s.length
    if n == 0 then return false
    val c0 = s.charAt(0)
    def lexCheck(): Boolean =
      import rana.syntax.{Lexer, Tok}
      val toks = try Some(Lexer.tokenize(new rana.Source("inspect", s), checkNames = false).toArray) catch case _: Exception => None
      toks match
        case None => false
        case Some(ts) =>
          val m = ts.length
          val opens = Set("(", "[", "{", "%{", "#record(", "#copy(", "#re(")
          ts(0).tok match
            case _: Tok.Name | _: Tok.NumT | _: Tok.FloatT | _: Tok.Str | _: Tok.Interp => m == 2
            case Tok.Sym(o) if o != "{" && opens.contains(o) =>
              var depth = 0
              var close = -1
              var j = 0
              while j < m do
                ts(j).tok match
                  case Tok.Sym(x) if opens.contains(x) => depth += 1
                  case Tok.Sym(")" | "]" | "}") =>
                    depth -= 1
                    if depth == 0 && close < 0 then close = j
                  case _ =>
                j += 1
              close == m - 2
            case _ => false
    val openLen =
      if c0 == '(' || c0 == '[' then 1
      else if s.startsWith("%{") then 2
      else if s.startsWith("#re(") then 4
      else if s.startsWith("#copy(") then 6
      else if s.startsWith("#record(") then 8
      else 0
    if openLen > 0 then
      var depth = 1
      var i = openLen
      var inStr = false
      while i < n && depth > 0 do
        val c = s.charAt(i)
        if inStr then
          if c == '\\' then
            if i + 1 < n && s.charAt(i + 1) == '(' then return lexCheck()
            i += 2
          else if c == '"' then { inStr = false; i += 1 }
          else i += 1
        else if c == '"' then { inStr = true; i += 1 }
        else if c == ';' then
          while i < n && s.charAt(i) != '\n' do i += 1
        else if c == '(' || c == '[' || c == '{' then { depth += 1; i += 1 }
        else if c == ')' || c == ']' || c == '}' then { depth -= 1; i += 1 }
        else i += 1
      return depth == 0 && i == n
    if c0 == '{' then return false
    if c0 == '"' then
      var i = 1
      while i < n do
        val c = s.charAt(i)
        if c == '\\' then
          if i + 1 < n && s.charAt(i + 1) == '(' then return lexCheck()
          i += 2
        else if c == '"' then return i == n - 1
        else i += 1
      return false
    // fast rejection: any whitespace or delimiter means more than one token (O(1) for "N (N ...)")
    var i = 0
    while i < n do
      val c = s.charAt(i)
      if c <= ' ' || c == '(' || c == ')' || c == '[' || c == ']' || c == '{' || c == '}' || c == '"' || c == ';' || c == ',' || c == ':' then
        return false
      i += 1
    lexCheck()
  def showField(s: String): String = if s.isEmpty || isOneAtom(s) then s else "(" + s + ")"

  private def hexOf(b: Array[Byte]): String = b.map(x => f"${x & 0xff}%02x").mkString
  private def compareBytes(a: Array[Byte], b: Array[Byte]): Int =
    val n = math.min(a.length, b.length)
    var i = 0
    while i < n do
      val c = (a(i) & 0xff) - (b(i) & 0xff)
      if c != 0 then return c
      i += 1
    a.length - b.length

  private val two64: Big = big.shiftLeft(big.one, 64)
  private val two63: Big = big.shiftLeft(big.one, 63)
  private def erem(a: Big, b: Big): Big = { val r = big.rem(a, b); if big.signum(r) < 0 then big.add(r, b) else r }
  private def u64(v: Long): Big = if v >= 0 then big.ofLong(v) else big.add(big.ofLong(v), two64)
  private def low64(n: Big): Long =
    val r = erem(n, two64)
    big.toLong(if big.compare(r, two63) >= 0 then big.sub(r, two64) else r)

  /** Random.int lo hi: concatenate k 64-bit values, with rejection (reference "Random numbers") */
  private def randomInt(lo0: Big, hi0: Big, s0: Array[Long]): (Big, Array[Long]) =
    val (lo, hi) = if big.compare(lo0, hi0) > 0 then (hi0, lo0) else (lo0, hi0)
    val n = big.add(big.sub(hi, lo), big.one)
    val k = (big.bitLength(n) + 63) / 64
    val total = big.shiftLeft(big.one, 64 * k)
    val limit = big.sub(total, big.rem(total, n))
    var s = s0
    while true do
      var x = big.ofLong(0)
      var i = 0
      while i < k do
        val (v, s2) = Xoshiro.next(s)
        s = s2
        x = big.add(big.shiftLeft(x, 64), u64(v))
        i += 1
      if big.compare(x, limit) < 0 then return (big.add(lo, big.rem(x, n)), s)
    null

  /** values outside 0..255 (and non-integers) give 1 */
  def exitCode(v: Value): Int = v match
    case s: Small if s.v >= 0 && s.v <= 255 => s.v.toInt
    case _ => 1

  /** standard input lines: \n or \r\n at the end removed */
  private def stripCr(s: String): String =
    if s.endsWith("\r\n") then s.dropRight(2) else if s.endsWith("\n") then s.dropRight(1) else s

  private def lossy(b: Array[Byte]): String = TextFns.decodeLossy(b)

  /** `(has ...)` values and the like, whose names carry numbers */
  def dynamic(name: String): Option[PrimDef] =
    if name.startsWith("#has-get:") then
      val i = name.substring(9).toInt
      Some(new PrimDef(name, 1, 1, (m, a) => a(0).value match
        case x: ArrayV => m.tailForce(x.a(i))
        case _ => Diag.internal("(has ...) value")))
    else if name.startsWith("#has-pack:") then
      Some(new PrimDef(name, name.substring(10).toInt, 0, (_, a) => new ArrayV(a.clone())))
    else if name.startsWith("#has-narrow:") then
      val ix = name.substring(12).split(",").filter(_.nonEmpty).map(_.toInt)
      Some(new PrimDef(name, 1, 1, (_, a) => a(0).value match
        case x: ArrayV => new ArrayV(x.a(0) +: ix.map(x.a(_)))
        case _ => Diag.internal("(has ...) value")))
    else None

  /** The built-ins, each made when the code first refers to it: setting up the functions of all of them at once
    * costs much of the JVM's startup time. */
  final class Table(rt: Runtime):
    private val defs = scala.collection.mutable.HashMap[String, PrimDef]()
    private val coll = new Coll.Table(rt, get)
    private lazy val regex: Map[String, (Int, (Machine, Array[Thunk]) => Value)] =
      Extern.regexPrims(rt).map((n, k, f) => n -> (k, f)).toMap
    def get(name: String): Option[PrimDef] =
      defs.get(name).orElse { register(name); defs.get(name) }
    def p(name: String, arity: Int, lz: List[Int] = Nil)(f: (Machine, Array[Thunk]) => Value): Unit =
      defs(name) = new PrimDef(name, arity, strictBits(arity, lz), f)
    /** a constant (arity 0): a value computed once */
    def const(name: String)(v: => Value): Unit =
      lazy val x = v
      defs(name) = new PrimDef(name, 0, 0, (_, _) => x)
    def nb(name: String)(op: (Num, Num) => Value): Unit = p(name, 2)((m, a) => op(num(m, a(0)), num(m, a(1))))
    def nu(name: String)(op: Num => Value): Unit = p(name, 1)((m, a) => op(num(m, a(0))))
    def fb(name: String)(op: (Double, Double) => Double): Unit = p(name, 2)((m, a) => new FloatV(canon(op(flt(m, a(0)), flt(m, a(1))))))
    def fu(name: String)(op: Double => Double): Unit = p(name, 1)((m, a) => new FloatV(canon(op(flt(m, a(0))))))
    def fc(name: String)(op: (Double, Double) => Boolean): Unit = p(name, 2)((m, a) => rt.bool(op(flt(m, a(0)), flt(m, a(1)))))
    def tb(name: String)(op: (String, String) => Value): Unit = p(name, 2)((m, a) => op(txt(m, a(0)), txt(m, a(1))))
    def tu(name: String)(op: String => Value): Unit = p(name, 1)((m, a) => op(txt(m, a(0))))
    def t(s: String): Value = { rt.checkAlloc(s.length.toDouble); new Text(s) }
    def bytesV(b: Array[Byte]): Value = { rt.checkAlloc(b.length.toDouble); new BytesV(b) }
    def err(name: String, fs: Value*): Value = rt.errV(rt.error(name, fs*))
    def sysErr(path: String, e: SysErr): Value = e match
      case SysErr.NotFound => rt.error("FileNotFound", t(path))
      case SysErr.Denied => rt.error("PermissionDenied", t(path))
      case SysErr.Other(msg) => rt.ioError(msg)
    def result[A](path: String, r: Either[SysErr, A])(ok: A => Value): Value = r match
      case Right(a) => rt.ok(ok(a))
      case Left(e) => rt.errV(sysErr(path, e))
    def action(name: String, arity: Int, fails: Boolean = false, stdio: Boolean = false)(run: (Machine, Array[Thunk]) => AnyRef): Unit =
      val act = new Action(name, fails, run, stdio)
      if arity == 0 then
        val io = new IoAct(act, Machine.NoArgs)
        defs(name) = new PrimDef(name, 0, 0, (_, _) => io)
      else defs(name) = new PrimDef(name, arity, 0, (_, a) => new IoAct(act, a))
    def pad(name: String, f: (Int, String, String) => String): Unit = p(name, 3) { (m, a) =>
      val w = int(m, a(0))
      val fill = txt(m, a(1))
      val s = txt(m, a(2))
      if big.signum(w) <= 0 || fill.isEmpty then t(s)
      else
        val len = Grapheme.length(s)
        if big.compare(w, big.ofLong(len)) <= 0 then t(s)
        else
          val need = big.sub(w, big.ofLong(len))
          val fillG = math.max(1, Grapheme.length(fill))
          rt.checkAlloc(s.length.toDouble + big.toDouble(need) * (fill.length.toDouble / fillG))
          if big.bitLength(w) > 28 then outOfMemory()
          else t(f(big.toLong(w).toInt, fill, s))
    }

    // ---- Io (all arguments lazy, as in the OCaml version) ----
    def ln(s: String) = s + "\n"
    private def register(name: String): Unit = name match
      case "#Num.add" =>

        // ---- Num ----
        nb("#Num.add")(Num.add)
      case "#Num.sub" =>
        nb("#Num.sub")(Num.sub)
      case "#Num.mul" =>
        nb("#Num.mul")(Num.mul)
      case "#Num.divide" =>
        nb("#Num.divide")(Num.div)
      case "Num.quot" =>
        nb("Num.quot")((x, y) => if Num.isZero(y) then Num.zero else Num.ediv(x, y)._1)
      case "#Num.mod" =>
        nb("#Num.mod")((x, y) => if Num.isZero(y) then Num.zero else Num.ediv(x, y)._2)
      case "Num.checked-div" =>
        nb("Num.checked-div")((x, y) => if Num.isZero(y) then err("DivisionByZero") else rt.ok(Num.div(x, y)))
      case "Num.checked-mod" =>
        nb("Num.checked-mod")((x, y) => if Num.isZero(y) then err("DivisionByZero") else rt.ok(Num.ediv(x, y)._2))
      case "#Num.pow" =>
        nb("#Num.pow") { (x, e0) =>
          val e = Num.truncB(e0)
          // C1: the size of the result is estimated before it is made
          if big.bitLength(e) <= 40 && !Num.isZero(x) then
            rt.checkAlloc((big.bitLength(Num.num(x)).toDouble + big.bitLength(Num.den(x))) * big.toDouble(e).abs / 8)
          Num.pow(x, e, () => outOfMemory())
        }
      case "#Num.neg" =>
        nu("#Num.neg")(Num.neg)
      case "#Num.eq?" =>
        nb("#Num.eq?")((x, y) => rt.bool(Num.compare(x, y) == 0))
      case "#Num.lt?" =>
        nb("#Num.lt?")((x, y) => rt.bool(Num.compare(x, y) < 0))
      case "#Num.gt?" =>
        nb("#Num.gt?")((x, y) => rt.bool(Num.compare(x, y) > 0))
      case "#Num.le?" =>
        nb("#Num.le?")((x, y) => rt.bool(Num.compare(x, y) <= 0))
      case "#Num.ge?" =>
        nb("#Num.ge?")((x, y) => rt.bool(Num.compare(x, y) >= 0))
      case "#Num.compare" =>
        nb("#Num.compare")((x, y) => rt.order(Num.compare(x, y)))
      case "#Num.to-text" =>
        nu("#Num.to-text")(x => t(Num.show(x)))
      case "Num.to-float" =>
        nu("Num.to-float")(x => new FloatV(Num.toFloat(x)))
      case "Num.to-fixed" =>
        nb("Num.to-fixed")((n, x) => t(Num.toFixed(digitsCount(Num.truncB(n)), x)))
      case "Num.integer?" =>
        nu("Num.integer?")(x => rt.bool(Num.isInt(x)))
      case "Num.numerator" =>
        nu("Num.numerator")(x => Num.ofBig(Num.num(x)))
      case "Num.denominator" =>
        nu("Num.denominator")(x => Num.ofBig(Num.den(x)))
      case "#Num.trunc" =>
        nu("#Num.trunc")(x => Num.ofBig(Num.truncB(x)))
      case "#Num.floor" =>
        nu("#Num.floor")(Num.floor)
      case "#Num.ceil" =>
        nu("#Num.ceil")(Num.ceil)
      case "#Num.round" =>
        nu("#Num.round")(x => Num.round(x, even = true))
      case "#Num.round-away" =>
        nu("#Num.round-away")(x => Num.round(x, even = false))
      case "#Float.add" =>

        // ---- Float ----
        fb("#Float.add")(_ + _)
      case "#Float.sub" =>
        fb("#Float.sub")(_ - _)
      case "#Float.mul" =>
        fb("#Float.mul")(_ * _)
      case "#Float.div" =>
        fb("#Float.div")(_ / _)
      case "#Float.mod" =>
        fb("#Float.mod")((a, b) => { val q = Math.abs(b); a - q * Math.floor(a / q) })
      case "#Float.pow" =>
        fb("#Float.pow")(Math.pow)
      case "#Float.neg" =>
        // ~ and abs change only the sign bit (~ nan has a negative sign)
        p("#Float.neg", 1)((m, a) => new FloatV(java.lang.Double.longBitsToDouble(java.lang.Double.doubleToRawLongBits(flt(m, a(0))) ^ Long.MinValue)))
      case "#Float.eq?" =>
        fc("#Float.eq?")(_ == _)
      case "#Float.lt?" =>
        fc("#Float.lt?")(_ < _)
      case "#Float.gt?" =>
        fc("#Float.gt?")(_ > _)
      case "#Float.le?" =>
        fc("#Float.le?")(_ <= _)
      case "#Float.ge?" =>
        fc("#Float.ge?")(_ >= _)
      case "#Float.to-text" =>
        p("#Float.to-text", 1)((m, a) => t(floatText(flt(m, a(0)))))
      case "#Float.inspect" =>
        p("#Float.inspect", 1)((m, a) => t(FloatV.show(flt(m, a(0)))))
      case "Float.to-fixed" =>
        p("Float.to-fixed", 2)((m, a) => t(floatToFixed(int(m, a(0)), flt(m, a(1)))))
      case "Float.to-num" =>
        p("Float.to-num", 1)((m, a) => Num.ofFloat(flt(m, a(0))))
      case "#Float.nan" =>
        const("#Float.nan")(new FloatV(Double.NaN))
      case "#Float.inf" =>
        const("#Float.inf")(new FloatV(Double.PositiveInfinity))
      case "Float.total-compare" =>
        p("Float.total-compare", 2)((m, a) => rt.order(java.lang.Long.compare(totalKey(flt(m, a(0))), totalKey(flt(m, a(1))))))
      case "#Float.abs" =>
        p("#Float.abs", 1)((m, a) => new FloatV(java.lang.Double.longBitsToDouble(java.lang.Double.doubleToRawLongBits(flt(m, a(0))) & Long.MaxValue)))
      case "#Math.sqrt" =>
        fu("#Math.sqrt")(Math.sqrt)
      case "#Math.exp" =>
        fu("#Math.exp")(Math.exp)
      case "#Math.log" =>
        fu("#Math.log")(Math.log)
      case "#Math.sin" =>
        fu("#Math.sin")(Math.sin)
      case "#Math.cos" =>
        fu("#Math.cos")(Math.cos)
      case "#Math.tan" =>
        fu("#Math.tan")(Math.tan)
      case "#Math.pi" =>
        const("#Math.pi")(new FloatV(Math.PI))
      case "#Math.e" =>
        const("#Math.e")(new FloatV(2.718281828459045))
      case "#Math.floor" =>
        fu("#Math.floor")(Math.floor)
      case "#Math.ceil" =>
        fu("#Math.ceil")(Math.ceil)
      case "#Math.round" =>
        fu("#Math.round")(roundEven)
      case "#Math.round-away" =>
        fu("#Math.round-away")(roundAway)
      case "Math.pow" =>
        fb("Math.pow")(Math.pow)
      case "#Test.eq-reason" =>
        p("#Test.eq-reason", 3)((m, a) => t(s"${txt(m, a(0))}: actual ${txt(m, a(1))}, expected ${txt(m, a(2))}"))
      case "#Text.concat" =>

        // ---- Text ----
        tb("#Text.concat") { (x, y) =>
          rt.checkAlloc(x.length.toDouble + y.length.toDouble)
          t(x + y)
        }
      case "#Text.length" =>
        tu("#Text.length")(s => Num.small(Grapheme.length(s)))
      case "Text.get" =>
        p("Text.get", 2)((m, a) =>
          val s = txt(m, a(1))
          idx(m, a(0)).flatMap(i => TextFns.nth(s, i)).fold(rt.none)(g => rt.someV(t(g))))
      case "Text.slice" =>
        p("Text.slice", 3)((m, a) =>
          val s = txt(m, a(2))
          (idx(m, a(0)), idx(m, a(1))) match
            case (Some(x), Some(y)) => TextFns.slice(s, x, y).fold(rt.none)(g => rt.someV(t(g)))
            case _ => rt.none)
      case "Text.code-points" =>
        tu("Text.code-points")(s => rt.list(TextFns.codePoints(s).map(c => Num.small(c))))
      case "Text.from-code-points" =>
        p("Text.from-code-points", 1) { (m, a) =>
          // A74-1: Unicode scalar values only (not a whole number, negative, a surrogate or above U+10FFFF: OutOfRange)
          val b = new java.lang.StringBuilder
          val ok = Coll.items(m, a(0)).forall(x => m.force(x) match
            case n: Small if n.v >= 0 && n.v <= 0x10ffff && !(n.v >= 0xd800 && n.v <= 0xdfff) =>
              b.appendCodePoint(n.v.toInt)
              if (b.length & 0xfff) == 0 then rt.checkAlloc(b.length.toDouble)
              true
            case _ => false)
          if ok then rt.ok(t(b.toString)) else err("OutOfRange")
        }
      case "#Json.parse" =>
        tu("#Json.parse")(s => JsonFns.parse(rt, s))
      case "#Json.write" =>
        p("#Json.write", 1)((m, a) => t(JsonFns.write(m, m.force(a(0)), false)))
      case "#Json.write-pretty" =>
        p("#Json.write-pretty", 1)((m, a) => t(JsonFns.write(m, m.force(a(0)), true)))
      case "#Json.of-float" =>
        p("#Json.of-float", 1)((m, a) => JsonFns.ofFloat(rt, m.force(a(0)).asInstanceOf[FloatV].v))
      // ---- Url (A76) and Time (A77) ----
      case "#Url.parse" =>
        tu("#Url.parse") { s =>
          try
            val u = UrlFns.parse(s)
            rt.ok(new Con(rt.ctors.getOrElse("Url.Url", rt.ctor("Url")), Array(t(u.scheme), t(u.host), u.port.fold(rt.none)(p => rt.someV(Num.parse(p))),
              t(u.path), rt.list(u.query.map((k, v) => rt.pair(Thunk.done(t(k)), Thunk.done(t(v))))),
              rt.maybeText(u.fragment)).map(Thunk.done)))
          catch case e: UrlFns.Bad => err("InvalidUrl", t(e.msg))
        }
      case "#Url.write" =>
        p("#Url.write", 1) { (m, a) =>
          val f = m.force(a(0)).asInstanceOf[Con].fields
          def maybe(x: Thunk): Option[Value] = m.force(x).asInstanceOf[Con] match
            case k if k.fields.length == 1 => Some(m.force(k.fields(0)))
            case _ => None
          val query = Coll.items(m, f(4)).toList.map { x =>
            val pr = m.force(x).asInstanceOf[Con]
            (txt(m, pr.fields(0)), txt(m, pr.fields(1)))
          }
          t(UrlFns.write(txt(m, f(0)), txt(m, f(1)), maybe(f(2)).map(n => Num.show(n.asInstanceOf[Num])), txt(m, f(3)), query,
            maybe(f(5)).map(_.asInstanceOf[Text].s)))
        }
      case "#Url.segments" =>
        tu("#Url.segments")(s => rt.texts(UrlFns.segments(s)))
      case "#Url.encode" =>
        tu("#Url.encode")(s => t(UrlFns.encode(s)))
      case "#Url.decode" =>
        tu("#Url.decode")(s => try rt.ok(t(UrlFns.decode(s, false))) catch case e: UrlFns.Bad => err("InvalidUrl", t(e.msg)))
      case "#Time.of-ms" =>
        nb("#Time.of-ms") { (off, ms) =>
          val f = TimeFns.ofMs(off, ms)
          new Con(rt.ctors.getOrElse("Time.DateTime", rt.ctor("DateTime")), Array[Value](Num.ofBig(f.year), Num.small(f.month), Num.small(f.day), Num.small(f.hour),
            Num.small(f.minute), Num.small(f.second), Num.small(f.ms)).map(Thunk.done))
        }
      case "#Time.to-ms" =>
        p("#Time.to-ms", 2) { (m, a) =>
          val f = m.force(a(1)).asInstanceOf[Con].fields.map(num(m, _))
          try rt.ok(TimeFns.toMs(num(m, a(0)), TimeFns.fields(f(0), f(1), f(2), f(3), f(4), f(5), f(6))))
          catch case e: TimeFns.Bad => err("InvalidTime", t(e.msg))
        }
      case "#Time.weekday" =>
        p("#Time.weekday", 1) { (m, a) =>
          val f = m.force(a(0)).asInstanceOf[Con].fields
          Num.small(TimeFns.weekday(num(m, f(0)), num(m, f(1)), num(m, f(2))))
        }
      case "#Time.parse-iso" =>
        tu("#Time.parse-iso")(s => try rt.ok(TimeFns.parseIso(s)) catch case e: TimeFns.Bad => err("InvalidTime", t(e.msg)))
      case "#Time.write-iso" =>
        nb("#Time.write-iso")((off, ms) => t(TimeFns.writeIso(off, ms)))
      case "Io.utc-offset" =>
        action("Io.utc-offset", 0)((_, _) => Num.small(Platform.utcOffsetMinutes()))
      case "Text.to-num" =>
        tu("Text.to-num") { s =>
          rana.syntax.NumLit.parse(s) match
            case rana.syntax.NumLit.Result.N(q) => rt.ok(q)
            case rana.syntax.NumLit.Result.TooBig => err("OutOfRange")
            case _ => err("InvalidNumber")
        }
      case "#Text.eq?" =>
        tb("#Text.eq?")((x, y) => rt.bool(x == y))
      case "Text.join" =>
        p("Text.join", 2) { (m, a) =>
          val sep = txt(m, a(0))
          val parts = Coll.items(m, a(1)).map(x => txt(m, x))
          val total = parts.foldLeft(0.0)((acc, x) => acc + x.length) + math.max(0, parts.length - 1).toDouble * sep.length
          rt.checkAlloc(total)
          t(parts.mkString(sep))
        }
      case "Text.split" =>
        tb("Text.split")((sep, s) => rt.texts(TextFns.split(sep, s)))
      case "Text.lines" =>
        tu("Text.lines")(s => rt.texts(TextFns.lines(s)))
      case "Text.words" =>
        tu("Text.words")(s => rt.texts(TextFns.words(s)))
      case "Text.graphemes" =>
        tu("Text.graphemes") { s =>
          // the list is about a hundred bytes a cluster (the text, its value, the cell and its thunk): checked before
          // it is made (10,000,000 clusters are about 1 GB)
          val b = rana.text.Grapheme.bounds(s)
          rt.checkAlloc((b.length - 1).toDouble * 100)
          rt.texts(Array.tabulate(b.length - 1)(k => s.substring(b(k), b(k + 1))))
        }
      case "Text.trim" =>
        tu("Text.trim")(s => t(TextFns.trim(s)))
      case "Text.trim-start" =>
        tu("Text.trim-start")(s => t(TextFns.trimStart(s)))
      case "Text.trim-end" =>
        tu("Text.trim-end")(s => t(TextFns.trimEnd(s)))
      case "Text.upper" =>
        tu("Text.upper")(s => t(TextFns.upper(s)))
      case "Text.lower" =>
        tu("Text.lower")(s => t(TextFns.lower(s)))
      case "Text.starts-with?" =>
        tb("Text.starts-with?")((x, s) => rt.bool(TextFns.startsWith(x, s)))
      case "Text.ends-with?" =>
        tb("Text.ends-with?")((x, s) => rt.bool(TextFns.endsWith(x, s)))
      case "Text.contains?" =>
        tb("Text.contains?")((x, s) => rt.bool(TextFns.contains(x, s)))
      case "Text.index-of" =>
        tb("Text.index-of")((x, s) => TextFns.indexOf(x, s).fold(rt.none)(i => rt.someV(Num.small(i))))
      case "Text.replace" =>
        p("Text.replace", 3) { (m, a) =>
          val from = txt(m, a(0))
          val to = txt(m, a(1))
          val s = txt(m, a(2))
          if from.isEmpty then t(s)
          else
            val parts = TextFns.split(from, s)
            val total = parts.foldLeft(0.0)((acc, x) => acc + x.length) + math.max(0, parts.length - 1).toDouble * to.length
            rt.checkAlloc(total)
            t(parts.mkString(to))
        }
      case "Text.repeat" =>
        p("Text.repeat", 2) { (m, a) =>
          val n = int(m, a(0))
          val s = txt(m, a(1))
          if big.signum(n) > 0 && s.nonEmpty then rt.checkAlloc(big.toDouble(n) * TextFns.utf8(s).length)
          if big.signum(n) <= 0 || s.isEmpty then t("")
          else if big.bitLength(n) > 40 || big.toLong(n) * s.length > (1L << 29) then outOfMemory()
          else t(s * big.toLong(n).toInt)
        }
      case "#Text.reverse" =>
        tu("#Text.reverse")(s => t(TextFns.reverse(s)))
      case "Text.pad-start" =>
        pad("Text.pad-start", TextFns.padStart)
      case "Text.pad-end" =>
        pad("Text.pad-end", TextFns.padEnd)
      case "#Text.empty?" =>
        tu("#Text.empty?")(s => rt.bool(s.isEmpty))
      case "#Text.lt?" =>
        tb("#Text.lt?")((x, y) => rt.bool(TextFns.compare(x, y) < 0))
      case "#Text.gt?" =>
        tb("#Text.gt?")((x, y) => rt.bool(TextFns.compare(x, y) > 0))
      case "#Text.le?" =>
        tb("#Text.le?")((x, y) => rt.bool(TextFns.compare(x, y) <= 0))
      case "#Text.ge?" =>
        tb("#Text.ge?")((x, y) => rt.bool(TextFns.compare(x, y) >= 0))
      case "#Text.compare" =>
        tb("#Text.compare")((x, y) => rt.order(TextFns.compare(x, y)))
      case "#Text.quote" =>
        tu("#Text.quote")(s => t(quoteText(s)))
      case "#inspect-field" =>
        tu("#inspect-field")(s => t(showField(s)))
      case "Path.join" =>

        // ---- Path ----
        tb("Path.join")((x, y) => t(PathFns.join(x, y)))
      case "Path.join-all" =>
        p("Path.join-all", 1)((m, a) => t(PathFns.joinAll(Coll.items(m, a(0)).map(x => txt(m, x)).toList)))
      case "Path.split" =>
        tu("Path.split")(s => rt.texts(PathFns.split(s)))
      case "Path.parent" =>
        tu("Path.parent")(s => rt.maybeText(PathFns.parent(s)))
      case "Path.name" =>
        tu("Path.name")(s => rt.maybeText(PathFns.name(s)))
      case "Path.stem" =>
        tu("Path.stem")(s => rt.maybeText(PathFns.stem(s)))
      case "Path.extension" =>
        tu("Path.extension")(s => rt.maybeText(PathFns.extension(s)))
      case "Path.with-name" =>
        tb("Path.with-name")((n, s) => t(PathFns.withName(n, s)))
      case "Path.with-stem" =>
        tb("Path.with-stem")((n, s) => t(PathFns.withStem(n, s)))
      case "Path.with-extension" =>
        tb("Path.with-extension")((n, s) => t(PathFns.withExtension(n, s)))
      case "Path.absolute?" =>
        tu("Path.absolute?")(s => rt.bool(PathFns.absolute(s)))
      case "Path.normalize" =>
        tu("Path.normalize")(s => t(PathFns.normalize(s)))
      case "Path.relative-to" =>
        tb("Path.relative-to")((b, s) => rt.maybeText(PathFns.relativeTo(b, s)))
      case "Path.under?" =>
        tb("Path.under?")((b, s) => rt.bool(PathFns.under(b, s)))
      case "Array.empty" =>

        // ---- Array, Bytes ----
        const("Array.empty")(new ArrayV(Machine.NoArgs))
      case "Array.push" =>
        p("Array.push", 2, List(0))((m, a) => new ArrayV(arr(m, a(1)) :+ a(0)))
      case "Array.get" =>
        p("Array.get", 2)((m, a) =>
          val xs = arr(m, a(1))
          idx(m, a(0)) match
            case Some(i) if i >= 0 && i < xs.length => rt.some(xs(i))
            case _ => rt.none)
      case "Array.set" =>
        p("Array.set", 3, List(1))((m, a) =>
          val xs = arr(m, a(2))
          idx(m, a(0)) match
            case Some(i) if i >= 0 && i < xs.length =>
              val c = xs.clone()
              c(i) = a(1)
              rt.someV(new ArrayV(c))
            case _ => rt.none)
      case "#Array.length" =>
        p("#Array.length", 1)((m, a) => Num.small(arr(m, a(0)).length))
      case "#Array.to-list" =>
        p("#Array.to-list", 1)((m, a) => rt.listOf(arr(m, a(0))))
      case "Array.of" =>
        p("Array.of", 1)((m, a) => new ArrayV(Coll.items(m, a(0)).toArray))
      case "#List.concat" =>
        p("#List.concat", 1)((m, a) => rt.listOf(Coll.items(m, a(0)).flatMap(x => Coll.items(m, x))))
      case "#Bytes.length" =>
        p("#Bytes.length", 1)((m, a) => Num.small(byt(m, a(0)).length))
      case "Bytes.get" =>
        p("Bytes.get", 2)((m, a) =>
          val b = byt(m, a(1))
          idx(m, a(0)) match
            case Some(i) if i >= 0 && i < b.length => rt.someV(Num.small(b(i) & 0xff))
            case _ => rt.none)
      case "Bytes.slice" =>
        p("Bytes.slice", 3)((m, a) =>
          val b = byt(m, a(2))
          (idx(m, a(0)), idx(m, a(1))) match
            case (Some(x), Some(y)) if x >= 0 && x <= y && y <= b.length => rt.checkAlloc((y - x).toDouble); rt.someV(bytesV(b.slice(x, y)))
            case _ => rt.none)
      case "#Bytes.concat" =>
        p("#Bytes.concat", 2) { (m, a) =>
          val x = byt(m, a(0))
          val y = byt(m, a(1))
          rt.checkAlloc(x.length.toDouble + y.length.toDouble)
          bytesV(x ++ y)
        }
      case "Bytes.of" =>
        p("Bytes.of", 1) { (m, a) =>
          val b256 = big.ofLong(256)
          val xs = Coll.items(m, a(0))
          rt.checkAlloc(xs.length.toDouble)
          bytesV(xs.map(x => big.toLong(erem(int(m, x), b256)).toByte).toArray)
        }
      case "Bytes.to-nums" =>
        p("Bytes.to-nums", 1)((m, a) => rt.list(byt(m, a(0)).map(x => Num.small(x & 0xff))))
      case "Bytes.of-text" =>
        tu("Bytes.of-text") { s => rt.checkAlloc(s.length.toDouble); bytesV(TextFns.utf8(s)) }
      case "Bytes.to-text" =>
        p("Bytes.to-text", 1) { (m, a) =>
          val b = byt(m, a(0))
          rt.checkAlloc(b.length.toDouble)
          TextFns.decodeUtf8(b).fold(err("InvalidUtf8"))(s => rt.ok(t(s)))
        }
      case "Bytes.to-hex" =>
        p("Bytes.to-hex", 1) { (m, a) =>
          val b = byt(m, a(0))
          rt.checkAlloc(b.length.toDouble * 2)
          t(hexOf(b))
        }
      case "Bytes.of-hex" =>
        tu("Bytes.of-hex") { s =>
          def hex(c: Char) = Character.digit(c, 16)
          if s.length % 2 != 0 || s.exists(c => hex(c) < 0 || c > 'f') then err("InvalidNumber")
          else
            rt.checkAlloc(s.length.toDouble / 2)
            rt.ok(bytesV(Array.tabulate(s.length / 2)(i => (hex(s(2 * i)) * 16 + hex(s(2 * i + 1))).toByte)))
        }
      case "#Bytes.eq?" =>
        p("#Bytes.eq?", 2)((m, a) => rt.bool(java.util.Arrays.equals(byt(m, a(0)), byt(m, a(1)))))
      case "#Bytes.compare" =>
        p("#Bytes.compare", 2)((m, a) => rt.order(compareBytes(byt(m, a(0)), byt(m, a(1)))))
      case "#Bytes.inspect" =>
        p("#Bytes.inspect", 1) { (m, a) =>
          val b = byt(m, a(0))
          rt.checkAlloc(b.length.toDouble * 2)
          t("Bytes.of [" + b.map(x => (x & 0xff).toString).mkString(" ") + "]")
        }
      case "strict" =>

        // ---- evaluation order, debugging, randomness ----
        p("strict", 2, List(1))((m, a) => m.tailForce(a(1)))
      case "#strict" =>
        p("#strict", 2, List(1))((m, a) => m.tailForce(a(1)))
      case "strict-deep" =>
        p("strict-deep", 1) { (m, a) =>
          val seen = new java.util.IdentityHashMap[AnyRef, java.lang.Boolean]()
          val work = new java.util.ArrayDeque[Thunk]()
          work.push(a(0))
          while !work.isEmpty do
            val v = m.force(work.pop())
            if seen.put(v, java.lang.Boolean.TRUE) == null then
              v match
                case k: Con => k.fields.reverseIterator.foreach(work.push)
                case x: ArrayV => x.a.reverseIterator.foreach(work.push)
                case x: TreeV => Coll.toList(x.t).reverseIterator.foreach { (k, v) => work.push(v); work.push(k) }
                case _ =>
          m.tailForce(a(0))
        }
      case "Debug.trace" =>
        p("Debug.trace", 2, List(1))((m, a) => { rt.output.err(txt(m, a(0)) + "\n"); m.tailForce(a(1)) })
      case "Random.seed-of" =>
        p("Random.seed-of", 1)((m, a) => new SeedV(Xoshiro.seedOf(low64(int(m, a(0))))))
      case "#Random.int" =>
        p("#Random.int", 3) { (m, a) =>
          val (v, s) = randomInt(int(m, a(0)), int(m, a(1)), m.force(a(2)).asInstanceOf[SeedV].s)
          rt.pair(Thunk.done(Num.ofBig(v)), Thunk.done(new SeedV(s)))
        }
      case "#Random.float" =>
        p("#Random.float", 1) { (m, a) =>
          val (v, s) = Xoshiro.float(m.force(a(0)).asInstanceOf[SeedV].s)
          rt.pair(Thunk.done(new FloatV(v)), Thunk.done(new SeedV(s)))
        }
      case "#Regex.pattern" =>
        p("#Regex.pattern", 1)((m, a) => m.force(a(0)) match
          case r: RegexV => new Text(r.pat)
          case _ => Diag.internal("not a Regex"))
      case "#Regex.checked" =>
        p("#Regex.checked", 1)((m, a) => m.force(a(0)) match
          case t: Text => new RegexV(t.s)
          case _ => Diag.internal("not a Text"))
      case "Io.print" =>
        action("Io.print", 1, stdio = true)((m, a) => { rt.output.out(txt(m, a(0))); rt.unit })
      case "Io.println" =>
        action("Io.println", 1, stdio = true)((m, a) => { rt.output.out(ln(txt(m, a(0)))); rt.unit })
      case "Io.eprint" =>
        action("Io.eprint", 1, stdio = true)((m, a) => { rt.output.err(txt(m, a(0))); rt.unit })
      case "Io.eprintln" =>
        action("Io.eprintln", 1, stdio = true)((m, a) => { rt.output.err(ln(txt(m, a(0)))); rt.unit })
      case "Io.read-line" =>
        action("Io.read-line", 0, stdio = true)((_, _) => rt.readLine().fold(rt.none)(s => rt.someV(t(stripCr(lossy(s))))))
      case "Io.read-all" =>
        action("Io.read-all", 0, stdio = true)((_, _) => t(lossy(rt.readAll())))
      case "Io.read-file" =>
        action("Io.read-file", 1, fails = true) { (m, a) =>
          val path = txt(m, a(0))
          Platform.readFileBytes(path) match
            case Right(b) => TextFns.decodeUtf8(b).fold(rt.errV(rt.ioError(path + ": not valid UTF-8")))(s => rt.ok(t(s)))
            case Left(e) => rt.errV(sysErr(path, e))
        }
      case "Io.read-all-bytes" =>
        action("Io.read-all-bytes", 0)((_, _) => new BytesV(rt.readAll()))
      case "Io.read-bytes" =>
        action("Io.read-bytes", 1, fails = true)((m, a) => { val path = txt(m, a(0)); result(path, Platform.readFileBytes(path))(new BytesV(_)) })
      case "Io.write-bytes" =>
        action("Io.write-bytes", 2, fails = true)((m, a) =>
          { val path = txt(m, a(0)); result(path, Platform.writeFileBytes(path, byt(m, a(1))))(_ => rt.unit) })
      case "Io.write-file" =>
        action("Io.write-file", 2, fails = true)((m, a) =>
          { val path = txt(m, a(0)); result(path, Platform.writeFileBytes(path, TextFns.utf8(txt(m, a(1)))))(_ => rt.unit) })
      case "Io.args" =>
        action("Io.args", 0)((_, _) => rt.texts(rt.args))
      case "#entry-failed" =>
        action("#entry-failed", 1)((m, a) => rt.entryFailed(txt(m, a(0))))
      case "Io.exit" =>
        action("Io.exit", 1)((m, a) => throw new ExitCode(exitCode(m.force(a(0)))))
      case "Io.run" =>
        action("Io.run", 3, fails = true) { (m, a) =>
          val prog = txt(m, a(0))
          val args = Coll.items(m, a(1)).map(x => txt(m, x)).toList
          result(prog, Platform.runProgram(prog, args, txt(m, a(2))))((c, o, e) => rt.run(c, o, e))
        }
      case "#Io.fetch" =>
        // operations that finish later, which the OCaml rana does not have (rana.check.PrimSigs.added)
        action("#Io.fetch", 1, fails = true)((m, a) =>
          rt.fromAsync(Platform.httpGet(txt(m, a(0)))) {
            case Right(body) => rt.ok(t(body))
            case Left(msg) => rt.errV(rt.ioError(msg))
          })
      case "#Io.sleep" =>
        action("#Io.sleep", 1)((m, a) => rt.fromAsync(Platform.sleep(Num.truncB(num(m, a(0))) match
          case b if Platform.big.fitsLong(b) => Platform.big.toLong(b).max(0L)
          case _ => Long.MaxValue))(_ => rt.unit))
      case "Io.now" =>
        action("Io.now", 0)((_, _) => Num.ofLong(Math.floor(Platform.nowMs()).toLong))
      case "Io.monotonic" =>
        action("Io.monotonic", 0)((_, _) => Num.make(big.ofLong(Platform.monotonicNs()), big.ofLong(1000000)))
      case "#Io.seed" =>
        action("#Io.seed", 0) { (_, _) =>
          val s = Xoshiro.ofBytes(Platform.randomBytes(32))
          new SeedV(if s.forall(_ == 0L) then Xoshiro.seedOf(0) else s)
        }
      case "Io.env" =>
        action("Io.env", 1)((m, a) => rt.maybeText(Platform.getenv(txt(m, a(0)))))
      case "Io.list-dir" =>
        action("Io.list-dir", 1, fails = true) { (m, a) =>
          val path = txt(m, a(0))
          result(path, Platform.listDir(path))(ns => rt.texts(ns.sortWith((x, y) => TextFns.compare(x, y) < 0)))
        }
      case "Io.remove-file" =>
        action("Io.remove-file", 1, fails = true)((m, a) => { val path = txt(m, a(0)); result(path, Platform.removeFile(path))(_ => rt.unit) })
      case "Io.make-dir" =>
        action("Io.make-dir", 1, fails = true)((m, a) => { val path = txt(m, a(0)); result(path, Platform.makeDir(path))(_ => rt.unit) })
      case "Io.exists?" =>
        action("Io.exists?", 1)((m, a) => rt.bool(Platform.exists(txt(m, a(0)))))
      case "Io.file?" =>
        action("Io.file?", 1)((m, a) => rt.bool(Platform.isFile(txt(m, a(0)))))
      case "Io.dir?" =>
        action("Io.dir?", 1)((m, a) => rt.bool(Platform.isDir(txt(m, a(0)))))
      case "Io.current-dir" =>
        action("Io.current-dir", 0)((_, _) => t(Platform.currentDir()))
      case "Io.glob" =>
        action("Io.glob", 1, fails = true) { (m, a) =>
          val pat = txt(m, a(0))
          if !Platform.globSupported then rt.errV(rt.ioError(pat + ": not available in " + Platform.hostName))
          else
            PathFns.glob(pat, Platform.globNames, Platform.isDir, Platform.isLink, Platform.exists) match
              case Right(l) => rt.ok(rt.texts(l))
              case Left(dir) => rt.errV(Platform.listDir(dir) match
                case Left(e) if Platform.globNames(dir).isEmpty => sysErr(dir, e)
                case _ => rt.ioError(dir))
        }
      case "Io.real-path" =>
        action("Io.real-path", 1, fails = true)((m, a) => { val path = txt(m, a(0)); result(path, Platform.realPathOf(path))(t) })
      case "#Eff.pure" =>
        p("#Eff.pure", 1, List(0))((_, a) => new IoPure(a(0)))
      case "#Eff.then" =>
        p("#Eff.then", 2, List(0, 1))((_, a) => new IoThen(a(0), a(1)))
      case "#Eff.add-io" =>
        p("#Eff.add-io", 1, List(0))((m, a) => m.tailForce(a(0)))
      case "#Io.all" =>
        p("#Io.all", 1, List(0))((_, a) => new IoAll(a(0)))
      case "Eff.run" =>
        p("Eff.run", 1, List(0))((m, a) => m.tailRunPure(a(0)))
      case "Test.run-io" =>
        p("Test.run-io", 2, List(0, 1)) { (m, a) =>
          val input = Coll.items(m, a(0)).map(x => txt(m, x) + "\n").mkString
          val buf = new java.lang.StringBuilder
          val saved = (rt.output, rt.readLine, rt.readAll)
          var pos = 0
          rt.output = new Output:
            def out(s: String): Unit = buf.append(s)
            def err(s: String): Unit = ()
          rt.readLine = () =>
            if pos >= input.length then None
            else
              val e = input.indexOf('\n', pos) match { case -1 => input.length; case k => k + 1 }
              val l = input.substring(pos, e)
              pos = e
              Some(TextFns.utf8(l))
          rt.readAll = () => { val r = input.substring(math.min(pos, input.length)); pos = input.length; TextFns.utf8(r) }
          val v =
            try m.runEff(a(1), Machine.KEffBase.stdio)
            finally { rt.output = saved._1; rt.readLine = saved._2; rt.readAll = saved._3 }
          val text = buf.toString
          val lines = if text.isEmpty then Nil else (if text.endsWith("\n") then text.dropRight(1) else text).split("\n", -1).toList
          rt.pair(Thunk.done(rt.texts(lines)), Thunk.done(v))
        }
      case _ =>
        val e = coll.entry(name)
        if e != null then defs(name) = new PrimDef(name, e._2, strictBits(e._2, e._3), e._4)
        else regex.get(name).foreach((k, f) => p(name, k)(f))

