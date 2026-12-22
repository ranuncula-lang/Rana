package rana.syntax

import rana.{Cp, Diag, Pos, Source}
import rana.eval.Num
import rana.text.{Grapheme, UnicodeData}
import scala.collection.mutable.ArrayBuffer

/** Lexical analysis (reference "Lexical rules" and "Separating items").
  *
  *   - `;` starts a comment up to the end of the line. Whitespace is space, tab and line break (LF or CRLF).
  *   - Blocks are { } and the file itself. A `,` directly inside a block ends an item (a Comma token). Inside
  *     ( ) [ ] %{ } #record( #copy( #re( a `,` is an error.
  *   - Strings may contain `\( expression )`: the code inside is lexed up to the matching `)` (Interp parts). */
enum Tok:
  case Name(s: String)                   // lowercase, uppercase, symbol and full names; `_` alone
  case Kw(s: String)                     // reserved words
  case Sym(s: String)                    // \ . -> <- | .. ..= @ : ! ( ) { } [ ] %{ #record( #copy( #re(
  case NumT(v: Num)
  case FloatT(v: Double)
  case Str(s: String)
  case Interp(parts: List[Part])
  case Comma
  case Eof

enum Part:
  case PText(s: String)
  case PCode(toks: Vector[Token], off: Int)  // tokens of the code and the offset of `\(`

final case class Token(tok: Tok, pos: Pos, lineStart: Boolean, stop: Int)

