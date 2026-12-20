package rana.syntax

import rana.{Diag, Pos}
import scala.collection.mutable
import scala.collection.mutable.ListBuffer
import Tok.*
import Syntax.*

/** The parser of Ranuncula 0.12 (a port of Rana's syntax.ml). Every item of a block ends with a Comma token. The right side
  * of a binding is classified as a type annotation or a value (A13-2); for rule 4 the parser needs the names of the
  * types defined anywhere in the program, collected before parsing (typeNames). */
final class TypeNames:
  private val names = mutable.HashSet[String](builtinTypes*)
  def collect(toks: Vector[Token]): Unit =
    var i = 0
    while i < toks.length do
      toks(i).tok match
        case Kw("type" | "alias" | "effect") if i + 1 < toks.length =>
          toks(i + 1).tok match
            case Name(n) => names += n
            case _ => ()
        case Interp(parts) => parts.foreach { case Part.PCode(ts, _) => collect(ts); case _ => () }
        case _ => ()
      i += 1
  def isTypeHead(n: String): Boolean = isUpperName(n) && names.contains(lastSegment(n))

object Parser:
  private val opens = Set("(", "[", "{", "%{", "#record(", "#copy(", "#re(")
  private val closes = Set(")", "]", "}")
  def isOpen(t: Tok) = t match { case Sym(s) => opens(s); case _ => false }
  def isClose(t: Tok) = t match { case Sym(s) => closes(s); case _ => false }

  def err(p: Pos, code: String, msg: String): Nothing = Diag.syntax(p, code, msg)

  /** `!` marks a strict field and can only be written in the constructors of `type` */
  def checkBangs(toks: Vector[Token]): Unit =
    var depth = 0
    var inType = -1
    toks.foreach { t =>
      t.tok match
        case Kw("type") if inType < 0 => inType = depth
        case x if isOpen(x) => depth += 1
        case x if isClose(x) => depth -= 1; if inType >= 0 && depth < inType then inType = -1
        case Comma => if inType == depth then inType = -1
        case Sym("!") if inType < 0 =>
          err(t.pos, "E0390", "`!` marks a strict field and can only be written before the type of a field of a constructor in `type` (`type Point: | Point !Num !Num,`)")
        case _ => ()
    }

  def parseSource(toks: Vector[Token], types: TypeNames, internal: Boolean = false, exprs: Boolean = false): List[Item] =
    checkBangs(toks)
    val p = new Parser(toks, types, internal)
    p.source(exprs)

