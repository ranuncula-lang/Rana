package rana.tools

import rana.Cp
import rana.syntax.Lexer
import scala.collection.mutable

/** Splitting into tokens for highlighting (tokenize of the browser build), a port of the OCaml rana's
  * src/highlight.ml. Tokens are split as the lexer does, but it does not stop at errors (an unclosed string runs to
  * the end; a word that is not a number form is still a number). Positions are code point offsets (from, to).
  * Kinds: comment, doc-comment, string, escape, interpolation, number, keyword, type, sugar, wildcard, private,
  * identifier, symbol. */
object Highlight:
  private def isUpper(c: Int) = c >= 'A' && c <= 'Z'
  private def isDigit(c: Int) = c >= '0' && c <= '9'
  private def isSpace(c: Int) = c == ' ' || c == '\t' || c == '\n' || c == '\r'

  /** names in the type world: `->` and names whose last `.`-separated part starts with an ASCII capital letter */
  private def isTypeName(w: String): Boolean =
    w == "->" || {
      val last = w.lastIndexOf('.') match { case -1 => w; case k => w.substring(k + 1) }
      last.nonEmpty && isUpper(last(0))
    }

  private def wordKind(w: String): String =
    val c = w(0)
    if isDigit(c) || (c == '-' && w.length > 1 && isDigit(w(1))) then "number"
    else if Lexer.isKeyword(w) then "keyword"
    else if w == "->" || w == "<-" || w == "|" || w == ".." || w == "..=" || w == "." then "symbol"
    else if w == "_" then "wildcard"
    else if c == '_' then "private"
    else if isTypeName(w) then "type"
    else "identifier"

  def tokenize(text: String): List[(Int, Int, String)] = tokenizeCps(Cp.array(text))

  def tokenizeCps(t: Array[Int]): List[(Int, Int, String)] =
    val n = t.length
    val toks = mutable.ListBuffer[(Int, Int, String)]()
    def push(a: Int, b: Int, k: String): Unit = if b > a then toks += ((a, b, k))
    def wordEnd(i: Int): Int = { var j = i; while j < n && !Lexer.isDelimChar(t(j)) do j += 1; j }
    // a word split as the lexer does: `..`, `..=`, the `.` of a lambda (`\x.`, `\x.body`) and `1..5`
    def words(w: String, off: Int): Unit =
      val c = Cp.array(w)
      val cl = c.length
      def sub(a: Int, b: Int) = new String(c, a, b - a)
      def upperStart = cl > 0 && (isUpper(c(0)) || (cl > 1 && c(0) == '_' && isUpper(c(1))))
      def dotIdx = c.indexOf('.'.toInt)
      def split(k: Int): Unit = { words(sub(0, k), off); words(sub(k, cl), off + k) }
      if cl == 0 then ()
      else if w == "." || w == ".." || w == "..=" then push(off, off + cl, "symbol")
      else if cl > 3 && w.startsWith("..=") then { push(off, off + 3, "symbol"); words(sub(3, cl), off + 3) }
      else if cl > 2 && w.startsWith("..") then { push(off, off + 2, "symbol"); words(sub(2, cl), off + 2) }
      else if (isDigit(c(0)) || (c(0) == '-' && cl > 1 && isDigit(c(1)))) && { val k = dotIdx; k >= 0 && k + 1 < cl && c(k + 1) == '.' } then
        split(dotIdx)
      else if c(cl - 1) == '.' && cl > 1 && c(0) != '#' && !(isDigit(c(0)) || c(0) == '-') then
        words(sub(0, cl - 1), off); push(off + cl - 1, off + cl, "symbol")
      else if c(0) == '.' then { push(off, off + 1, "symbol"); words(sub(1, cl), off + 1) }
      else if !isDigit(c(0)) && c(0) != '-' && c(0) != '#' && dotIdx >= 0 && !upperStart then split(dotIdx)
      else push(off, off + cl, wordKind(w))
    // code from i; with interp, stop at the `)` that closes an interpolation `\(` (depth 0) and return its offset
    def code(i0: Int, interp: Boolean): Int =
      var i = i0
      var depth = 0
      var stop = -1
      while stop < 0 && i < n do
        val c = t(i)
        if isSpace(c) then i += 1
        else if c == ',' then { push(i, i + 1, "symbol"); i += 1 }
        else if Lexer.unicodeSpace(c) then i += 1
        else if c == ';' then
          // a comment starting with `;;;` is a doc-comment
          var e = i
          while e < n && t(e) != '\n' do e += 1
          push(i, e, if i + 2 < n && t(i + 1) == ';' && t(i + 2) == ';' then "doc-comment" else "comment")
          i = e
        else if c == '"' then i = string(i)
        else if c == ')' && interp && depth == 0 then stop = i
        else if c == '{' || c == '(' || c == '[' then { push(i, i + 1, "symbol"); depth += 1; i += 1 }
        else if c == '}' || c == ')' || c == ']' then { push(i, i + 1, "symbol"); depth -= 1; i += 1 }
        else if c == ':' || c == '\\' || c == '@' then { push(i, i + 1, "symbol"); i += 1 }
        else
          val e0 = wordEnd(i)
          val e = if e0 == i then i + 1 else e0
          val w = new String(t, i, e - i)
          if w == "%" && e < n && t(e) == '{' then { push(i, e + 1, "sugar"); depth += 1; i = e + 1 }
          else if (w == "#record" || w == "#copy" || w == "#re") && e < n && t(e) == '(' then { push(i, e + 1, "sugar"); depth += 1; i = e + 1 }
          else { words(w, i); i = e }
      if stop >= 0 then stop else n
    // a string starting at the double quote at i; returns the position after it
    def string(i: Int): Int =
      var start = i
      var j = i + 1
      var result = -1
      while result < 0 do
        if j >= n then { push(start, n, "string"); result = n }
        else t(j) match
          case '"' => push(start, j + 1, "string"); result = j + 1
          case '\\' if j + 1 < n && t(j + 1) == '(' =>
            push(start, j, "string")
            push(j, j + 2, "interpolation")
            val close = code(j + 2, interp = true)
            if close < n then { push(close, close + 1, "interpolation"); start = close + 1; j = close + 1 }
            else result = n
          case '\\' =>
            push(start, j, "string")
            val e =
              if j + 2 < n && t(j + 1) == 'u' && t(j + 2) == '{' then
                var k = j + 3
                while k < n && t(k) != '}' do k += 1
                if k < n then k + 1 else math.min(n, j + 2)
              else math.min(n, j + 2)
            push(j, e, "escape")
            start = e
            j = e
          case _ => j += 1
      result
    val b = if n > 0 && t(0) == 0xfeff then 1 else 0
    if n >= b + 2 && t(b) == '#' && t(b + 1) == '!' then
      var k = b
      while k < n && t(k) != '\n' do k += 1
      push(b, k, "comment")
    code(Lexer.startOffset(t), interp = false)
    toks.toList

  /** the end of the token starting at off (for diagnostic ranges); inside a token or on a space, that character */
  def tokenEnd(t: Array[Int], off: Int): Int =
    val n = t.length
    if off >= n then n
    else tokenizeCps(t).find(_._1 == off).map(_._2).getOrElse(off + 1)