object Lexer:
  val keywords: Set[String] =
    Set("type", "alias", "case", "if", "where", "has", "derive", "deprecated", "do", "project", "extern", "effect", "handle", "resume")

  def isKeyword(w: String): Boolean = keywords.contains(w)

  def err(p: Pos, code: String, msg: String): Nothing = Diag.syntax(p, code, msg)

  private def isSpace(c: Int) = c == ' ' || c == '\t' || c == '\n' || c == '\r'
  private def isDigit(c: Char) = c >= '0' && c <= '9'

  def unicodeSpace(c: Int): Boolean =
    c == 0x0b || c == 0x0c || c == 0x85 || c == 0xa0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200a) ||
      c == 0x2028 || c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000

  /** the table's ASCII part is U+0000..U+0020 and U+007F (tested in LibTests); the table itself is decoded only for
    * other code points, which saves its decoding at startup */
  private def isInvisible(c: Int) = if c < 0x80 then c <= 0x20 || c == 0x7f else Grapheme.inRanges(UnicodeData.invisible, c)
  private def isTag(c: Int) = c >= 0xe0020 && c <= 0xe007e

  /** offset and code point of a disallowed invisible character in cps(a until b). Only parts of emoji sequences are
    * allowed: U+200D between emoji, U+FE0F right after Extended_Pictographic, and the tag sequence after U+1F3F4. */
  def invisibleIn(cps: Array[Int], a: Int, b: Int): Option[(Int, Int)] =
    def cp(k: Int) = if k >= a && k < b then cps(k) else -1
    def allowed(k: Int): Boolean = cp(k) match
      case 0x200d =>
        var p = cp(k - 1)
        if p == 0xfe0f || (p >= 0x1f3fb && p <= 0x1f3ff) then p = cp(k - 2)
        p >= 0 && Grapheme.isExtPict(p) && cp(k + 1) >= 0 && Grapheme.isExtPict(cp(k + 1))
      case 0xfe0f => cp(k - 1) >= 0 && Grapheme.isExtPict(cp(k - 1))
      case c if isTag(c) || c == 0xe007f =>
        var j = k - 1
        while j >= a && isTag(cp(j)) do j -= 1
        cp(j) == 0x1f3f4
      case _ => false
    var k = a
    while k < b do
      val c = cps(k)
      if (c <= 0x20 || c >= 0x7f) && isInvisible(c) && !allowed(k) then return Some((k, c))
      k += 1
    None

  val removedSugars: Map[String, String] = Map(
    "#ns" -> "Name: { }", "#sum" -> "type", "#case" -> "case", "#list" -> "[ ]", "#array" -> "Array.of [ ]", "#map" -> "%{ }",
    "#set" -> "Set.of [ ]", "#bytes" -> "Bytes.of [ ]", "#fmt" -> "\"... \\(x) ...\"", "#pipe" -> "|>", "#pipef" -> "|>",
    "#then" -> "do { }", "#io" -> "do { }", "#as" -> "Alias: Full.Name", "#new" -> "#record( )", "#derive" -> "a `derive` line",
    "#deprecated" -> "a `deprecated` line", "#extern" -> "extern", "#project" -> "project { }")

  /** where reading starts: after a BOM and a `#!` line */
  def startOffset(cps: Array[Int]): Int =
    val b = if cps.length > 0 && cps(0) == 0xfeff then 1 else 0
    if cps.length >= b + 2 && cps(b) == '#' && cps(b + 1) == '!' then
      var k = b
      while k < cps.length && cps(k) != '\n' do k += 1
      k
    else b

  /** checkNames = false: names are not checked against the characters the reference allows (the bracket rule of
    * inspect only asks whether a text reads as one word) */
  def tokenize(src: Source, internal: Boolean = false, checkNames: Boolean = true): Vector[Token] =
    new Lexer(src, internal, checkNames).lex(interp = false, startOffset(src.cps))._1

  /** the end (after the closing `"`) of the string literal starting at start */
  def stringEnd(src: Source, start: Int): Int = new Lexer(src, false).stringEnd(start)

  /** characters that end a word */
  def isDelimChar(c: Int): Boolean = c match
    case ' ' | '\t' | '\n' | '\r' | '(' | ')' | '[' | ']' | '{' | '}' | '"' | ';' | ',' | ':' | '\\' | '@' => true
    case _ => unicodeSpace(c)

  /** the end of a `#!` line at the start (after a BOM), if there is one */
  def shebangEnd(cps: Array[Int]): Option[Int] =
    val b = if cps.length > 0 && cps(0) == 0xfeff then 1 else 0
    if cps.length >= b + 2 && cps(b) == '#' && cps(b + 1) == '!' then Some(startOffset(cps)) else None

  def tokText(t: Tok): String = t match
    case Tok.Name(s) => s
    case Tok.Kw(s) => s
    case Tok.Sym(s) => s
    case Tok.NumT(q) => Num.show(q)
    case Tok.FloatT(f) => f.toString
    case Tok.Str(_) | Tok.Interp(_) => "string"
    case Tok.Comma => ","
    case Tok.Eof => "end of input"