final class Parser(toks: Vector[Token], types: TypeNames, internal: Boolean):
  import Parser.*
  private var i = 0
  private val last = toks.length - 1

  private def peek: Token = toks(i)
  private def peekAt(k: Int): Token = if i + k < toks.length then toks(i + k) else toks(last)
  private def advance(): Unit = if i < last then i += 1
  private def next(): Token = { val t = peek; advance(); t }

  private def expected(what: String): Nothing =
    val t = peek
    t.tok match
      case Kw("if") if what == "an expression" =>
        err(t.pos, "E0126", "`if` only starts the guard of a `case` arm (`| p if condition -> e`); to choose between two values, write `case condition | True -> a | False -> b`")
      case _ => err(t.pos, "E0262", s"expected $what, but found `${Lexer.tokText(t.tok)}`")

  private def expectSym(c: String, what: String): Token = peek.tok match
    case Sym(x) if x == c => next()
    case _ => expected(what)

  private def prevStop: Pos = if i == 0 then peek.pos else peek.pos.copy(off = toks(i - 1).stop)

  private val commaMsg = "expected `,` here (every item of a block, including the last one, ends with `,`)"

  private def expectComma(): Unit =
    val t = peek
    t.tok match
      case Comma => advance()
      case Sym("}") | Eof => err(prevStop, "E0119", commaMsg)
      case _ if t.lineStart => err(prevStop, "E0119", commaMsg)
      case _ => err(t.pos, "E0123", s"expected `,` or the rest of the item, but found `${Lexer.tokText(t.tok)}` (every item of a block ends with `,`)")

  /** When an error occurs in an item and a line inside it starts like a new item, report the missing `,` instead */
  private def commaHint(start: Int, epos: Pos): Option[Pos] =
    val n = toks.length
    def startsItem(j: Int) = j + 1 < n && ((toks(j).tok, toks(j + 1).tok) match
      case (Name(_), Sym(":" | "<-" | "@")) => true
      case (Kw("type" | "alias" | "effect" | "project"), _) => true
      case _ => false)
    var j = start + 1
    var depth = 0
    while j < n && toks(j).pos.off <= epos.off && toks(j).tok != Eof do
      val tk = toks(j).tok
      if isOpen(tk) then depth += 1
      else if isClose(tk) then depth -= 1
      else if depth == 0 && toks(j).lineStart && startsItem(j) && (toks(j).pos.src eq epos.src) then
        return Some(epos.copy(off = toks(j - 1).stop))
      j += 1
    None

  private def withCommaHint[A](f: => A): A =
    val start = i
    try f
    catch
      case e: Diag.Error if e.kind == Diag.Kind.Syntax && e.code != "E0119" && e.pos.isDefined =>
        commaHint(start, e.pos.get) match
          case Some(p) => err(p, "E0119", commaMsg)
          case None => throw e

  private def noExtraComma(): Unit = peek.tok match
    case Comma => err(peek.pos, "E0124", "this `,` ends no item (write `,` once after each item)")
    case _ => ()

  /** index of the token closing the bracket opened at index k */
  private def matching(k: Int): Option[Int] =
    var j = k
    var depth = 0
    while j < toks.length do
      val tk = toks(j).tok
      if isOpen(tk) then depth += 1
      else if isClose(tk) then { if depth == 1 then return Some(j) else depth -= 1 }
      else if tk == Eof then return None
      j += 1
    None

  /** end (exclusive) of the right side starting at index k */
  private def rhsEnd(k: Int): Int =
    var j = k
    var depth = 0
    while j < toks.length do
      val tk = toks(j).tok
      if isOpen(tk) then depth += 1
      else if isClose(tk) then { if depth == 0 then return j else depth -= 1 }
      else if depth == 0 && (tk == Comma || tk == Eof || tk == Kw("deprecated")) then return j
      j += 1
    j

  // ---------------- types ----------------

  def parseType(): Ty =
    val l = parseTApp()
    peek.tok match
      case Sym("->") => val p = next().pos; Ty.TArrow(l, parseType(), p)
      case _ => l

  private def parseTApp(): Ty =
    val head = parseTAtom()
    val args = ListBuffer[Ty]()
    while tatomStart do args += parseTAtom()
    if args.isEmpty then head else Ty.TApp(head, args.toList, head.pos)

  private def tatomStart: Boolean = peek.tok match
    case Name(n) => n != "|>"
    case Sym("(" | "{") => true
    case _ => false

  def parseTAtom(): Ty =
    val t = peek
    t.tok match
      case Name(n) if isUpperName(n) => advance(); Ty.TName(n, t.pos)
      case Name(n) if isLowerStart(n) => advance(); Ty.TVar(n, t.pos)
      case Sym("(") if peekAt(1).tok == Kw("has") =>
        advance(); advance()
        val names = ListBuffer[(String, Pos)]()
        var go = true
        while go do
          peek.tok match
            case Name(n) if n != "|>" => names += ((n, peek.pos)); advance()
            case _ => go = false
        if names.isEmpty then err(peek.pos, "E0389", "write the names after `has`, such as `(has inspect)`")
        expectSym(")", "`)` after the names of `(has ...)`")
        Ty.THas(names.toList, t.pos)
      case Sym("(") =>
        advance()
        val ty = parseType()
        expectSym(")", "`)`")
        ty
      case Sym("{") =>
        advance()
        val effs = ListBuffer[Ty]()
        var tail: Option[(String, Pos)] = None
        var go = true
        while go do
          peek.tok match
            case Sym("}") => advance(); go = false
            case Comma => err(peek.pos, "E0386", "`,` cannot be used in an effect row (separate the effects with spaces, and wrap applied effects in parentheses: `{Io (Fail Error)}`)")
            case Sym("..") =>
              val dt = next()
              if tail.isDefined then err(dt.pos, "E0370", "an effect row can have only one `..`")
              peek.tok match
                case Name(v) if isLowerStart(v) => tail = Some((v, peek.pos)); advance()
                case _ => err(dt.pos, "E0371", "write a type variable after `..` in an effect row")
            case _ =>
              if tail.isDefined then err(peek.pos, "E0372", "`..r` must be the last part of an effect row")
              effs += parseTAtom()
        Ty.TRow(effs.toList, tail, t.pos)
      case NumT(_) | FloatT(_) | Str(_) | Interp(_) =>
        err(t.pos, "E0263", "a literal cannot appear in a type (if this is a value, wrap the whole right side in parentheses, like `p: (Point 0 0)`)")
      case _ => expected("a type")

  // ---------------- patterns ----------------

  def parsePat(): Pat =
    val t = peek
    t.tok match
      case Name(n) if isUpperName(n) =>
        advance()
        val args = ListBuffer[PArg]()
        while patStart do args += parsePArg()
        Pat.PCon(n, t.pos, args.toList)
      case _ => parsePAtom()

  private def patStart: Boolean = peek.tok match
    case Name(n) => n != "|>"
    case NumT(_) | FloatT(_) | Str(_) | Sym("(" | "[") => true
    case _ => false

  private def parsePArg(): PArg = (peek.tok, peekAt(1).tok) match
    case (Sym("("), Name(f)) if isLowerStart(f) && f != "_" =>
      val p = peekAt(1).pos
      advance(); advance()
      val sub = if peek.tok == Sym(")") then None else Some(parsePat())
      expectSym(")", "`)`")
      PArg.AField(f, p, sub)
    case _ => PArg.APat(parsePAtom())

  private def parsePAtom(): Pat =
    val t = peek
    t.tok match
      case Name("_") => advance(); Pat.PWild(t.pos)
      case Name(n) if isUpperName(n) => advance(); Pat.PCon(n, t.pos, Nil)
      case Name(n) if isLowerStart(n) =>
        advance()
        if n.contains('.') then err(t.pos, "E0264", s"`$n` in a pattern must not contain `.`")
        Pat.PVar(n, t.pos)
      case NumT(q) => advance(); Pat.PNum(NumV.NNum(q), t.pos)
      case FloatT(f) => advance(); Pat.PNum(NumV.NFloat(f), t.pos)
      case Str(x) => advance(); Pat.PStr(x, t.pos)
      case Interp(_) => err(t.pos, "E0265", "a string with `\\( )` cannot be a pattern")
      case Sym("(") =>
        advance()
        val p = parsePat()
        expectSym(")", "`)`")
        p
      case Sym("[") =>
        advance()
        val front = ListBuffer[Pat]()
        val back = ListBuffer[Pat]()
        var rest: Option[(String, Pos)] = None
        var go = true
        while go do
          peek.tok match
            case Sym("]") => advance(); go = false
            case Sym("..") =>
              val dp = next().pos
              if rest.isDefined then err(dp, "E0266", "a list pattern can contain `..` only once")
              peek.tok match
                case Name(n) if isLowerStart(n) => rest = Some((n, peek.pos)); advance()
                case _ => err(dp, "E0267", "write a name or `_` after `..`")
            case _ =>
              val p = parsePAtom()
              if rest.isEmpty then front += p else back += p
        Pat.PList(front.toList, rest, back.toList, t.pos)
      case Name(n) => err(t.pos, "E0268", s"`$n` cannot be used in a pattern")
      case _ => expected("a pattern")

  // ---------------- expressions ----------------

  private def prefixStart: Boolean = peek.tok match
    case Sym("\\") | Kw("case" | "do" | "extern" | "handle") => true
    case _ => false

  private def atomStart: Boolean = peek.tok match
    case Name(n) => n != "|>"
    case NumT(_) | FloatT(_) | Str(_) | Interp(_) => true
    case Sym("(" | "[" | "{" | "%{" | "#record(" | "#copy(" | "#re(") => true
    case _ => false

  def parseExpr(): Expr =
    var l = parseApp()
    while peek.tok == Name("|>") do
      val t = next()
      val r = parseApp()
      l = Expr.EApp(Expr.EVar("|>", t.pos), List(l, r), t.pos)
    l

  private def parseApp(): Expr =
    if prefixStart then parsePrefix()
    else
      var head: Expr = peek.tok match
        case Name("|>") => val t = next(); Expr.EVar("|>", t.pos)
        case Kw("resume") =>
          val t = next()
          if !atomStart then err(t.pos, "E0374", "write the value to resume with after `resume` (`resume v`)")
          Expr.EResume(parseAtom(), t.pos)
        case _ => if atomStart then parseAtom() else expected("an expression")
      var args = List.empty[Expr] // reversed
      var go = true
      while go do
        if atomStart then args = parseAtom() :: args
        else peek.tok match
          case Sym("@") =>
            val at = next()
            val ty = parseTAtom()
            args match
              case a :: rest => args = Expr.EAt(a, ty, at.pos) :: rest
              case Nil => head = Expr.EAt(head, ty, at.pos)
          case _ =>
            if prefixStart then args = parsePrefix() :: args
            go = false
      if args.isEmpty then head else Expr.EApp(head, args.reverse, head.pos)

  private def parsePrefix(): Expr =
    val t = peek
    t.tok match
      case Sym("\\") =>
        advance()
        val params = ListBuffer[Param]()
        var go = true
        while go do
          peek.tok match
            case Sym(".") => advance(); go = false
            case Sym("->") => err(peek.pos, "E0373", "write `.` after the parameters of a lambda (`\\x y. body`); `->` is used in types and `case` arms")
            case Name("_") => params += Param.QWild(next().pos)
            case Name(n) if isLowerStart(n) && !n.contains('.') => params += Param.QName(n, next().pos)
            case Sym("(") =>
              (peekAt(1).tok, peekAt(2).tok) match
                case (Name(n), tok2) if isLowerStart(n) && tok2 != Sym(")") && !n.contains('.') =>
                  advance()
                  val np = next().pos
                  val ty = parseType()
                  expectSym(")", "`)`")
                  params += Param.QTyped(n, np, ty)
                case _ => params += Param.QPat(parsePAtom())
            case Name(n) if isUpperName(n) =>
              err(peek.pos, "E0269", s"a lambda parameter cannot be the constructor `$n` (destructure with `\\($n ...)`)")
            case _ => expected("a parameter or `.`")
        if params.isEmpty then err(t.pos, "E0270", "a lambda needs at least one parameter")
        Expr.ELam(params.toList, parseExpr(), t.pos)
      case Kw("case") =>
        advance()
        val scrut = parseExpr()
        val arms = ListBuffer[Arm]()
        while peek.tok == Sym("|") do
          val tk = next()
          val pats = ListBuffer(parsePat())
          while peek.tok == Sym("|") do { advance(); pats += parsePat() }
          val guard = if peek.tok == Kw("if") then { advance(); Some(parseExpr()) } else None
          expectSym("->", "`->` after the pattern")
          arms += Arm(pats.toList, guard, parseExpr(), tk.pos)
        if arms.isEmpty then err(t.pos, "E0271", "`case` needs at least one arm `| pattern -> expression`")
        Expr.ECase(scrut, arms.toList, t.pos)
      case Kw("do") =>
        advance()
        expectSym("{", "`{` after `do`")
        val stmts = parseLines(() => parseStmt())
        if stmts.isEmpty then err(t.pos, "E0272", "`do { }` is empty")
        Expr.EDo(stmts, t.pos)
      case Kw("handle") =>
        advance()
        val comp = parseExpr()
        val arms = ListBuffer[HArm]()
        while peek.tok == Sym("|") do
          val tk = next()
          val (op, opPos) = peek.tok match
            case Name(n) if n == "pure" || (n.contains('.') && !isUpperName(n)) => val p = next().pos; (n, p)
            case _ => err(peek.pos, "E0375", "an arm of `handle` starts with an operation `Effect.op` or `pure`")
          val pats = ListBuffer[Pat]()
          while patStart do pats += parsePAtom()
          expectSym("->", "`->` after the patterns")
          arms += HArm(op, opPos, pats.toList, parseExpr(), tk.pos)
        if arms.isEmpty then err(t.pos, "E0376", "`handle` needs at least one arm `| Effect.op patterns -> expression`")
        Expr.EHandle(comp, arms.toList, t.pos)
      case Kw("extern") =>
        advance()
        (next().tok, next().tok) match
          case (Str(file), Str(fn)) => Expr.EExtern(file, fn, t.pos)
          case _ => err(t.pos, "E0273", "write `extern \"module.wasm\" \"function\"`")
      case _ => expected("an expression")

  /** items of a { } or do { } until the closing `}` (consumed); each ends with `,` */
  private def parseLines[A](one: () => A): List[A] =
    val out = ListBuffer[A]()
    var go = true
    while go do
      noExtraComma()
      peek.tok match
        case Sym("}") => advance(); go = false
        case Eof => expected("`}`")
        case _ => out += withCommaHint { val x = one(); expectComma(); x }
    out.toList

  private def parseStmt(): Stmt = (peek.tok, peekAt(1).tok) match
    case (Name(n), Sym("<-")) if isLowerStart(n) =>
      val t = next(); advance()
      Stmt.SBind(n, t.pos, parseExpr())
    case (Name(n), Sym(":")) if isLowerStart(n) =>
      val t = next(); advance()
      if classifyIsAnn(i) then Stmt.SAnn(n, t.pos, parseType()) else Stmt.SLet(n, t.pos, parseExpr())
    case (Sym("("), _) if destrAhead =>
      val t = peek
      val p = parsePAtom()
      expectSym(":", "`:`")
      Stmt.SDestr(p, parseExpr(), t.pos)
    case (Name(n), Sym(":")) if isUpperName(n) =>
      err(peek.pos, "E0355", "a namespace can only be bound directly inside a file or a namespace (not inside `{ }` or `do { }`)")
    case _ => Stmt.SExpr(parseExpr())

  private def destrAhead: Boolean = matching(i) match
    case Some(j) => j + 1 < toks.length && toks(j + 1).tok == Sym(":")
    case None => false

  private def parseAtom(): Expr =
    val t = peek
    t.tok match
      case Name(n) if n.nonEmpty && n(0) >= '0' && n(0) <= '9' =>
        err(t.pos, "E0115", s"`$n`: the version form can only be the value of `spec` in `project { }`")
      case Name(n) => advance(); Expr.EVar(n, t.pos)
      case NumT(q) => advance(); Expr.ENum(NumV.NNum(q), t.pos)
      case FloatT(f) => advance(); Expr.ENum(NumV.NFloat(f), t.pos)
      case Str(x) => advance(); Expr.EStr(x, t.pos)
      case Interp(parts) =>
        advance()
        Expr.EInterp(parts.map {
          case Part.PText(x) => IPart.IText(x)
          case Part.PCode(ts, off) =>
            val sub = new Parser(ts, types, internal)
            val e = sub.parseExpr()
            if sub.peek.tok != Eof then sub.expected("`)` (an interpolation `\\( )` holds one expression)")
            IPart.ICode(e, t.pos.copy(off = off))
        }, t.pos)
      case Sym("(") =>
        advance()
        if peek.tok == Sym(")") then err(t.pos, "E0274", "`()` is not a value (the unit value is `Unit`)")
        val e = parseExpr()
        peek.tok match
          case Sym(")") => advance()
          case tok => err(t.pos, "E0125", s"this `(` is not closed: expected `)`, but found `${Lexer.tokText(tok)}` on line ${peek.pos.line}")
        Expr.EParen(e, t.pos)
      case Sym("[") =>
        advance()
        elems("]") match
          case List(r: Expr.ERange) => r
          case items => Expr.EList(items, t.pos)
      case Sym("%{") =>
        advance()
        Expr.EMap(elems("}"), t.pos)
      case Sym("{") =>
        advance()
        val (items, lastE) = parseBlockBody(t.pos)
        Expr.EBlock(items, lastE, t.pos)
      case Sym("#record(") =>
        advance()
        val (c, cp) = ctorName("#record(")
        Expr.ERecord(c, cp, fieldList(), t.pos)
      case Sym("#copy(") =>
        advance()
        val (c, cp) = ctorName("#copy(")
        if !atomStart then expected("the value to copy")
        val v = parseAtom()
        Expr.ECopy(c, cp, v, fieldList(), t.pos)
      case Sym("#re(") =>
        advance()
        val x = next()
        x.tok match
          case Str(s) => expectSym(")", "`)`"); Expr.ERe(s, x.pos, t.pos)
          case _ => err(t.pos, "E0275", "`#re( )` takes exactly one string literal without `\\( )`")
      case _ => expected("an expression")

  private def elems(close: String): List[Expr] =
    val out = ListBuffer[Expr]()
    while true do
      peek.tok match
        case Sym(c) if c == close => advance(); return out.toList
        case Sym(r @ (".." | "..=")) if close == "]" =>
          val rt = next()
          if out.length == 1 then
            if !atomStart then err(rt.pos, "E0377", "a range needs its end: `[a .. b]` or `[a ..= b]`")
            val b = parseAtom()
            if peek.tok != Sym("]") then err(peek.pos, "E0378", "a range `[a .. b]` has exactly two ends")
            advance()
            return List(Expr.ERange(out.head, b, r == "..=", rt.pos))
          else err(rt.pos, "E0378", "a range `[a .. b]` has exactly two ends")
        case _ =>
          if prefixStart then out += parsePrefix()
          else if atomStart then out += parseAtom()
          else expected(s"an element or `$close`")
    Nil

  private def ctorName(what: String): (String, Pos) = peek.tok match
    case Name(n) if isUpperName(n) => val p = next().pos; (n, p)
    case _ => err(peek.pos, "E0276", s"`$what` must start with a constructor name")

  private def fieldList(): List[(String, Pos, Expr)] =
    val out = ListBuffer[(String, Pos, Expr)]()
    while true do
      peek.tok match
        case Sym(")") => advance(); return out.toList
        case Sym("(") =>
          advance()
          peek.tok match
            case Name(f) if isLowerStart(f) =>
              val fp = next().pos
              val e = parseExpr()
              expectSym(")", "`)`")
              out += ((f, fp, e))
            case _ => err(peek.pos, "E0277", "write a field as `(name expression)`")
        case _ => expected("`(field expression)` or `)`")
    Nil

  private def parseBlockBody(p: Pos): (List[Item], Expr) =
    val lines = parseLines(() => parseItem(block = true))
    lines.reverse match
      case Nil => err(p, "E0278", "`{ }` is empty (it needs an expression as its last item)")
      case Item.IExpr(e) :: rest => (rest.reverse, e)
      case _ => err(p, "E0279", "the last item of `{ }` must be an expression, not a binding")

  // ---------------- bindings ----------------

  private def deprecation(): Deprec = peek.tok match
    case Kw("deprecated") =>
      val t = next()
      val r = next().tok match
        case Str(d) => Some((d, t.pos))
        case _ => err(t.pos, "E0280", "write `deprecated \"description\"`")
      if peek.tok == Kw("deprecated") then err(peek.pos, "E0293", "`deprecated` is written twice")
      r
    case _ => None

  /** k: index of the first token of the right side */
  private def classifyIsAnn(k: Int): Boolean =
    val e = rhsEnd(k)
    if e == k then err(toks(k).pos, "E0281", "the right side of the binding is empty")
    toks(k).tok match
      case Sym("\\") | Kw("case" | "do" | "extern" | "handle") | Sym("{") => false
      case Sym("(") if matching(k).contains(e - 1) && !(k + 1 < toks.length && toks(k + 1).tok == Kw("has")) => false
      case Sym("(") if k + 1 < toks.length && toks(k + 1).tok == Kw("has") => true
      case _ =>
        var j = k
        var depth = 0
        while j < e do
          val tk = toks(j).tok
          if isOpen(tk) then depth += 1
          else if isClose(tk) then depth -= 1
          else if depth == 0 && (tk == Sym("->") || tk == Kw("where")) then return true
          j += 1
        toks(k).tok match
          case Name(n) => types.isTypeHead(n)
          case _ => false

  private def bindingName(t: Token, n: String): Unit =
    if isUpperName(n) && !(n.contains('.') && internal) then
      err(t.pos, "E0282", s"`$n`: a binding name must not start with an uppercase letter (types are defined with `type`)")
    if n.contains('.') && !internal then
      err(t.pos, "E0283", s"the binding name `$n` must not contain `.` (a full name can be written only on the left of an implementation, `$n @Type: ...`)")

  private def parseWhere(): List[Where] =
    val out = ListBuffer[Where]()
    while peek.tok == Kw("where") do
      advance()
      val before = out.length
      var go = true
      while go do
        (peek.tok, peekAt(1).tok) match
          case (Name(v), Kw("has")) if isLowerStart(v) =>
            val vt = next()
            advance()
            val names = ListBuffer[(String, Pos)]()
            var more = true
            while more do
              (peek.tok, peekAt(1).tok) match
                case (Name(_), Kw("has")) => more = false
                case (Name(n), _) => names += ((n, next().pos))
                case _ => more = false
            if names.isEmpty then err(vt.pos, "E0284", "write the names after `has`")
            out += Where(v, vt.pos, names.toList)
          case _ => go = false
      if out.length == before then expected("`type-variable has name...` after `where`")
    out.toList

  private def typeParams(): List[(String, Pos)] =
    val ps = ListBuffer[(String, Pos)]()
    while (peek.tok match { case Name(v) => isLowerStart(v); case _ => false }) do
      val v = next()
      ps += ((v.tok match { case Name(s) => s; case _ => "" }, v.pos))
    ps.toList

  def parseItem(block: Boolean = false): Item =
    if peek.tok == Kw("deprecated") then
      err(peek.pos, "E0295", "an item cannot start with `deprecated` (write `deprecated \"...\"` before the `,` of a binding or a type definition)")
    val t = peek
    (t.tok, peekAt(1).tok) match
      case (Name("ns"), Name(n)) if isUpperName(n) =>
        err(t.pos, "E0299", s"`ns` is not part of Ranuncula 0.12 (bind a namespace with `$n: { ... },`)")
      case (Name(name), Sym(":")) if isUpperName(name) && !name.contains('.') =>
        advance(); advance()
        peek.tok match
          case Sym("{") =>
            advance()
            Item.INs(name, t.pos, parseLines(() => parseItem()))
          case Name(target) if isUpperName(target) && (peekAt(1).tok match { case Comma | Sym("}") | Eof => true; case _ => false }) =>
            val tp = next().pos
            Item.INsAlias(name, t.pos, target, tp)
          case _ =>
            err(peek.pos, "E0388", s"`$name: ...`: a name starting with an uppercase letter binds a namespace (`$name: { ... }`) or an alias of a namespace (`$name: Full.Name`); types are defined with `type`")
      case (Kw("project"), _) =>
        advance()
        expectSym("{", "`{` after `project`")
        val entries = parseLines { () =>
          (peek.tok, peekAt(1).tok) match
            case (Name(key), Sym(":")) =>
              val kt = next()
              advance()
              val vt = next()
              vt.tok match
                case Sym("[") =>
                  val l = ListBuffer[(String, Pos)]()
                  var go = true
                  while go do
                    val x = next()
                    x.tok match
                      case Str(s) => l += ((s, x.pos))
                      case Sym("]") => go = false
                      case _ => err(x.pos, "E0287", "invalid value in `project { }`")
                  ProjEntry(key, kt.pos, "", vt.pos, Some(l.toList))
                case Name(_) | NumT(_) | FloatT(_) =>
                  ProjEntry(key, kt.pos, vt.pos.src.slice(vt.pos.off, vt.stop), vt.pos, None)
                case _ => err(vt.pos, "E0287", "invalid value in `project { }`")
            case _ => expected("`key: value` in `project { }`")
        }
        Item.IProject(entries, t.pos)
      case (Kw("type"), _) => Item.IType(parseTypeDef())
      case (Kw("effect"), _) =>
        advance()
        val nt = next()
        val name = nt.tok match
          case Name(n) if isUpperName(n) && !n.contains('.') => n
          case _ => err(nt.pos, "E0379", "an effect name starts with an uppercase letter and has no `.`")
        val params = typeParams()
        expectSym("{", "`{` after the effect name")
        val ops = parseLines { () =>
          (peek.tok, peekAt(1).tok) match
            case (Name(op), Sym(":")) if isLowerStart(op) && !op.contains('.') =>
              val ot = next(); advance()
              (op, ot.pos, parseType())
            case _ => expected("an operation `name: type` in `effect { }`")
        }
        Item.IEffect(EDef(name, nt.pos, params, ops))
      case (Kw("alias"), _) =>
        advance()
        val nt = next()
        val name = nt.tok match
          case Name(n) if isUpperName(n) => n
          case _ => err(nt.pos, "E0288", "a type name starts with an uppercase letter")
        val params = typeParams()
        expectSym(":", "`:`")
        val ty = parseType()
        Item.IAlias(name, nt.pos, params, ty, deprecation())
      case (Name(n), Sym("@")) =>
        advance()
        if isUpperName(n) then err(t.pos, "E0282", s"`$n`: a binding name must not start with an uppercase letter (types are defined with `type`)")
        advance()
        val ty0 = parseTAtom()
        val more = ListBuffer[Ty]()
        while peek.tok == Sym("@") do { advance(); more += parseTAtom() }
        val ty = if more.isEmpty then ty0 else Ty.TApp(Ty.TName("#ats", t.pos), ty0 :: more.toList, t.pos)
        expectSym(":", "`:` after the implementation's type")
        Item.IImpl(n, t.pos, ty, parseExpr())
      case (Name(n), Sym(":")) =>
        advance()
        bindingName(t, n)
        advance()
        if classifyIsAnn(i) then
          val ty = parseType()
          peek.tok match
            case NumT(_) | FloatT(_) | Str(_) | Interp(_) | Sym("[" | "%{" | "#record(" | "#copy(" | "#re(" | "\\") =>
              val head = ty match
                case Ty.TName(h, _) => h
                case Ty.TApp(Ty.TName(h, _), _, _) => h
                case _ => ""
              err(peek.pos, "E0296", s"`$n: $head ...` is read as a type annotation, because its right side starts with the type name `$head`, and a type cannot contain what follows")
            case _ => ()
          val cons = parseWhere()
          Item.IAnn(n, t.pos, ty, cons, deprecation())
        else
          val e = parseExpr()
          Item.IValue(n, t.pos, e, deprecation())
      case (Sym("("), _) if destrAhead =>
        val p = parsePAtom()
        expectSym(":", "`:`")
        Item.IDestr(p, parseExpr(), t.pos)
      case _ =>
        if !block then
          t.tok match
            case Name(n) if isUpperName(n) => err(t.pos, "E0289", s"expected a binding; `$n` starts with an uppercase letter (types are defined with `type`)")
            case Kw(k) if peekAt(1).tok == Sym(":") => err(t.pos, "E0297", s"`$k` is a reserved word and cannot be a name")
            case _ => err(t.pos, "E0290", "expected a binding `name: value` (an expression cannot stand alone here)")
        Item.IExpr(parseExpr())

  private def parseTypeDef(): TDef =
    advance()
    val nt = next()
    val name = nt.tok match
      case Name(n) if isUpperName(n) && !n.contains('.') => n
      case _ => err(nt.pos, "E0288", "a type name starts with an uppercase letter")
    val params = typeParams()
    expectSym(":", "`:` after the type name")
    def ctor(): Ctor =
      peek.tok match
        case Sym("|") => advance()
        case _ => err(peek.pos, "E0298", s"write `|` before every constructor of a type, also the first one (`type $name: | ${Lexer.tokText(peek.tok)} ...`)")
      val ct = next()
      ct.tok match
        case Name(c) if isUpperName(c) && !c.contains('.') =>
          val fields = ListBuffer[Field]()
          val strict = ListBuffer[Boolean]()
          def bang(): Boolean = if peek.tok == Sym("!") then { advance(); true } else false
          var go = true
          while go do
            (peek.tok, peekAt(1).tok) match
              case (Sym("("), Name(f)) if isLowerStart(f) && peekAt(2).tok != Sym(")") && peekAt(2).tok != Sym("->") =>
                advance()
                val ft = next()
                val b = bang()
                val ty = if b then parseTAtom() else parseType()
                if peek.tok != Sym(")") && b then
                  err(peek.pos, "E0392", s"after `!` comes one type; wrap an applied type in parentheses: `($f !(List Num))`")
                expectSym(")", "`)`")
                fields += Field.FNamed(f, ft.pos, ty)
                strict += b
              case (Sym("!"), _) =>
                val bt = next()
                if !tatomStart then err(bt.pos, "E0391", "write a type after `!` (`!Num`, `!(List Num)`)")
                fields += Field.FPos(parseTAtom())
                strict += true
              case _ =>
                if tatomStart then { fields += Field.FPos(parseTAtom()); strict += false }
                else go = false
          Ctor(c, ct.pos, fields.toList, strict.toList)
        case _ => err(ct.pos, "E0291", "a constructor name starts with an uppercase letter")
    val ctors = ListBuffer(ctor())
    while peek.tok == Sym("|") do ctors += ctor()
    val derive = ListBuffer[(String, Pos)]()
    var dep: Deprec = None
    var go = true
    while go do
      peek.tok match
        case Kw("derive") =>
          val dt = next()
          val before = derive.length
          while (peek.tok match { case Name(_) => true; case _ => false }) do
            val x = next()
            derive += ((x.tok match { case Name(s) => s; case _ => "" }, x.pos))
          if derive.length == before then err(dt.pos, "E0292", "write the names to derive after `derive`")
        case Kw("deprecated") =>
          if dep.isDefined then err(peek.pos, "E0293", "`deprecated` is written twice")
          dep = deprecation()
        case _ => go = false
    TDef(name, nt.pos, params, ctors.toList, derive.toList, dep)

  /** a whole source: items, each ending with `,`. With exprs, an expression item is read as IExpr */
  def source(exprs: Boolean): List[Item] =
    val items = ListBuffer[Item]()
    var go = true
    while go do
      noExtraComma()
      peek.tok match
        case Eof => go = false
        case Sym("}") => err(peek.pos, "E0294", "this `}` has no matching `{`")
        case _ =>
          items += withCommaHint {
            val x = parseItem(block = exprs)
            peek.tok match
              case Sym("}") => err(peek.pos, "E0294", "this `}` has no matching `{`")
              case _ => expectComma()
            x
          }
    items.toList
