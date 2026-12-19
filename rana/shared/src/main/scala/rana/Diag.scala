package rana

/** Diagnostics (reference "Diagnostics"). Every message has a code; texts shown to users are English. */
object Diag:
  enum Kind(val text: String):
    case Syntax extends Kind("syntax error")
    case Type extends Kind("type error")
    case Run extends Kind("runtime error")
    case Warning extends Kind("warning")

  /** An error found before evaluation (lexing, parsing, name resolution, type checking). Exit code 2. */
  final class Error(val kind: Kind, val code: String, val msg: String, val pos: Option[Pos], val related: List[(Pos, String)] = Nil)
      extends Exception(s"[$code] $msg", null, false, false):
    def render: String = Diag.render(kind, code, msg, pos, related)
    /** the warnings found before the error */
    var warnings: List[Warn] = Nil

  /** A failure during evaluation. Exit code 3. */
  final class Runtime(val msg: String, val code: String = "R0001") extends Exception(msg, null, false, false):
    def render: String = s"runtime error [$code]: ${safe(msg, keepTab = false)}"

  def syntax(p: Pos, code: String, msg: String): Nothing = throw new Error(Kind.Syntax, code, msg, Some(p))
  def typeErr(p: Pos, code: String, msg: String): Nothing = throw new Error(Kind.Type, code, msg, Some(p))
  def runtime(msg: String): Nothing = throw new Runtime(msg)
  def runtimeCode(code: String, msg: String): Nothing = throw new Runtime(msg, code)
  def internal(msg: String): Nothing = throw new Runtime("internal error: " + msg, "R0999")

  final case class Warn(pos: Pos, code: String, msg: String):
    def render: String = Diag.render(Kind.Warning, code, msg, Some(pos), Nil)

  /** text from users made safe for a terminal: control characters are written as in inspect (spec S5) */
  def safe(s: String, keepTab: Boolean = true): String =
    val sb = new java.lang.StringBuilder
    Cp.foreach(s) { c =>
      if c == '\t' && keepTab then sb.append('\t')
      else if c == '\n' then sb.append("\\n")
      else if c == '\t' then sb.append("\\t")
      else if c < 0x20 || (c >= 0x7f && c < 0xa0) then sb.append("\\u{").append(Integer.toHexString(c).toUpperCase).append('}')
      else sb.appendCodePoint(c)
    }
    sb.toString

  def escape(s: String): String = safe(s, keepTab = false)

  private def quoted(p: Pos): (Int, Int, String, String) =
    val (ln, start) = p.src.lineOf(p.off)
    val col = p.off - start + 1
    val line = p.src.lineText(ln)
    val pre = safe(Cp.slice(Cp.array(line), 0, math.min(col - 1, Cp.array(line).length)))
    val pad = new java.lang.StringBuilder
    Cp.foreach(pre)(c => pad.append(if c == '\t' then '\t' else ' '))
    (ln, col, safe(line), pad.toString)

  def render(kind: Kind, code: String, msg: String, pos: Option[Pos], related: List[(Pos, String)]): String =
    val head = s"${kind.text} [$code]"
    val text = safe(msg, keepTab = false)
    pos match
      case None => s"$head: $text"
      case Some(p) =>
        val (ln, col, line, pad) = quoted(p)
        val main = s"${safe(p.src.name)}:$ln:$col: $head: $text\n  $line\n  $pad^"
        if kind == Kind.Warning then main
        else
          main + related.map { (q, note) =>
            val (l2, c2, line2, pad2) = quoted(q)
            s"\n${safe(q.src.name)}:$l2:$c2: note: ${safe(note, keepTab = false)}\n  $line2\n  $pad2^"
          }.mkString
