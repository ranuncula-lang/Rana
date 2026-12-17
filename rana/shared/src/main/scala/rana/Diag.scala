package rana

import rana.syntax.Pos

/** Diagnostics. Texts shown to users are English (spec "Diagnostics"). */
object Diag:
  /** An error found before evaluation (lexing, parsing, name resolution, later type checking). Exit code 2. */
  final class Error(val pos: Pos, val kind: String, val msg: String) extends Exception(s"$pos: $kind: $msg", null, false, false):
    def render: String = s"$pos: $kind: ${escape(msg)}"

  /** A failure during evaluation. Exit code 3. */
  final class Runtime(val msg: String) extends Exception(msg, null, false, false):
    def render: String = s"runtime error: ${escape(msg)}"

  def runtime(msg: String): Nothing = throw new Runtime(msg)
  def internal(msg: String): Nothing = throw new Runtime("internal error: " + msg)

  /** Control characters in user-derived text are shown as `\u{..}` (spec S5). */
  def escape(s: String): String =
    val sb = new java.lang.StringBuilder
    rana.Cp.foreach(s) { c =>
      if (c < 0x20 && c != '\n' && c != '\t') || (c >= 0x7f && c <= 0x9f) then sb.append("\\u{").append(Integer.toHexString(c).toUpperCase).append('}')
      else sb.appendCodePoint(c)
    }
    sb.toString
