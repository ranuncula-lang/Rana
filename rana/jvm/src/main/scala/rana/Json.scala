package rana

/** A small JSON reader and writer for rana lsp (a port of the OCaml rana's bin/json.ml). */
enum Json:
  case Null
  case Bool(v: Boolean)
  case Num(v: Long)
  case Real(v: Double)
  case Str(v: String)
  case Arr(l: List[Json])
  case Obj(l: List[(String, Json)])

  def member(k: String): Json = this match
    case Obj(l) => l.collectFirst { case (`k`, v) => v }.getOrElse(Null)
    case _ => Null
  def path(ks: String*): Json = ks.foldLeft(this)(_.member(_))
  def str: Option[String] = this match { case Str(s) => Some(s); case _ => None }
  def int: Option[Long] = this match { case Num(v) => Some(v); case Real(f) => Some(f.toLong); case _ => None }

  override def toString: String = { val b = new java.lang.StringBuilder; Json.write(b, this); b.toString }

object Json:
  final class ParseError(msg: String) extends Exception(msg, null, false, false)

  def parse(s: String): Json =
    val n = s.length
    var i = 0
    def peek: Char = if i < n then s.charAt(i) else '\u0000'
    def ws(): Unit = while i < n && (s.charAt(i) == ' ' || s.charAt(i) == '\t' || s.charAt(i) == '\n' || s.charAt(i) == '\r') do i += 1
    def fail(m: String): Nothing = throw new ParseError(m)
    def expect(c: Char): Unit = { ws(); if peek != c then fail(s"expected '$c' at $i"); i += 1 }
    def lit(w: String, v: Json): Json = if s.startsWith(w, i) then { i += w.length; v } else fail("bad literal")
    def hex4(): Int =
      if i + 4 > n then fail("bad \\u")
      val v = try Integer.parseInt(s.substring(i, i + 4), 16) catch case _: NumberFormatException => fail("bad \\u")
      i += 4
      v
    def str(): String =
      expect('"')
      val b = new java.lang.StringBuilder
      var done = false
      while !done do
        if i >= n then fail("unterminated string")
        val c = s.charAt(i)
        i += 1
        if c == '"' then done = true
        else if c == '\\' then
          if i >= n then fail("unterminated string")
          val e = s.charAt(i)
          i += 1
          e match
            case 'n' => b.append('\n')
            case 't' => b.append('\t')
            case 'r' => b.append('\r')
            case 'b' => b.append('\b')
            case 'f' => b.append('\f')
            case 'u' =>
              var u = hex4()
              if u >= 0xd800 && u < 0xdc00 && i + 6 <= n && s.charAt(i) == '\\' && s.charAt(i + 1) == 'u' then
                i += 2
                val l = hex4()
                u = 0x10000 + ((u - 0xd800) << 10) + (l - 0xdc00)
              val valid = u >= 0 && u <= 0x10ffff && !(u >= 0xd800 && u < 0xe000)
              b.appendCodePoint(if valid then u else 0xfffd)
            case c => b.append(c)
        else b.append(c)
      b.toString
    def value(): Json =
      ws()
      peek match
        case '{' =>
          i += 1; ws()
          if peek == '}' then { i += 1; Obj(Nil) }
          else
            val acc = List.newBuilder[(String, Json)]
            var more = true
            while more do
              val k = str()
              expect(':')
              val v = value()
              acc += ((k, v))
              ws()
              peek match
                case ',' => i += 1; ws()
                case '}' => i += 1; more = false
                case _ => fail("expected , or }")
            Obj(acc.result())
        case '[' =>
          i += 1; ws()
          if peek == ']' then { i += 1; Arr(Nil) }
          else
            val acc = List.newBuilder[Json]
            var more = true
            while more do
              acc += value()
              ws()
              peek match
                case ',' => i += 1
                case ']' => i += 1; more = false
                case _ => fail("expected , or ]")
            Arr(acc.result())
        case '"' => Str(str())
        case 't' => lit("true", Bool(true))
        case 'f' => lit("false", Bool(false))
        case 'n' => lit("null", Null)
        case _ =>
          val st = i
          while i < n && "0123456789-+.eE".indexOf(s.charAt(i)) >= 0 do i += 1
          val w = s.substring(st, i)
          if w.isEmpty then fail(s"unexpected character at $st")
          w.toLongOption match
            case Some(v) => Num(v)
            case None => w.toDoubleOption match
              case Some(f) => Real(f)
              case None => fail("bad number")
    val v = value()
    ws()
    if i != n then fail("trailing characters")
    v

  private def escape(b: java.lang.StringBuilder, s: String): Unit =
    b.append('"')
    s.foreach {
      case '"' => b.append("\\\"")
      case '\\' => b.append("\\\\")
      case '\n' => b.append("\\n")
      case '\r' => b.append("\\r")
      case '\t' => b.append("\\t")
      case c if c < 0x20 => b.append(f"\\u${c.toInt}%04x")
      case c => b.append(c)
    }
    b.append('"')

  def write(b: java.lang.StringBuilder, v: Json): Unit = v match
    case Null => b.append("null")
    case Bool(x) => b.append(x)
    case Num(x) => b.append(x)
    case Real(x) => b.append(x)
    case Str(s) => escape(b, s)
    case Arr(l) =>
      b.append('[')
      l.zipWithIndex.foreach { (x, k) => if k > 0 then b.append(','); write(b, x) }
      b.append(']')
    case Obj(l) =>
      b.append('{')
      l.zipWithIndex.foreach { case ((k, x), j) => if j > 0 then b.append(','); escape(b, k); b.append(':'); write(b, x) }
      b.append('}')
