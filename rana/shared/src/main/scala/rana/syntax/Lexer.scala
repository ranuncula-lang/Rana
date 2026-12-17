package rana.syntax

import rana.Diag
import scala.collection.mutable.ArrayBuffer

/** Position in a source file (1-based line and column, counted in code points). */
final case class Pos(file: String, line: Int, col: Int):
  override def toString = s"$file:$line:$col"

enum Tok:
  case Lower(name: String)                        // value names: x, fold-left, even?
  case Upper(name: String)                        // type, constructor, namespace and effect names
  case Qual(path: List[String], name: String)     // List.take, Ask.ask, Geo.Shapes.area, List.Inner
  case Sym(name: String)                          // + - * / = < <= |> ...
  case Prim(name: String)                         // #name: internal names, prelude only
  case Num(text: String)                          // 12, 1/3, 0.25, -3
  case Str(parts: List[StrPart])                  // string literal with \( ) interpolation
  case Kw(word: String)                           // reserved words
  case Punct(p: String)                           // ( ) [ ] { } , : \ . -> <- | .. ..= !
  case Eof

enum StrPart:
  case Chunk(text: String)
  case Embed(tokens: Vector[Token])

final case class Token(tok: Tok, pos: Pos)

object Lexer:
  val keywords: Set[String] = Set(
    "type", "alias", "case", "if", "where", "has", "derive", "deprecated",
    "do", "project", "extern", "effect", "handle", "resume")

  private val symChars = "+-*/=<>^~|&%?!"

  def lex(file: String, src: String): Vector[Token] =
    val cps = rana.Cp.array(src)
    new Lexer(file, cps, 0, cps.length, 1, 1).run()

