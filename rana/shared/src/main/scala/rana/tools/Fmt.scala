package rana.tools

import rana.Source
import rana.syntax.Lexer
import rana.text.{Grapheme, UnicodeData}
import scala.collection.mutable

/** `rana fmt`: the source formatter (a port of the OCaml rana's src/fmt.ml; reference 0.14 "Tools").
  *
  * The tokens and line breaks of the source are kept (no line break is added or removed, except blank lines); only
  * the spaces between tokens and the indentation change. Indentation goes 2 per level; inside `[ ]` and `%{ }` whose
  * first element is on the line of the opening bracket, the following lines are aligned with it. Columns are counted
  * per grapheme cluster; a cluster with an East_Asian_Width W or F character counts as 2. The caller checks the
  * syntax first: a source with a syntax error is not formatted. */
object Fmt:
  /** display width per grapheme cluster */
  def width(s: String): Int =
    if s.forall(_ < 0x80) then s.length
    else
      Grapheme.clusters(s).map { c =>
        var wide = false
        c.codePoints.forEach(cp => if Grapheme.inRanges(UnicodeData.eastAsianWide, cp) then wide = true)
        if wide then 2 else 1
      }.sum

  private enum K:
    case Word, Open, Close, Comma, Colon, Glue, LamDot, Str, Comment

  /** a token, the line breaks before it, the spaces before it on its line */
  private final case class Tk(k: K, s: String, nl: Int, sp: Int)

  private def scan(cps: Array[Int], start: Int, src: Source): Array[Tk] =
    val n = cps.length
    val toks = mutable.ArrayBuffer[Tk]()
    var i = start
    var nl = 0
    var sp = 0
    // lambda parameters: the depth of brackets where a `\` was seen, until its `.`
    var depth = 0
    var lam: Option[Int] = None
    def str(a: Int, z: Int) = new String(cps, a, z - a)
    def push(k: K, s: String): Unit = { toks += Tk(k, s, nl, sp); nl = 0; sp = 0 }
    def wordEnd(j: Int): Int = { var k = j; while k < n && !Lexer.isDelimChar(cps(k)) do k += 1; k }
    while i < n do
      val c = cps(i)
      if c == '\n' then { nl += 1; sp = 0; i += 1 }
      else if c == ' ' || c == '\t' || c == '\r' then { sp += 1; i += 1 }
      else if c == ';' then
        var e = i
        while e < n && cps(e) != '\n' do e += 1
        var k = e
        while k > i && (cps(k - 1) == ' ' || cps(k - 1) == '\t' || cps(k - 1) == '\r') do k -= 1
        push(K.Comment, str(i, k))
        i = e
      else if c == '"' then
        val e = Lexer.stringEnd(src, i)
        push(K.Str, str(i, e))
        i = e
      else if c == '(' || c == '[' || c == '{' then { push(K.Open, str(i, i + 1)); depth += 1; i += 1 }
      else if c == ')' || c == ']' || c == '}' then { push(K.Close, str(i, i + 1)); depth -= 1; i += 1 }
      else if c == ',' then { push(K.Comma, ","); i += 1 }
      else if c == ':' then { push(K.Colon, ":"); i += 1 }
      else if c == '\\' || c == '@' then
        if c == '\\' then lam = Some(depth)
        push(K.Glue, str(i, i + 1))
        i += 1
      else
        val e = wordEnd(i)
        val w = str(i, e)
        if w == "!" then { push(K.Glue, w); i = e } // the mark of a strict field (A62)
        else if (w == "%" && e < n && cps(e) == '{') || ((w == "#record" || w == "#copy" || w == "#re") && e < n && cps(e) == '(') then
          push(K.Open, w + str(e, e + 1))
          depth += 1
          i = e + 1
        else
          val dot = w.indexOf('.')
          lam match
            case Some(d) if d == depth && dot >= 0 =>
              // the `.` that ends the parameters of a lambda; the rest of the word is the start of the body
              val k = w.codePointCount(0, dot)
              if k > 0 then push(K.Word, w.substring(0, dot))
              push(K.LamDot, ".")
              lam = None
              i = i + k + 1
            case _ => push(K.Word, w); i = e
    toks.toArray

  private enum FK:
    case Block, Row, Br

  /** an open bracket: the indent of its line, its kind, the column of its first element (`[ ]`, `%{ }`), and for
    * blocks whether the next token starts an item, and the indent of items */
  private final class Frame(val ind: Int, val kind: FK, var align: Option[Int], val items: Int, var atItem: Boolean)

  def format(text: String): String =
    val src = new Source("fmt", text)
    val cps = src.cps
    val start = Lexer.startOffset(cps)
    val toks = scan(cps, start, src)
    val n = toks.length
    val b = new java.lang.StringBuilder(text.length + 64)
    b.append(new String(cps, 0, start))
    var col = 0
    var lineInd = 0
    def put(s: String): Unit =
      b.append(s)
      s.lastIndexOf('\n') match
        case -1 => col += width(s)
        case k => col = width(s.substring(k + 1))
    var stack = List(new Frame(0, FK.Block, None, 0, true))
    def top = stack.head
    def indentOf(t: Tk): Int =
      val f = top
      if t.k == K.Close then f.ind
      else f.kind match
        case FK.Block => if f.atItem then f.items else f.items + 2
        case FK.Row => f.ind + 2
        case FK.Br => f.align.getOrElse(f.ind + 2)
    def space(p: Tk, t: Tk): String =
      val f = top
      if t.k == K.Comment then " " * math.max(1, t.sp)
      else if p.k == K.Open && t.k == K.Close then ""
      else if p.k == K.Open then (if p.s == "{" && f.kind == FK.Block then " " else "")
      else if p.k == K.Glue then ""
      else if t.k == K.Close then (if t.s == "}" && f.kind == FK.Block then " " else "")
      else if t.k == K.Comma || t.k == K.Colon || t.k == K.LamDot then ""
      else if p.k == K.Word && (p.s == ".." || p.s == "~") && t.sp == 0 then ""
      else " "
    val shebang = Lexer.shebangEnd(cps).isDefined
    var idx = 0
    while idx < n do
      val t = toks(idx)
      if idx == 0 || t.nl > 0 then
        val ind =
          if t.k == K.Comment then
            // a comment on its own line: the indent of the next line of code
            var j = idx + 1
            while j < n && toks(j).k == K.Comment do j += 1
            if j < n then indentOf(toks(j)) else indentOf(t)
          else indentOf(t)
        if idx > 0 || shebang then b.append("\n" * math.max(1, math.min(t.nl, 2)))
        b.append(" " * ind)
        col = ind
        lineInd = ind
      else put(space(toks(idx - 1), t))
      put(t.s)
      val f = top
      t.k match
        case K.Comment | K.Close =>
        case K.Comma => if f.kind == FK.Block then f.atItem = true
        case _ => if f.kind == FK.Block then f.atItem = false
      t.k match
        case K.Open =>
          val row = t.s == "{" && idx > 0 && { val p = toks(idx - 1); p.k == K.Word && (p.s == "Eff" || (p.s.length > 4 && p.s.endsWith(".Eff"))) }
          val kind = if row then FK.Row else if t.s == "{" then FK.Block else FK.Br
          val align =
            if (t.s == "[" || t.s == "%{") && idx + 1 < n && toks(idx + 1).nl == 0 && toks(idx + 1).k != K.Comment && toks(idx + 1).k != K.Close
            then Some(col)
            else None
          stack = new Frame(lineInd, kind, align, lineInd + 2, true) :: stack
        case K.Close => stack match { case _ :: (r @ (_ :: _)) => stack = r; case _ => }
        case _ =>
      idx += 1
    if n > 0 then b.append('\n')
    b.toString