private final class Lexer(src: Source, internal: Boolean, checkNames: Boolean = true):
  /** the first character (code point index) of a name segment that the reference does not allow there; `_` inside
    * an upper-case name is left to E0128 */
  private def badNameChar(seg: String): Option[Int] =
    val cps = Cp.array(seg)
    val n = cps.length
    def sym(c: Int) = "!$%&*+-/<=>?^|~".indexOf(c) >= 0
    def letter(c: Int) = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
    def digit(c: Int) = c >= '0' && c <= '9'
    if n == 0 then None
    else
      val b = if cps(0) == '_' then 1 else 0
      if b == n then None
      else
        val c0 = cps(b)
        def first(ok: Int => Boolean): Option[Int] = (b + 1 until n).find(k => !ok(cps(k)))
        if b == 0 && sym(c0) then (0 until n).find(k => !sym(cps(k)))
        else if c0 >= 'A' && c0 <= 'Z' then first(c => letter(c) || digit(c) || c == '_')
        else if (c0 >= 'a' && c0 <= 'z') || c0 >= 0x80 then
          first(c => letter(c) || digit(c) || c == '-' || c == '?' || c == '_' || c >= 0x80)
        else Some(b)

  import Lexer.*
  private val t = src.cps
  private val n = t.length

  private def isDelim(i: Int): Boolean =
    val c = t(i)
    c match
      case ' ' | '\t' | '\n' | '\r' | '(' | ')' | '[' | ']' | '{' | '}' | '"' | ';' | ',' | ':' | '\\' | '@' => true
      case _ => unicodeSpace(c)

  private def at(off: Int) = Pos(src, off)

  def stringEnd(start: Int): Int = readString(start)._1

  /** lex from start; with interp, stop at the `)` that closes the `\(` and return its offset */
  def lex(interp: Boolean, start: Int): (Vector[Token], Int) =
    val toks = ArrayBuffer[Token]()
    var stack: List[Boolean] = List(!interp) // true: a block, where `,` ends an item
    var lineHasTok = false
    def push(tok: Tok, off: Int, stop: Int): Unit =
      toks += Token(tok, at(off), !lineHasTok, stop)
      lineHasTok = true
    def open(brace: Boolean): Unit = stack = brace :: stack
    def close(): Unit = stack match
      case _ :: (r @ (_ :: _)) => stack = r
      case _ => ()
    var i = start
    var finished = -1

    def upperStart(s: String) = s.nonEmpty && ((s(0) >= 'A' && s(0) <= 'Z') || (s.length > 1 && s(0) == '_' && s(1) >= 'A' && s(1) <= 'Z'))

    // w is the word, off its offset in code points; ASCII-only parts are sliced by chars, so work on code points
    def word(w: Array[Int], off: Int): Unit =
      val len = w.length
      val s = Cp.slice(w, 0, len)
      def sub(a: Int) = w.slice(a, len)
      def ch(k: Int): Char = if k < len && w(k) < 0x10000 then w(k).toChar else '\u0000'
      def digitAt(k: Int) = k < len && w(k) >= '0' && w(k) <= '9'
      val dotIdx = w.indexOf('.')
      if s == "->" || s == "<-" || s == "|" || s == ".." || s == "..=" || s == "." then push(Tok.Sym(s), off, off + len)
      else if len > 3 && s.startsWith("..=") then { push(Tok.Sym("..="), off, off + 3); word(sub(3), off + 3) }
      else if len > 2 && s.startsWith("..") then { push(Tok.Sym(".."), off, off + 2); word(sub(2), off + 2) }
      else if (digitAt(0) || (ch(0) == '-' && digitAt(1))) && dotIdx >= 0 && dotIdx + 1 < len && w(dotIdx + 1) == '.' then
        word(w.slice(0, dotIdx), off)
        word(sub(dotIdx), off + dotIdx)
      else if w(len - 1) == '.' && len > 1 && ch(0) != '#' && !(digitAt(0) || ch(0) == '-') then
        word(w.slice(0, len - 1), off)
        push(Tok.Sym("."), off + len - 1, off + len)
      else if ch(0) == '.' then { push(Tok.Sym("."), off, off + 1); word(sub(1), off + 1) }
      else if ch(0) == '!' && (len == 1 || !"+-*/=<>!&|^%~?.".contains(ch(1))) then
        push(Tok.Sym("!"), off, off + 1)
        if len > 1 then word(sub(1), off + 1)
      else if !digitAt(0) && ch(0) != '-' && ch(0) != '#' && dotIdx >= 0 && !upperStart(s) then
        word(w.slice(0, dotIdx), off)
        word(sub(dotIdx), off + dotIdx)
      else if len > 1 && ch(0) == '~' then { push(Tok.Name("~"), off, off + 1); word(sub(1), off + 1) }
      else if digitAt(0) && { val l = s.split("\\.", -1); l.length == 3 && l.forall(x => x.nonEmpty && x.forall(isDigit)) } then
        push(Tok.Name(s), off, off + len)
      else if digitAt(0) || (ch(0) == '-' && digitAt(1)) then
        val p = at(off)
        NumLit.parse(s) match
          case NumLit.Result.N(q) => push(Tok.NumT(q), off, off + len)
          case NumLit.Result.F(f) => push(Tok.FloatT(f), off, off + len)
          case NumLit.Result.ZeroDenominator => err(p, "E0106", s"number literal `$s`: the denominator of the fraction is 0")
          case NumLit.Result.TooBig =>
            err(p, "E0107", s"implementation limit: the exponent of the number literal `$s` is too large (the exponent of a Num literal must be at most ${NumLit.maxExponent} in absolute value)")
          case NumLit.Result.Bad => err(p, "E0108", s"malformed number literal `$s`")
      else if isKeyword(s) then push(Tok.Kw(s), off, off + len)
      else
        val p = at(off)
        invisibleIn(w, 0, len).foreach { (k, c) => err(at(off + k), "E0101", f"the invisible character U+$c%04X cannot be used in an identifier") }
        if s == ">>" then err(p, "E0127", "`>>` is not part of Ranuncula 0.16: write `|>` or a lambda (`f >> g` is `\\x. x |> f |> g`)")
        if ch(0) == '%' && !internal then err(p, "E0114", s"`$s`: positional references `%n` are not part of Ranuncula 0.16 (name the parameters)")
        if ch(0) == '#' && !internal then
          removedSugars.get(s) match
            case Some(repl) => err(p, "E0110", s"`$s` is not part of Ranuncula 0.16 (use $repl)")
            case None => err(p, "E0111", s"`$s`: `#` can only start `#record(`, `#copy(` and `#re(`")
        if dotIdx >= 0 && ch(0) != '#' && s.split("\\.", -1).exists(_.isEmpty) then
          err(p, "E0112", s"malformed full name `$s` (write names joined by single `.`)")
        // the characters of names (reference "Names", N153): a lower-case name has letters, digits, `-`, `?`, `_`
        // and characters outside ASCII; an upper-case name ASCII letters and digits; a symbol name symbol characters
        if checkNames && ch(0) != '#' && ch(0) != '%' then
          var segOff = 0
          s.split("\\.", -1).foreach { seg =>
            badNameChar(seg).foreach { k =>
              val c = Cp.array(seg)(k)
              err(at(off + segOff + k), "E0129",
                s"`$seg`: the character `${Cp.str(c)}` cannot be used in this name (a lower-case name has letters, digits, `-`, `?` and `_`; an upper-case name letters and digits; a symbol name only symbol characters)")
            }
            segOff += Cp.array(seg).length + 1
          }
        // A74-d: `_` may be inside a lower-case name (tag_name), not inside an upper-case one
        if ch(0) != '#' then
          var segOff = 0
          s.split("\\.", -1).foreach { seg =>
            val body = if seg.startsWith("_") then seg.drop(1) else seg
            val k = body.indexOf('_')
            if body.nonEmpty && body(0) >= 'A' && body(0) <= 'Z' && k >= 0 then
              err(at(off + segOff + (seg.length - body.length) + k), "E0128",
                s"`$seg`: `_` can be used inside lower-case names only (write upper-case names in CamelCase)")
            segOff += Cp.array(seg).length + 1
          }
        push(Tok.Name(s), off, off + len)

    while finished < 0 && i < n do
      val c = t(i)
      if c == '\n' then { lineHasTok = false; i += 1 }
      else if c == '\r' && !(i + 1 < n && t(i + 1) == '\n') then
        err(at(i), "E0120", "a carriage return (U+000D) must be followed by a line feed (whitespace is only space, tab and line break)")
      else if isSpace(c) then i += 1
      else if c == ',' then
        if stack.head then push(Tok.Comma, i, i + 1)
        else err(at(i), "E0117", "`,` cannot be used inside brackets (separate elements with spaces, and wrap applications in parentheses)")
        i += 1
      else if unicodeSpace(c) then
        err(at(i), "E0105", f"U+$c%04X cannot be used as whitespace (whitespace is only space, tab and line break)")
      else if c == ';' then
        while i < n && t(i) != '\n' do i += 1
      else if c == '"' then
        val (j, tok) = readString(i)
        push(tok, i, j)
        i = j
      else if c == '(' || c == '[' then { push(Tok.Sym(Cp.str(c)), i, i + 1); open(false); i += 1 }
      else if c == '{' then { push(Tok.Sym("{"), i, i + 1); open(true); i += 1 }
      else if c == ')' && interp && stack.length == 1 then finished = i
      else if c == ')' || c == ']' || c == '}' then { push(Tok.Sym(Cp.str(c)), i, i + 1); close(); i += 1 }
      else if c == ':' || c == '\\' || c == '@' then { push(Tok.Sym(Cp.str(c)), i, i + 1); i += 1 }
      else
        var j = i
        while j < n && !isDelim(j) do j += 1
        val w = t.slice(i, j)
        val ws = Cp.slice(w, 0, w.length)
        if ws == "%" && j < n && t(j) == '{' then { push(Tok.Sym("%{"), i, j + 1); open(false); i = j + 1 }
        else if (ws == "#record" || ws == "#copy" || ws == "#re") && j < n && t(j) == '(' then
          push(Tok.Sym(ws + "("), i, j + 1); open(false); i = j + 1
        else { word(w, i); i = j }
    if interp && finished < 0 then err(at(start - 2), "E0122", "unclosed `\\(` in a string (write a literal `\\(` as `\\\\(`)")
    if interp && toks.isEmpty then err(at(start - 2), "E0121", "`\\()` in a string is empty (write an expression inside)")
    val stop = if finished >= 0 then finished else n
    push(Tok.Eof, stop, stop)
    (toks.toVector, stop)

  private def readString(start: Int): (Int, Tok) =
    val b = new java.lang.StringBuilder
    val parts = ArrayBuffer[Part]()
    def flush(): Unit = if b.length > 0 then { parts += Part.PText(b.toString); b.setLength(0) }
    var i = start + 1
    var done = false
    while !done do
      if i >= n then err(at(start), "E0102", "unterminated string literal")
      t(i) match
        case '"' => i += 1; done = true
        case '\\' if i + 1 < n && t(i + 1) == '(' =>
          flush()
          val (toks, close) =
            try new Lexer(src, internal, checkNames).lex(interp = true, i + 2)
            catch case e: Diag.Error if e.code == "E0102" => err(at(i), "E0122", "unclosed `\\(` in a string (write a literal `\\(` as `\\\\(`)")
          parts += Part.PCode(toks, i)
          i = close + 1
        case '\\' =>
          def bad(): Nothing = err(at(i), "E0103", "invalid escape sequence (allowed: \\n \\t \\r \\\" \\\\ \\u{XXXX}, and \\( for an interpolation)")
          if i + 1 >= n then bad()
          t(i + 1) match
            case 'n' => b.append('\n'); i += 2
            case 't' => b.append('\t'); i += 2
            case 'r' => b.append('\r'); i += 2
            case '"' => b.append('"'); i += 2
            case '\\' => b.append('\\'); i += 2
            case 'u' if i + 2 < n && t(i + 2) == '{' =>
              var k = i + 3
              while k < n && t(k) != '}' do k += 1
              if k >= n || k - (i + 3) < 1 || k - (i + 3) > 6 then bad()
              val hex = Cp.slice(t, i + 3, k)
              if !hex.forall(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) then bad()
              val cp = Integer.parseInt(hex, 16)
              if cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) then bad()
              b.appendCodePoint(cp)
              i = k + 1
            case _ => bad()
        case '\r' if i + 1 < n && t(i + 1) == '\n' => b.append('\n'); i += 2
        case '\r' => err(at(i), "E0120", "a carriage return (U+000D) must be followed by a line feed (whitespace is only space, tab and line break)")
        case c => b.appendCodePoint(c); i += 1
    flush()
    if parts.forall(_.isInstanceOf[Part.PText]) then (i, Tok.Str(parts.collect { case Part.PText(s) => s }.mkString))
    else (i, Tok.Interp(parts.toList))
