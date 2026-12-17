package rana.syntax

import rana.Diag
import Tok.*
import scala.collection.mutable.ListBuffer

object Parser:
  /** Type names known before parsing: the prelude's types. A file adds its own `type` and `effect` names. */
  val builtinTypes: Set[String] =
    Set("Num", "Float", "Text", "Bytes", "Array", "Io", "Eff", "Bool", "Maybe", "Result", "List", "Unit",
      "Pair", "Order", "Error", "Map", "Set", "Test", "Type", "Seed", "Regex", "Path")

  def parseFile(file: String, src: String, extraTypes: Set[String] = Set.empty): List[Decl] =
    val toks = Lexer.lex(file, src)
    val types = builtinTypes ++ extraTypes ++ declaredTypes(toks)
    val p = new Parser(toks, types)
    p.fileBody()

  /** names introduced by `type X`, `alias X` and `effect X` anywhere in the tokens */
  def declaredTypes(toks: Vector[Token]): Set[String] =
    toks.indices.collect {
      case k if k + 1 < toks.size && (toks(k).tok match { case Kw("type" | "alias" | "effect") => true; case _ => false }) =>
        toks(k + 1).tok match { case Upper(n) => n; case _ => "" }
    }.toSet - ""

final class Parser(toks: Vector[Token], typeNames: Set[String]):
  private var k = 0
  private def cur: Token = toks(k)
  private def tok: Tok = toks(k).tok
  private def pos: Pos = toks(k).pos
  private def next(): Token = { val t = toks(k); if k < toks.size - 1 then k += 1; t }
  private def err(p: Pos, msg: String): Nothing = throw Diag.Error(p, "syntax error", msg)
  private def show(t: Tok): String = t match
    case Lower(n) => s"`$n`"
    case Upper(n) => s"`$n`"
    case Qual(p, n) => s"`${(p :+ n).mkString(".")}`"
    case Sym(n) => s"`$n`"
    case Prim(n) => s"`#$n`"
    case Num(t) => s"`$t`"
    case Str(_) => "a string"
    case Kw(w) => s"`$w`"
    case Punct(p) => s"`$p`"
    case Eof => "the end of the file"
  private def isP(p: String) = tok == Punct(p)
  private def expect(p: String, what: String = ""): Token =
    if isP(p) then next()
    else err(pos, s"expected `$p`${if what.isEmpty then "" else " " + what} but found ${show(tok)}")
  private def expectComma(what: String): Unit =
    if isP(",") then next()
    else
      val hint = if k > 0 && toks(k - 1).pos.line < pos.line then s" (add `,` at the end of line ${toks(k - 1).pos.line})" else ""
      err(pos, s"expected `,` after $what but found ${show(tok)}$hint")

  // ---------------- declarations ----------------

  def fileBody(): List[Decl] =
    val ds = decls(top = true)
    if tok != Eof then err(pos, s"unexpected ${show(tok)}")
    ds

  /** declarations of a namespace or file, each ending with `,`, until `}` or the end */
  private def decls(top: Boolean): List[Decl] =
    val out = ListBuffer[Decl]()
    while tok != Eof && !isP("}") do
      out ++= decl(top)
    out.toList

  private def decl(top: Boolean): List[Decl] =
    val p = pos
    tok match
      case Kw("project") =>
        next()
        expect("{", "after `project`")
        val entries = ListBuffer[(String, List[Token])]()
        while !isP("}") do
          val name = tok match { case Lower(n) => next(); n; case t => err(pos, s"expected a project item but found ${show(t)}") }
          expect(":")
          val vs = ListBuffer[Token]()
          while !isP(",") && !isP("}") && tok != Eof do vs += next()
          expectComma(s"the project item `$name`")
          entries += ((name, vs.toList))
        expect("}")
        expectComma("`project { }`")
        List(Decl.Project(entries.toList, p))
      case Kw("type") =>
        next()
        val name = upperName("a type name")
        val params = ListBuffer[String]()
        while tok.isInstanceOf[Lower] do params += lowerName()
        expect(":", s"after the type name `$name`")
        val ctors = ListBuffer[Ctor]()
        if !isP("|") then err(pos, "expected `|` before the constructor (write `|` before every constructor)")
        while isP("|") do
          next()
          val cp = pos
          val cname = upperName("a constructor name")
          val fields = ListBuffer[(Option[String], TypeExpr)]()
          while !isP("|") && !isP(",") && tok != Kw("derive") && tok != Kw("deprecated") && tok != Eof do
            fields += ctorField()
          ctors += Ctor(cname, fields.toList, cp)
        if tok == Kw("derive") then
          next()
          while !isP(",") && tok != Eof do next()
        expectComma(s"the type `$name`")
        List(Decl.TypeDef(name, params.toList, ctors.toList, p))
      case Kw("effect") =>
        next()
        val name = upperName("an effect name")
        val params = ListBuffer[String]()
        while tok.isInstanceOf[Lower] do params += lowerName()
        expect("{", s"after the effect name `$name`")
        val ops = ListBuffer[(String, TypeExpr, Pos)]()
        while !isP("}") do
          val op = pos
          val n = lowerName()
          expect(":")
          val t = typeExpr()
          expectComma(s"the operation `$n`")
          ops += ((n, t, op))
        expect("}")
        expectComma(s"the effect `$name`")
        List(Decl.EffectDef(name, params.toList, ops.toList, p))
      case Upper(name) if toks(k + 1).tok == Punct(":") =>
        next(); next()
        if isP("{") then
          next()
          val body = decls(top = false)
          expect("}", s"to close the namespace `$name`")
          expectComma(s"the namespace `$name`")
          List(Decl.Namespace(name, body, p))
        else err(pos, s"expected `{` for the namespace `$name` (namespace aliases are not supported yet)")
      case Lower(_) | Sym(_) if toks(k + 1).tok == Punct(":") => List(binding())
      case Punct("(") =>
        val pat = patAtom()
        expect(":")
        val rhs = expr()
        expectComma("the binding")
        List(Decl.Destructure(pat, rhs, p))
      case t => err(p, s"expected a binding but found ${show(t)}")

  private def ctorField(): (Option[String], TypeExpr) =
    if isP("(") && toks(k + 1).tok.isInstanceOf[Lower] && toks(k + 2).tok != Punct(")") && toks(k + 2).tok != Punct("->") then
      next()
      val n = lowerName()
      val t = typeExpr()
      expect(")")
      (Some(n), t)
    else (None, typeAtom())

  /** `name: rhs,` where rhs is a value or a type annotation (spec "Deciding the right side", A13-2) */
  private def binding(): Decl =
    val p = pos
    val name = tok match { case Lower(n) => n; case Sym(n) => n; case _ => "" }
    next(); expect(":")
    if isAnnotation() then
      val t = typeExpr()
      expectComma(s"the type annotation of `$name`")
      Decl.Annot(name, t, p)
    else
      val rhs = expr()
      expectComma(s"the binding `$name`")
      Decl.Value(name, rhs, p)

  private def isAnnotation(): Boolean =
    tok match
      case Punct("\\") | Kw("case" | "do" | "extern" | "handle") | Punct("{") => return false
      case _ =>
    // scan to the `,` that ends the binding
    var j = k
    var depth = 0
    var arrow = false
    while toks(j).tok != Eof && !(depth == 0 && (toks(j).tok == Punct(",") || toks(j).tok == Punct("}"))) do
      toks(j).tok match
        case Punct("(" | "[" | "{") => depth += 1
        case Punct(")" | "]" | "}") => depth -= 1
        case Punct("->") if depth == 0 => arrow = true
        case _ =>
      j += 1
    val wrapped = isP("(") && matching(k) == j - 1
    if wrapped then return toks(k + 1).tok == Kw("has")
    if arrow then return true
    tok match
      case Upper(n) => typeNames(n)
      case Qual(_, n) => n.head.isUpper && typeNames(n)
      case _ => false

  private def matching(open: Int): Int =
    var j = open
    var depth = 0
    while
      toks(j).tok match
        case Punct("(" | "[" | "{") => depth += 1
        case Punct(")" | "]" | "}") => depth -= 1
        case _ =>
      j += 1
      depth > 0 && toks(j).tok != Eof
    do ()
    j - 1

  private def upperName(what: String): String = tok match
    case Upper(n) => next(); n
    case t => err(pos, s"expected $what but found ${show(t)}")
  private def lowerName(): String = tok match
    case Lower(n) => next(); n
    case t => err(pos, s"expected a name but found ${show(t)}")

  // ---------------- types ----------------

  def typeExpr(): TypeExpr =
    val a = typeApp()
    if isP("->") then { next(); TypeExpr.TArrow(a, typeExpr()) } else a

  private def typeApp(): TypeExpr =
    val f = typeAtom()
    val args = ListBuffer[TypeExpr]()
    while startsTypeAtom do args += typeAtom()
    if args.isEmpty then f else TypeExpr.TApp(f, args.toList)

  private def startsTypeAtom: Boolean = tok match
    case Upper(_) | Lower(_) | Qual(_, _) | Punct("(" | "{" | "!") => true
    case _ => false

  private def typeAtom(): TypeExpr =
    val p = pos
    tok match
      case Upper(n) => next(); TypeExpr.TName(Nil, n, p)
      case Qual(path, n) => next(); TypeExpr.TName(path, n, p)
      case Lower(n) => next(); if n.startsWith("_") then TypeExpr.THole(n, p) else TypeExpr.TVar(n, p)
      case Punct("!") => next(); TypeExpr.TStrict(typeAtom())
      case Punct("(") =>
        next()
        if tok == Kw("has") then
          next()
          val names = ListBuffer[String]()
          while !isP(")") do names += (next().tok match { case Lower(n) => n; case Sym(n) => n; case Qual(q, n) => (q :+ n).mkString("."); case t => err(p, s"unexpected ${show(t)} in `(has ...)`") })
          next()
          TypeExpr.THas(names.toList, p)
        else
          val t = typeExpr()
          expect(")")
          t
      case Punct("{") =>
        next()
        val items = ListBuffer[TypeExpr]()
        var rest: Option[String] = None
        while !isP("}") do
          if isP("..") then { next(); rest = Some(lowerName()) }
          else items += typeAtom()
        next()
        TypeExpr.TRow(items.toList, rest, p)
      case t => err(p, s"expected a type but found ${show(t)}")

  // ---------------- expressions ----------------

  /** expression: applications joined by `|>` */
  def expr(): Expr =
    var e = app()
    while tok == Sym("|>") do
      val p = pos
      next()
      val rhs = app()
      e = rhs match
        case Expr.App(f, args, ap) => Expr.App(f, args :+ e, ap)
        case f => Expr.App(f, List(e), p)
    e

  private def startsAtom: Boolean = tok match
    case Lower(_) | Upper(_) | Qual(_, _) | Prim(_) | Num(_) | Str(_) | Kw("resume") => true
    case Sym(s) => s != "|>"
    case Punct("(" | "[" | "{") => true
    case _ => false

  private def startsTrailing: Boolean = tok match
    case Punct("\\") | Kw("case" | "do" | "handle") => true
    case _ => false

  private def app(): Expr =
    val p = pos
    if startsTrailing then return trailing()
    if !startsAtom then err(p, s"expected an expression but found ${show(tok)}")
    val f = atom()
    val args = ListBuffer[Expr]()
    while startsAtom || startsTrailing do
      if startsTrailing then args += trailing() else args += atom()
    if args.isEmpty then f else Expr.App(f, args.toList, p)

  /** lambda, case, do and handle: they extend to the next `,` or closing bracket */
  private def trailing(): Expr =
    val p = pos
    tok match
      case Punct("\\") =>
        next()
        val params = ListBuffer[Pat]()
        while !isP(".") do
          if tok == Eof then err(p, "expected `.` after the parameters of the lambda")
          params += lamParam()
        if params.isEmpty then err(p, "a lambda needs at least one parameter")
        next()
        Expr.Lam(params.toList, expr(), p)
      case Kw("case") =>
        next()
        val scrut = app()
        val arms = ListBuffer[Arm]()
        if !isP("|") then err(pos, s"expected `|` to start an arm of `case` but found ${show(tok)}")
        while isP("|") do
          next()
          val alts = ListBuffer(pattern())
          while isP("|") do { next(); alts += pattern() }
          val guard = if tok == Kw("if") then { next(); Some(app()) } else None
          expect("->", "after the pattern")
          arms += Arm(alts.toList, guard, expr())
        Expr.Case(scrut, arms.toList, p)
      case Kw("do") =>
        next()
        expect("{", "after `do`")
        val lines = ListBuffer[DoLine]()
        while !isP("}") do
          val lp = pos
          val line =
            if (tok.isInstanceOf[Lower] || isP("(") || isP("[")) && arrowAhead() then
              val pat = pattern()
              expect("<-")
              DoLine.Bind(pat, expr(), lp)
            else tok match
              case Lower(n) if toks(k + 1).tok == Punct(":") =>
                next(); next(); DoLine.Let(n, expr(), lp)
              case _ => DoLine.Exec(expr(), lp)
          expectComma("the line of `do`")
          lines += line
        next()
        if lines.isEmpty then err(p, "`do { }` needs at least one line")
        Expr.Do(lines.toList, p)
      case Kw("handle") =>
        next()
        val comp = app()
        val arms = ListBuffer[HandlerArm]()
        var pure: Option[(Pat, Expr)] = None
        if !isP("|") then err(pos, "expected `|` to start an arm of `handle`")
        while isP("|") do
          next()
          val ap = pos
          tok match
            case Lower("pure") =>
              next()
              val pt = patAtom()
              expect("->")
              pure = Some((pt, expr()))
            case Qual(path, op) =>
              next()
              val args = ListBuffer[Pat]()
              while !isP("->") do args += patAtom()
              next()
              arms += HandlerArm(path, op, args.toList, expr(), ap)
            case t => err(ap, s"expected an operation (`Effect.op`) or `pure` but found ${show(t)}")
        Expr.Handle(comp, arms.toList, pure, p)
      case _ => err(p, "expected an expression")

  /** whether `<-` comes before the next `,` at depth 0 */
  private def arrowAhead(): Boolean =
    var j = k
    var depth = 0
    while toks(j).tok != Eof do
      toks(j).tok match
        case Punct("(" | "[" | "{") => depth += 1
        case Punct(")" | "]" | "}") => if depth == 0 then return false else depth -= 1
        case Punct(",") if depth == 0 => return false
        case Punct("<-") if depth == 0 => return true
        case _ =>
      j += 1
    false

  private def lamParam(): Pat =
    val p = pos
    tok match
      case Lower(n) => next(); if n == "_" then Pat.PWild(p) else Pat.PVar(n, p)
      case Punct("(") if toks(k + 1).tok.isInstanceOf[Lower] =>
        // (name Type)
        next()
        val n = lowerName()
        typeExpr()
        expect(")")
        Pat.PVar(n, p)
      case _ => patAtom()

  private def atom(): Expr =
    val p = pos
    next().tok match
      case Lower(n) => Expr.Var(n, p)
      case Kw("resume") => Expr.Var("resume", p)
      case Sym(n) => Expr.Var(n, p)
      case Upper(n) => Expr.Con(Nil, n, p)
      case Qual(path, n) => if n.head.isUpper then Expr.Con(path, n, p) else Expr.QVar(path, n, p)
      case Prim(n) => Expr.PrimRef(n, p)
      case Num(t) => Expr.NumLit(t, p)
      case Str(parts) =>
        Expr.StrLit(parts.map {
          case StrPart.Chunk(s) => Left(s)
          case StrPart.Embed(ts) =>
            val sub = new Parser(ts, typeNames)
            val e = sub.expr()
            if sub.tok != Eof then sub.err(sub.pos, s"unexpected ${sub.show(sub.tok)} in `\\( )`")
            Right(e)
        }, p)
      case Punct("(") =>
        if isP(")") then err(p, "empty parentheses (write `Unit` for the unit value)")
        val e = expr()
        if isP(",") then err(pos, "`,` cannot be used inside brackets (separate elements with spaces, and wrap applications in parentheses)")
        expect(")")
        e
      case Punct("[") =>
        val items = ListBuffer[Expr]()
        while !isP("]") do
          if isP(",") then err(pos, "`,` cannot be used inside brackets (separate elements with spaces, and wrap applications in parentheses)")
          if isP("..") || isP("..=") then
            val incl = isP("..=")
            next()
            val to = atom()
            if items.size != 1 then err(p, "a range has the form `[a .. b]` or `[a ..= b]`")
            expect("]")
            return Expr.Range(items.head, to, incl, p)
          items += atom()
        next()
        Expr.ListLit(items.toList, p)
      case Punct("{") =>
        val binds = ListBuffer[Decl]()
        var result: Option[Expr] = None
        while !isP("}") do
          if result.isDefined then err(pos, "only the last item of a block can be an expression without a name")
          tok match
            case Lower(_) | Sym(_) if toks(k + 1).tok == Punct(":") => binds += binding()
            case _ =>
              result = Some(expr())
              expectComma("the last expression of the block")
        next()
        result match
          case Some(r) => Expr.Block(binds.toList, r, p)
          case None => err(p, if binds.isEmpty then "an empty block `{}`" else "the last item of a block must be an expression")
      case t => err(p, s"expected an expression but found ${show(t)}")

  // ---------------- patterns ----------------

  /** a pattern in an arm: constructors may take arguments without parentheses */
  private def pattern(): Pat =
    val p = pos
    tok match
      case Upper(n) => next(); Pat.PCon(Nil, n, patArgs(), p)
      case Qual(path, n) if n.head.isUpper => next(); Pat.PCon(path, n, patArgs(), p)
      case _ => patAtom()

  private def patArgs(): List[Pat] =
    val out = ListBuffer[Pat]()
    while (tok match { case Lower(_) | Upper(_) | Num(_) | Str(_) | Punct("(" | "[") => true; case Qual(_, n) => n.head.isUpper; case _ => false }) do
      out += patAtom()
    out.toList

  private def patAtom(): Pat =
    val p = pos
    next().tok match
      case Lower(n) => if n == "_" then Pat.PWild(p) else Pat.PVar(n, p)
      case Upper(n) => Pat.PCon(Nil, n, Nil, p)
      case Qual(path, n) if n.head.isUpper => Pat.PCon(path, n, Nil, p)
      case Num(t) => Pat.PNum(t, p)
      case Str(List(StrPart.Chunk(s))) => Pat.PStr(s, p)
      case Punct("(") =>
        val r = pattern()
        expect(")")
        r
      case Punct("[") =>
        val items = ListBuffer[Pat]()
        var rest: Option[Pat] = None
        while !isP("]") do
          if isP("..") then
            next()
            if rest.isDefined then err(pos, "`..` can appear only once in a list pattern")
            rest = Some(patAtom())
            if !isP("]") then err(pos, "patterns after `..rest` are not supported yet")
          else items += patAtom()
        next()
        Pat.PList(items.toList, rest, p)
      case t => err(p, s"expected a pattern but found ${show(t)}")
