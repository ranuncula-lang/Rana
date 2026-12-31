package rana.eval

import rana.Diag
import rana.platform.Platform.{Big, big}
import scala.collection.mutable.ArrayBuffer

/** JSON (A74-3): reading into `Json` values and writing them. Both work with stacks of their own, so deeply nested
  * documents do not use the host stack. Objects are Maps ordered as `compare` orders Text (TextFns.compare). */
object JsonFns:
  // ---------------- values ----------------

  private final class Ctors(rt: Runtime):
    private def c(n: String) = rt.ctors.getOrElse("Json." + n, rt.ctors.getOrElse(n, Diag.internal(s"the prelude does not define Json.$n")))
    val nullC = c("Null"); val boolC = c("Bool"); val numberC = c("Number"); val stringC = c("String")
    val arrayC = c("Array"); val objectC = c("Object")
    val nullV = new Con(nullC, Machine.NoArgs)
    def of(ci: rana.core.CtorInfo, v: Value): Value = new Con(ci, Array(Thunk.done(v)))

  private def ctors(rt: Runtime): Ctors = rt.jsonCtors match
    case c: Ctors => c
    case _ => val c = new Ctors(rt); rt.jsonCtors = c; c

  /** a balanced tree of sorted, distinct keys (the Map of an object) */
  private def tree(keys: Array[String], vals: Array[Value], lo: Int, hi: Int): Tree =
    if lo >= hi then null
    else
      val mid = (lo + hi) >>> 1
      Coll.node(Thunk.done(new Text(keys(mid))), Thunk.done(vals(mid)), tree(keys, vals, lo, mid), tree(keys, vals, mid + 1, hi))

  // ---------------- reading ----------------

  private final class Fail(val msg: String) extends Exception(msg, null, false, false)
  private final class TooBig extends Exception(null, null, false, false)

  /** Json.parse: Ok json, or Err (InvalidJson "line L, column C: ...") (Err OutOfRange for an exponent too large,
    * as Text.to-num) */
  def parse(rt: Runtime, s: String): Value =
    val cs = ctors(rt)
    val n = s.length
    var i = 0
    // the place of the character at i, for messages: lines count line feeds, columns count code points
    def where(at: Int): String =
      var line = 1
      var col = 1
      var k = 0
      while k < at && k < n do
        val c = s.charAt(k)
        if c == '\n' then { line += 1; col = 1 }
        else if !Character.isLowSurrogate(c) || k == 0 || !Character.isHighSurrogate(s.charAt(k - 1)) then col += 1
        k += 1
      s"line $line, column $col"
    def fail(at: Int, msg: String): Nothing = throw new Fail(s"${where(at)}: $msg")
    def what(at: Int): String =
      if at >= n then "the end of the input"
      else
        val c = s.codePointAt(at)
        if c < 0x20 || c == 0x7f then f"U+$c%04X" else s"'${new String(Character.toChars(c))}'"
    def skipWs(): Unit =
      while i < n && { val c = s.charAt(i); c == ' ' || c == '\t' || c == '\n' || c == '\r' } do i += 1
    def expect(c: Char, desc: String): Unit =
      if i < n && s.charAt(i) == c then i += 1 else fail(i, s"expected $desc, found ${what(i)}")
    def hexDigit(c: Char): Int =
      if c >= '0' && c <= '9' then c - '0'
      else if c >= 'a' && c <= 'f' then c - 'a' + 10
      else if c >= 'A' && c <= 'F' then c - 'A' + 10
      else -1
    def hex4(at: Int): Int =
      if at + 4 > n then fail(at, "expected four hexadecimal digits after \\u")
      var v = 0
      var k = at
      while k < at + 4 do
        val d = hexDigit(s.charAt(k))
        if d < 0 then fail(k, s"expected four hexadecimal digits after \\u, found ${what(k)}")
        v = v * 16 + d
        k += 1
      v
    def readString(): String =
      val start = i
      i += 1 // the opening quote
      val b = new java.lang.StringBuilder
      var done = false
      while !done do
        if i >= n then fail(start, "this string is not closed")
        val c = s.charAt(i)
        if c == '"' then { i += 1; done = true }
        else if c == '\\' then
          if i + 1 >= n then fail(start, "this string is not closed")
          s.charAt(i + 1) match
            case '"' => b.append('"'); i += 2
            case '\\' => b.append('\\'); i += 2
            case '/' => b.append('/'); i += 2
            case 'b' => b.append('\b'); i += 2
            case 'f' => b.append('\f'); i += 2
            case 'n' => b.append('\n'); i += 2
            case 'r' => b.append('\r'); i += 2
            case 't' => b.append('\t'); i += 2
            case 'u' =>
              val u = hex4(i + 2)
              if u >= 0xd800 && u <= 0xdbff then
                if i + 7 < n && s.charAt(i + 6) == '\\' && s.charAt(i + 7) == 'u' then
                  val lo = hex4(i + 8)
                  if lo >= 0xdc00 && lo <= 0xdfff then { b.appendCodePoint(0x10000 + ((u - 0xd800) << 10) + (lo - 0xdc00)); i += 12 }
                  else fail(i, f"unpaired surrogate \\u$u%04X (a high surrogate must be followed by a low one)")
                else fail(i, f"unpaired surrogate \\u$u%04X (a high surrogate must be followed by a low one)")
              else if u >= 0xdc00 && u <= 0xdfff then fail(i, f"unpaired surrogate \\u$u%04X (a low surrogate without a high one)")
              else { b.append(u.toChar); i += 6 }
            case _ => fail(i, s"invalid escape \\${new String(Character.toChars(s.codePointAt(i + 1)))}")
        else if c < 0x20 then fail(i, f"the control character U+${c.toInt}%04X must be escaped in a string")
        else { b.append(c); i += 1 }
      b.toString
    def lazyNum(mant: String, neg: Boolean, e10: Int): Thunk =
      val prim = new PrimDef("#Json.num", 1, 0, (_, _) => {
        val m0 = big.parse(mant)
        val m = if neg then big.neg(m0) else m0
        if e10 >= 0 then Num.ofBig(big.mul(m, big.pow10(e10))) else Num.make(m, big.pow10(-e10))
      })
      new Thunk(new rana.ir.App(new rana.ir.Lit(new PrimV(prim, Machine.NoArgs)), Array(new rana.ir.Lit(Num.zero))), null, null)
    def readNumber(): Value =
      val start = i
      def digits(): Int = { val a = i; while i < n && s.charAt(i) >= '0' && s.charAt(i) <= '9' do i += 1; i - a }
      if i < n && s.charAt(i) == '-' then i += 1
      val intStart = i
      if i < n && s.charAt(i) == '0' then
        i += 1
        if i < n && s.charAt(i) >= '0' && s.charAt(i) <= '9' then fail(intStart, "a number cannot start with 0 followed by digits")
      else if digits() == 0 then fail(i, s"expected a digit, found ${what(i)}")
      val intEnd = i
      var fracStart = i
      var fracEnd = i
      if i < n && s.charAt(i) == '.' then
        i += 1
        fracStart = i
        if digits() == 0 then fail(i, s"expected a digit after '.', found ${what(i)}")
        fracEnd = i
      var exp = 0L
      if i < n && (s.charAt(i) == 'e' || s.charAt(i) == 'E') then
        i += 1
        val neg = i < n && s.charAt(i) == '-'
        if i < n && (s.charAt(i) == '-' || s.charAt(i) == '+') then i += 1
        val ds = i
        if digits() == 0 then fail(i, s"expected a digit in the exponent, found ${what(i)}")
        // more digits than any exponent Rana accepts: too large
        val e = if i - ds > 9 then Long.MaxValue / 4 else s.substring(ds, i).toLong
        exp = if neg then -e else e
      val mant = s.substring(intStart, intEnd) + s.substring(fracStart, fracEnd)
      val e10 = exp - (fracEnd - fracStart)
      val neg = s.charAt(start) == '-'
      if mant.forall(_ == '0') then cs.of(cs.numberC, Num.zero)
      else if math.abs(exp) > rana.syntax.NumLit.maxExponent then throw new TooBig
      else if e10 == 0 && mant.length <= 18 then
        val v = java.lang.Long.parseLong(mant)
        cs.of(cs.numberC, Num.small(if neg then -v else v))
      else new Con(cs.numberC, Array(lazyNum(mant, neg, e10.toInt)))
    def literal(word: String, v: Value): Value =
      if s.startsWith(word, i) then { i += word.length; v }
      else fail(i, s"expected a value, found ${what(i)}")

    // containers being read: an array's elements, or an object's keys and values with the key of the next value
    final class Open(val isObject: Boolean, val start: Int):
      val items = ArrayBuffer[Value]()
      val keys = ArrayBuffer[String]()
      var key: String = null
    def close(o: Open): Value =
      if !o.isObject then cs.of(cs.arrayC, rt.listOf(o.items.map(Thunk.done)))
      else
        // the last value of a key wins (A74-3-3)
        val last = new java.util.TreeMap[String, Value]((a: String, b: String) => rana.text.TextFns.compare(a, b))
        o.keys.indices.foreach(k => last.put(o.keys(k), o.items(k)))
        val ks = new Array[String](last.size)
        val vs = new Array[Value](last.size)
        var k = 0
        val it = last.entrySet.iterator
        while it.hasNext do { val e = it.next(); ks(k) = e.getKey; vs(k) = e.getValue; k += 1 }
        cs.of(cs.objectC, new TreeV(tree(ks, vs, 0, ks.length)))
    def keyAndColon(o: Open): Unit =
      skipWs()
      if i >= n || s.charAt(i) != '"' then fail(i, s"expected a key (a string), found ${what(i)}")
      o.key = readString()
      skipWs()
      expect(':', "':'")

    try
      var stack: List[Open] = Nil
      var result: Value = null
      var values = 0
      while result == null do
        values += 1
        if (values & 0xfff) == 0 then rt.checkMemory(0)
        skipWs()
        // a value
        var v: Value = null
        if i >= n then fail(i, "expected a value, found the end of the input")
        s.charAt(i) match
          case '{' =>
            i += 1
            skipWs()
            if i < n && s.charAt(i) == '}' then { i += 1; v = cs.of(cs.objectC, new TreeV(null)) }
            else { val o = new Open(true, i - 1); stack = o :: stack; keyAndColon(o) }
          case '[' =>
            i += 1
            skipWs()
            if i < n && s.charAt(i) == ']' then { i += 1; v = cs.of(cs.arrayC, rt.nil) }
            else stack = new Open(false, i - 1) :: stack
          case '"' => v = cs.of(cs.stringC, new Text(readString()))
          case 't' => v = literal("true", cs.of(cs.boolC, rt.trueV))
          case 'f' => v = literal("false", cs.of(cs.boolC, rt.falseV))
          case 'n' => v = literal("null", cs.nullV)
          case c if c == '-' || (c >= '0' && c <= '9') => v = readNumber()
          case _ => fail(i, s"expected a value, found ${what(i)}")
        // a finished value goes into the containers it closes
        while v != null do
          stack match
            case Nil => result = v; v = null
            case o :: rest =>
              if o.isObject then o.keys += o.key
              o.items += v
              v = null
              skipWs()
              if i < n && s.charAt(i) == ',' then
                i += 1
                if o.isObject then keyAndColon(o)
              else if i < n && s.charAt(i) == (if o.isObject then '}' else ']') then
                i += 1
                stack = rest
                v = close(o)
              else fail(i, s"expected ',' or '${if o.isObject then "}" else "]"}', found ${what(i)}")
      skipWs()
      if i < n then fail(i, s"unexpected ${what(i)} after the value")
      rt.ok(result)
    catch
      case f: Fail => rt.errV(rt.error("InvalidJson", new Text(f.msg)))
      case _: TooBig => rt.errV(rt.error("OutOfRange"))

  // ---------------- numbers ----------------

  /** the decimal digits (no leading or trailing zeros) and exponent of v = 0.D x 10^e as JavaScript writes numbers:
    * plain from 1e-6 up to 1e21, else with an exponent */
  private def place(neg: Boolean, d: String, e: Long): String =
    val k = d.length
    val body =
      if k <= e && e <= 21 then d + "0" * (e - k).toInt
      else if 0 < e && e <= 21 then d.substring(0, e.toInt) + "." + d.substring(e.toInt)
      else if -6 < e && e <= 0 then "0." + "0" * (-e).toInt + d
      // an exponent beyond what Json.parse reads (NumLit.maxExponent): the plain form, so that the text reads back
      else if math.abs(e - 1) > rana.syntax.NumLit.maxExponent then
        if e <= 0 then "0." + "0" * (-e).toInt + d
        else if k <= e then d + "0" * (e - k).toInt
        else d.substring(0, e.toInt) + "." + d.substring(e.toInt)
      else
        val x = e - 1
        (if k == 1 then d else d.substring(0, 1) + "." + d.substring(1)) + "e" + x.toString
    if neg then "-" + body else body

  /** A Num as a JSON number (A74-3-2): exactly when it has a finite decimal expansion, else rounded to 17
    * significant digits (half to even). A whole number is written with all its digits. */
  def numberText(q: Num): String = q match
    case s: Small => s.v.toString
    case _ if big.isOne(Num.den(q)) => big.show(Num.num(q))
    case _ =>
      val neg = Num.sign(q) < 0
      val n = { val x = Num.num(q); if neg then big.neg(x) else x }
      val d = Num.den(q)
      val two = big.ofLong(2)
      val five = big.ofLong(5)
      val (a, b, r) = Num.factor25(d)
      if big.isOne(r) then
        val k = math.max(a, b)
        val scaled =
          if a >= b then big.mul(n, big.pow(five, a - b))
          else big.shiftLeft(n, b - a)
        val digits = big.show(scaled)
        val stripped = digits.reverse.dropWhile(_ == '0').reverse
        place(neg, stripped, digits.length.toLong - k)
      else
        // 10^16 <= n * 10^s / d < 10^17
        var s = 16 - (big.show(n).length - big.show(d).length)
        def scaledQ(sh: Int) = if sh >= 0 then (big.mul(n, big.pow10(sh)), d) else (n, big.mul(d, big.pow10(-sh)))
        var (x, y) = scaledQ(s)
        while big.compare(big.quot(x, y), big.pow10(16)) < 0 do { s += 1; val t = scaledQ(s); x = t._1; y = t._2 }
        while big.compare(big.quot(x, y), big.pow10(17)) >= 0 do { s -= 1; val t = scaledQ(s); x = t._1; y = t._2 }
        var m = big.quot(x, y)
        val rem2 = big.mul(big.rem(x, y), two)
        val c = big.compare(rem2, y)
        if c > 0 || (c == 0 && !big.isZero(big.rem(m, two))) then m = big.add(m, big.one)
        val digits = big.show(m)
        val stripped = digits.reverse.dropWhile(_ == '0').reverse
        place(neg, stripped, digits.length.toLong - s)

  /** Json.of-float (A74-3): the shortest decimal that reads back as the same Float; NaN and the infinities are Null */
  def ofFloat(rt: Runtime, f: Double): Value =
    val cs = ctors(rt)
    if f.isNaN || f.isInfinite then cs.nullV
    else if f == 0 then cs.of(cs.numberC, Num.zero)
    else
      // FloatV.repr gives the shortest decimal that reads back as the same Float (including subnormals like 5e-324)
      val t = FloatV.repr(math.abs(f))
      val (m, e) = t.indexWhere(c => c == 'e' || c == 'E') match
        case -1 => (t, 0)
        case k => (t.substring(0, k), t.substring(k + 1).stripPrefix("+").toInt)
      val (ip, fp) = m.indexOf('.') match
        case -1 => (m, "")
        case k => (m.substring(0, k), m.substring(k + 1))
      val mant = big.parse(ip + fp)
      val e10 = e - fp.length
      val v = if e10 >= 0 then Num.ofBig(big.mul(mant, big.pow10(e10))) else Num.make(mant, big.pow10(-e10))
      cs.of(cs.numberC, if f < 0 then Num.neg(v) else v)

  // ---------------- writing ----------------

  private def quote(b: java.lang.StringBuilder, s: String): Unit =
    b.append('"')
    var k = 0
    while k < s.length do
      val c = s.charAt(k)
      c match
        case '"' => b.append("\\\"")
        case '\\' => b.append("\\\\")
        case '\n' => b.append("\\n")
        case '\r' => b.append("\\r")
        case '\t' => b.append("\\t")
        case '\b' => b.append("\\b")
        case '\f' => b.append("\\f")
        case _ if c < 0x20 => b.append(f"\\u${c.toInt}%04x")
        case _ => b.append(c)
      k += 1
    b.append('"')

  /** Json.write (one line, no spaces) and Json.write-pretty (two spaces of indentation) */
  def write(m: Machine, v: Value, pretty: Boolean): String =
    val b = new java.lang.StringBuilder
    // work: a value to write, or text to append (closing brackets, separators)
    final class Item(val value: Thunk, val depth: Int, val text: String)
    val work = new java.util.ArrayDeque[Item]()
    work.push(new Item(Thunk.done(v), 0, null))
    def nl(depth: Int): String = if pretty then "\n" + "  " * depth else ""
    var steps = 0
    while !work.isEmpty do
      // the text so far (two bytes a character) and the values still to write; and now and then the heap itself,
      // as the machine checks it (the values forced here and the work list are not counted otherwise)
      m.rt.checkAlloc(b.length.toDouble * 2 + work.size.toDouble * 64)
      steps += 1
      if (steps & 0xfff) == 0 then m.rt.checkMemory(0)
      val it = work.pop()
      if it.text != null then b.append(it.text)
      else
        val c = m.force(it.value).asInstanceOf[Con]
        def field = m.force(c.fields(0))
        c.info.name match
          case n if n.endsWith("Null") && c.fields.isEmpty => b.append("null")
          case n if n.endsWith("Bool") => b.append(if field.asInstanceOf[Con].info.tag == 0 then "true" else "false")
          case n if n.endsWith("Number") => b.append(numberText(field.asInstanceOf[Num]))
          case n if n.endsWith("String") => quote(b, field.asInstanceOf[Text].s)
          case n if n.endsWith("Array") =>
            val items = Coll.items(m, c.fields(0))
            if items.isEmpty then b.append("[]")
            else
              b.append('[')
              work.push(new Item(null, 0, nl(it.depth) + "]"))
              var k = items.length - 1
              while k >= 0 do
                work.push(new Item(items(k), it.depth + 1, null))
                work.push(new Item(null, 0, (if k > 0 then "," else "") + nl(it.depth + 1)))
                k -= 1
          case n if n.endsWith("Object") =>
            val pairs = ArrayBuffer[(String, Thunk)]()
            def walk(t: Tree): Unit = if t != null then { walk(t.l); pairs += ((m.force(t.k).asInstanceOf[Text].s, t.v)); walk(t.r) }
            walk(field.asInstanceOf[TreeV].t)
            if pairs.isEmpty then b.append("{}")
            else
              b.append('{')
              work.push(new Item(null, 0, nl(it.depth) + "}"))
              var k = pairs.length - 1
              while k >= 0 do
                val kb = new java.lang.StringBuilder
                kb.append(if k > 0 then "," else "").append(nl(it.depth + 1))
                quote(kb, pairs(k)._1)
                kb.append(if pretty then ": " else ":")
                work.push(new Item(pairs(k)._2, it.depth + 1, null))
                work.push(new Item(null, 0, kb.toString))
                k -= 1
          case n => Diag.internal(s"Json.write: $n is not a constructor of Json")
    b.toString