private final class Lexer(file: String, cps: Array[Int], start: Int, end: Int, line0: Int, col0: Int):
  private var i = start
  private var line = line0
  private var col = col0
  private val out = ArrayBuffer[Token]()

  private def peek(k: Int = 0): Int = if i + k < end then cps(i + k) else -1
  private def adv(): Int =
    val c = cps(i)
    i += 1
    if c == '\n' then { line += 1; col = 1 } else col += 1
    c
  private def pos = Pos(file, line, col)
  private def err(p: Pos, msg: String): Nothing = throw Diag.Error(p, "syntax error", msg)

  private def isLowerStart(c: Int) = (c >= 'a' && c <= 'z') || c > 127 || c == '_'
  private def isUpperStart(c: Int) = c >= 'A' && c <= 'Z'
  private def isNameChar(c: Int) =
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '?' || c == '_' || c > 127
  private def isDigit(c: Int) = c >= '0' && c <= '9'
  private def isSym(c: Int) = c >= 0 && c < 128 && Lexer.symChars.indexOf(c) >= 0

  private def name(): String =
    val sb = new java.lang.StringBuilder
    while i < end && isNameChar(peek()) do
      // a trailing '-' or '?' run is part of the name only when followed by a name character or '?' (fold-left, even?)
      sb.appendCodePoint(adv())
    sb.toString

  def run(): Vector[Token] =
    if i == start && start == 0 then
      if peek() == 0xfeff then adv()
      if peek() == '#' && peek(1) == '!' then while i < end && peek() != '\n' do adv()
    while i < end do
      val c = peek()
      val p = pos
      if c == ' ' || c == '\t' || c == '\n' then adv()
      else if c == '\r' then
        if peek(1) == '\n' then adv() else err(p, "a CR without a following LF")
      else if c == ';' then while i < end && peek() != '\n' do adv()
      else if c == '"' then out += Token(Tok.Str(string()), p)
      else if isDigit(c) || (c == '-' && isDigit(peek(1)) && prevAllowsNegative) then out += Token(Tok.Num(number()), p)
      else if isUpperStart(c) then out += Token(qualified(), p)
      else if isLowerStart(c) then
        val n = name()
        out += Token(if Lexer.keywords(n) then Tok.Kw(n) else Tok.Lower(n), p)
      else if c == '#' then
        adv()
        if !isNameChar(peek()) && !isSym(peek()) then err(p, "expected a name after `#`")
        val sb = new java.lang.StringBuilder
        while i < end && (isNameChar(peek()) || isSym(peek()) || (peek() == '.' && i + 1 < end && isNameChar(peek(1)))) do sb.appendCodePoint(adv())
        out += Token(Tok.Prim(sb.toString), p)
      else c match
        case '(' | ')' | '[' | ']' | '{' | '}' | ',' | ':' | '\\' => adv(); out += Token(Tok.Punct(new String(Character.toChars(c))), p)
        case '.' =>
          adv()
          if peek() == '.' then
            adv()
            if peek() == '=' then { adv(); out += Token(Tok.Punct("..="), p) }
            else out += Token(Tok.Punct(".."), p)
          else out += Token(Tok.Punct("."), p)
        case _ if isSym(c) =>
          val sb = new java.lang.StringBuilder
          while i < end && isSym(peek()) do sb.appendCodePoint(adv())
          val s = sb.toString
          s match
            case "->" | "<-" | "|" | "!" => out += Token(Tok.Punct(s), p)
            case ">>" => err(p, "`>>` was removed in Ranuncula 0.10 (write `|>` or a lambda: `\\x. x |> f |> g`)")
            case _ => out += Token(Tok.Sym(s), p)
        case 0x3000 | 0xa0 => err(p, f"the character U+${c}%04X is not a space in Ranuncula (use U+0020)")
        case _ => err(p, f"unexpected character U+${c}%04X")
    out += Token(Tok.Eof, pos)
    out.toVector

  /** A `-` directly followed by a digit is a negative literal unless it follows something that ends an expression
    * without a space (so that `(- x 1)` stays a function application). */
  private def prevAllowsNegative: Boolean =
    i == start || { val b = cps(i - 1); b == ' ' || b == '\t' || b == '\n' || b == '(' || b == '[' || b == '{' }

  private def qualified(): Tok =
    val parts = ArrayBuffer[String]()
    parts += name()
    while peek() == '.' && (isUpperStart(peek(1)) || isLowerStart(peek(1)) || isSym(peek(1))) do
      adv()
      if isUpperStart(peek()) then parts += name()
      else if isSym(peek()) then
        val sb = new java.lang.StringBuilder
        while i < end && isSym(peek()) do sb.appendCodePoint(adv())
        return Tok.Qual(parts.toList, sb.toString)
      else
        val n = name()
        return Tok.Qual(parts.toList, n)
    if parts.size == 1 then Tok.Upper(parts.head) else Tok.Qual(parts.init.toList, parts.last)

  private def number(): String =
    val sb = new java.lang.StringBuilder
    if peek() == '-' then sb.appendCodePoint(adv())
    def digits(): Unit = while i < end && (isDigit(peek()) || peek() == '_') do { val c = adv(); if c != '_' then sb.appendCodePoint(c) }
    digits()
    if peek() == '.' && isDigit(peek(1)) then { sb.appendCodePoint(adv()); digits() }
    else if peek() == '/' && isDigit(peek(1)) then { sb.appendCodePoint(adv()); digits() }
    if isNameChar(peek()) && !(peek() == '-' || peek() == '?') then err(pos, "unexpected character after a number")
    sb.toString

  private def string(): List[StrPart] =
    val open = pos
    adv()
    val parts = ArrayBuffer[StrPart]()
    val sb = new java.lang.StringBuilder
    var done = false
    while !done do
      if i >= end then err(open, "unterminated string literal")
      val c = adv()
      c match
        case '"' => done = true
        case '\r' => if peek() == '\n' then () else err(pos, "a CR without a following LF")
        case '\\' =>
          val p = pos
          if i >= end then err(open, "unterminated string literal")
          adv() match
            case 'n' => sb.append('\n')
            case 't' => sb.append('\t')
            case 'r' => sb.append('\r')
            case '"' => sb.append('"')
            case '\\' => sb.append('\\')
            case 'u' =>
              if peek() != '{' then err(p, "expected `{` after `\\u`")
              adv()
              val h = new java.lang.StringBuilder
              while i < end && peek() != '}' do h.appendCodePoint(adv())
              if i >= end then err(p, "unterminated `\\u{`")
              adv()
              val cp = try Integer.parseInt(h.toString, 16) catch case _: NumberFormatException => err(p, "invalid `\\u{...}` escape")
              if cp < 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) then err(p, "`\\u{...}` is not a Unicode scalar value")
              sb.appendCodePoint(cp)
            case '(' =>
              // embedded expression up to the matching `)`
              val from = i
              val (l, cc) = (line, col)
              var depth = 1
              var inStr = false
              while depth > 0 do
                if i >= end then err(p, "unterminated `\\(` in a string")
                val d = adv()
                if inStr then { if d == '\\' then adv() else if d == '"' then inStr = false }
                else if d == '"' then inStr = true
                else if d == '(' then depth += 1
                else if d == ')' then depth -= 1
              val toks = new Lexer(file, cps, from, i - 1, l, cc).run()
              if toks.size == 1 then err(p, "empty `\\()` in a string")
              if sb.length > 0 then { parts += StrPart.Chunk(sb.toString); sb.setLength(0) }
              parts += StrPart.Embed(toks)
            case other => err(p, s"unknown escape `\\${new String(Character.toChars(other))}`")
        case _ => sb.appendCodePoint(c)
    if sb.length > 0 || parts.isEmpty then parts += StrPart.Chunk(sb.toString)
    parts.toList
