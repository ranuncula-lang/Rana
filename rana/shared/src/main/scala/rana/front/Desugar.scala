package rana.front

import rana.{Diag, Pos}
import rana.syntax.*
import rana.eval.Num as N
import scala.collection.mutable
import E.*

/** What a namespace holds after desugaring. */
enum XItem:
  case XType(n: String, rhs: E, pos: Pos)                                  // Sum (Fields ...) or an alias; Lam (Type...) for parameters
  case XAnn(n: String, ty: E, pos: Pos, where: List[Where])                // annotation without holes
  case XDef(n: String, rhs: E, pos: Pos)
  case XDecl(n: String, ty: E, pos: Pos)                                   // annotation with holes
  case XImpl(n: String, ty: E, rhs: E, pos: Pos, derived: Option[SumInfo])
  case XSub(ns: XNs)
  case XDeprecated(n: String, pos: Pos, desc: String)
  case XEffect(n: String, nparams: Int, pos: Pos)

final case class XNs(name: String, path: List[String], pos: Pos, items: List[XItem])

/** a type defined with `type`. si_path is None for the prelude */
final case class SumInfo(full: String, path: Option[List[String]], nparams: Int,
                         ctors: List[(String, List[E], Option[List[String]])], strict: List[List[Boolean]])

/** Lowering the surface syntax into the core syntax (a port of Rana's desugar.ml). */
final class Desugar:
  import XItem.*

  val warnings = mutable.ListBuffer[Diag.Warn]()
  val sumTable = mutable.LinkedHashMap[String, SumInfo]()
  /** extern declarations: index -> (type, module file, function name, full name, position) */
  val externs = mutable.ArrayBuffer[(E, String, String, String, Pos)]()
  /** operations of effects: full name of the operation -> number of arguments */
  val opKeys = mutable.HashMap[String, Int]()
  val effectOps = mutable.HashMap[String, List[String]]()
  val userNamespaces = mutable.ListBuffer[String]()
  val uncommonFields = mutable.ListBuffer[String]()
  /** the right sides of derived `compare` implementations, kept only if every field type has `compare` */
  val derivedCompareDefs = mutable.ArrayBuffer[E]()
  /** right sides made from type definitions (constructors and accessors): not collected as tests */
  val generated = mutable.ArrayBuffer[E]()
  object derivedCompare:
    def contains(e: E): Boolean = derivedCompareDefs.exists(_ eq e)

  private[rana] var counter = 0
  private def fresh(base: String): String = { counter += 1; s"#$base$counter" }
  private def syntaxErr(p: Pos, code: String, msg: String): Nothing = Diag.syntax(p, code, msg)

  private def prelude(name: String, pos: Pos): E = Var("#prelude." + name, pos)
  private def rooted(name: String, pos: Pos): E = Var("#root." + name, pos)
  private def fullName(path: Option[List[String]], n: String) = path match
    case None | Some(Nil) => n
    case Some(ps) => (ps :+ n).mkString(".")
  private def holes(k: Int, pos: Pos): List[E] = List.fill(k)(Var("_", pos))
  private def pct(k: Int, pos: Pos): E = Var("%" + k, pos)
  private def refName(path: Option[List[String]], n: String, pos: Pos): E = path match
    case None => prelude(n, pos)
    case Some(ps) => rooted((ps :+ n).mkString("."), pos)
  private def tvar(k: Int): String = if k <= 26 then ('a' + k - 1).toChar.toString else "t" + k

  // ---- lists ----
  private val listChunk = 64

  def listOf(pos: Pos, items: List[E]): E =
    def conses(pos: Pos, items: List[E]): E = items.foldRight(prelude("Nil", pos))((x, acc) => App(prelude("Cons", x.pos), List(x, acc), x.pos))
    if items.length <= listChunk then conses(pos, items)
    else
      def up(es: List[E]): E = es match
        case List(e) => e
        case _ => up(es.grouped(listChunk).toList.map(g => App(prelude("#List.concat", g.head.pos), List(conses(g.head.pos, g)), g.head.pos)))
      up(items.grouped(listChunk).toList.map(g => conses(g.head.pos, g)))

  // ---- namespace aliases: alias -> replacement prefix ----
  type Aliases = List[(String, String)]

  def applyAlias(al: Aliases, name: String): String =
    val k = name.indexOf('.')
    if k > 0 then
      al.find(_._1 == name.substring(0, k)) match
        case Some((_, repl)) => repl + name.substring(k)
        case None => name
    else al.find(_._1 == name).map(_._2).getOrElse(name)

  val coreTypeNames = List("Type", "Num", "Float", "Text", "Bytes", "Array", "Io", "Eff")

  private def aliasTarget(target: String, pos: Pos): String =
    if userNamespaces.contains(target) then "#root." + target
    else if Desugar.initialNamespaces.contains(target) then "#prelude." + target
    else syntaxErr(pos, "E0302", s"the target of the namespace alias, `$target`, is not a namespace (write its full name from the root)")

  private def aliasesOf(items: List[Item]): Aliases =
    val seen = mutable.HashSet[String]()
    items.collect { case Item.INsAlias(a, ap, target, tp) =>
      if seen(a) then syntaxErr(ap, "E0344", s"the alias `$a` is defined twice in the same place")
      seen += a
      if coreTypeNames.contains(a) then
        Diag.typeErr(ap, "E0508", s"`$a` is a core type of the language and cannot be the name of a namespace")
      if userNamespaces.contains(a) || Desugar.initialNamespaces.contains(a) then
        warnings += Diag.Warn(ap, "W0006", s"the alias `$a` hides the namespace with the same name (`$a.x` refers to names through the alias)")
      (a, aliasTarget(target, tp))
    }

  // ---- types ----
  def lowerTy(al: Aliases, params: List[String], t: Ty): E = t match
    case Ty.TName(n, p) => Var(applyAlias(al, n), p)
    case Ty.TVar(v, p) => params.indexOf(v) match
      case -1 => Var(v, p)
      case k => pct(k + 1, p)
    case Ty.TApp(h, args, p) => App(lowerTy(al, params, h), args.map(lowerTy(al, params, _)), p)
    case Ty.TArrow(a, b, p) => App(Var("->", p), List(lowerTy(al, params, a), lowerTy(al, params, b)), p)
    case Ty.TRow(effs, tail, p) =>
      val tl = tail match
        case Some((v, vp)) => lowerTy(al, params, Ty.TVar(v, vp))
        case None => Var("#closed", p)
      App(Var("#row", p), effs.map(lowerTy(al, params, _)) :+ tl, p)
    case Ty.THas(names, p) => App(Var("#has", p), names.map((n, np) => Var(applyAlias(al, n), np)), p)

  def hasHole(t: Ty): Boolean = t match
    case Ty.TVar(v, _) => v.length > 1 && v(0) == '_'
    case Ty.TName(_, _) => false
    case Ty.TApp(h, args, _) => hasHole(h) || args.exists(hasHole)
    case Ty.TArrow(a, b, _) => hasHole(a) || hasHole(b)
    case Ty.TRow(effs, _, _) => effs.exists(hasHole)
    case Ty.THas(_, _) => false

  // ---- literals ----
  private def literalKey(e: Expr): Option[(String, String)] = e match
    case Expr.ENum(NumV.NNum(q), _) => Some(("i" + N.show(q), N.show(q)))
    case Expr.ENum(NumV.NFloat(f), _) if !f.isNaN => Some(("f" + f.toString, f.toString))
    case Expr.EStr(t, _) => Some(("s" + t, "\"" + t + "\""))
    case _ => None

  // ---- patterns ----
  def lowerPat(al: Aliases, p: Pat): FPat = p match
    case Pat.PWild(pos) => FPat.PWild(pos)
    case Pat.PVar(n, pos) => FPat.PVar(n, pos)
    case Pat.PNum(q, pos) => FPat.PLit(Num(q, pos))
    case Pat.PStr(x, pos) => FPat.PLit(Str(x, pos))
    case Pat.PCon(c, pos, args) =>
      FPat.PCon(applyAlias(al, c), pos, args.map {
        case PArg.APat(q) => FPArg.APat(lowerPat(al, q))
        case PArg.AField(f, fp, q) => FPArg.AField(f, fp, q.map(lowerPat(al, _)))
      })
    case Pat.PList(front, rest, back, pos) => FPat.PList(front.map(lowerPat(al, _)), rest, back.map(lowerPat(al, _)), pos)

  // ---- expressions ----
  private[rana] var inArm = false

  def lower(al: Aliases, e: Expr): E =
    def lo(x: Expr) = lower(al, x)
    e match
      case Expr.EVar(n, p) => Var(applyAlias(al, n), p)
      case Expr.ENum(q, p) => Num(q, p)
      case Expr.EStr(x, p) => Str(x, p)
      case Expr.EParen(x, _) => lo(x)
      case Expr.EInterp(parts, p) =>
        val pieces = parts.map {
          case IPart.IText(x) => Str(x, p)
          case IPart.ICode(last, cp) => App(prelude("display", cp), List(lo(last)), cp)
        }
        pieces match
          case Nil => Str("", p)
          case first :: rest => rest.foldLeft(first)((acc, x) => App(prelude("#Text.concat", p), List(acc, x), p))
      case Expr.EApp(f, args, p) => App(lo(f), args.map(lo), p)
      case Expr.ELam(params, body, p) => lowerLambda(al, params, body, p)
      case Expr.EBlock(Nil, last, p) =>
        warnings += Diag.Warn(p, "W0014", "this `{ }` has no bindings, so it is the same as `( )` (write `( )`)")
        lo(last)
      case Expr.EBlock(items, last, p) => lowerBlock(al, items, last, p)
      case Expr.ECase(v, arms, p) =>
        Case(lo(v), arms.map(a => FArm(a.pats.map(lowerPat(al, _)), a.guard.map(lo), lo(a.body), a.pos)), p)
      case Expr.EDo(stmts, p) => lowerDo(al, stmts, p)
      case Expr.EList(items, p) => listOf(p, items.map(lo))
      case Expr.EMap(items, p) =>
        if items.length % 2 == 1 then
          syntaxErr(p, "E0365", "`%{ }` has an odd number of elements (write keys and values alternately; wrap an application in parentheses)")
        val seen = mutable.HashSet[String]()
        val pairs = items.grouped(2).toList.map { case List(k, v) =>
          literalKey(k).foreach { (key, shown) =>
            if seen(key) then syntaxErr(k.pos, "E0304", s"the key $shown appears twice in `%{ }` (literal keys with the same value are not allowed)")
            seen += key
          }
          App(prelude("Pair", k.pos), List(lo(k), lo(v)), k.pos)
        case _ => Diag.internal("map pairs")
        }
        App(prelude("Map.of", p), List(listOf(p, pairs)), p)
      case Expr.ERecord(c, cp, fields, p) =>
        Sugar("record", (Var(applyAlias(al, c), cp), false) :: fields.map((f, fp, x) => (App(Var(f, fp), List(lo(x)), fp), true)), p)
      case Expr.ECopy(c, cp, v, fields, p) =>
        Sugar("copy", (Var(applyAlias(al, c), cp), false) :: (lo(v), false) :: fields.map((f, fp, x) => (App(Var(f, fp), List(lo(x)), fp), true)), p)
      case Expr.ERe(x, xp, p) =>
        rana.eval.Extern.regexError(x).foreach(m => syntaxErr(xp, "E0323", s"invalid regular expression (InvalidRegex): $m"))
        App(prelude("#Regex.checked", p), List(Str(x, xp)), p)
      case Expr.EAt(x, ty, p) => At(lo(x), lowerTy(al, Nil, ty), p)
      case Expr.ERange(a, b, incl, p) => App(prelude(if incl then "List.range" else "List.range-until", p), List(lo(a), lo(b)), p)
      case Expr.EResume(v, p) =>
        if !inArm then syntaxErr(p, "E0380", "`resume` can only be used in an arm of `handle` for an operation")
        App(Var("#resume", p), List(lo(v)), p)
      case Expr.EHandle(c, arms, p) =>
        val seen = mutable.HashSet[String]()
        val harms = arms.map { a =>
          val op = if a.op == "pure" then "pure" else applyAlias(al, a.op)
          if seen(op) then syntaxErr(a.pos, "E0381", s"`${a.op}` has two arms in the same `handle`")
          seen += op
          val params = a.pats.map {
            case Pat.PVar(n, np) => Param.QName(n, np)
            case Pat.PWild(wp) => Param.QWild(wp)
            case q => Param.QPat(q)
          }
          val isPure = a.op == "pure"
          if isPure && params.length != 1 then syntaxErr(a.pos, "E0382", "the `pure` arm of `handle` takes exactly one pattern (`| pure x -> body`)")
          if !isPure && countResume(a.body) >= 2 then
            warnings += Diag.Warn(a.pos, "W0015", "`resume` is used twice in this arm (a resumption can be used once; the second use is a runtime error)")
          val saved = inArm
          inArm = !isPure
          val fn =
            try lowerLambda(al, if isPure then params else params :+ Param.QName("#resume", a.opPos), a.body, a.pos)
            finally inArm = saved
          FHArm(op, a.opPos, fn)
        }
        Handle(lo(c), harms, p)
      case Expr.EExtern(_, _, p) =>
        syntaxErr(p, "E0346", "`extern` can only be the whole right side of a binding directly inside a namespace (with a type annotation)")

  /** the number of `resume` an arm surely runs: branches of `case` count as their maximum; lambdas and inner arms are not counted */
  private def countResume(e: Expr): Int =
    val c = countResume
    def itemSum(items: List[Item]) = items.map {
      case Item.IValue(_, _, x, _) => c(x)
      case Item.IDestr(_, x, _) => c(x)
      case Item.IExpr(x) => c(x)
      case _ => 0
    }.sum
    e match
      case Expr.EResume(v, _) => 1 + c(v)
      case Expr.ECase(sc, arms, _) => c(sc) + arms.map(a => a.guard.map(c).getOrElse(0) + c(a.body)).foldLeft(0)(math.max)
      case Expr.EHandle(comp, _, _) => c(comp)
      case Expr.ELam(_, _, _) => 0
      case Expr.EApp(f, args, _) => c(f) + args.map(c).sum
      case Expr.EBlock(items, last, _) => itemSum(items) + c(last)
      case Expr.EDo(stmts, _) => stmts.map {
        case Stmt.SBind(_, _, x) => c(x)
        case Stmt.SLet(_, _, x) => c(x)
        case Stmt.SDestr(_, x, _) => c(x)
        case Stmt.SExpr(x) => c(x)
        case Stmt.SAnn(_, _, _) => 0
      }.sum
      case Expr.EParen(x, _) => c(x)
      case Expr.EAt(x, _, _) => c(x)
      case Expr.EList(l, _) => l.map(c).sum
      case Expr.EMap(l, _) => l.map(c).sum
      case Expr.ERecord(_, _, fs, _) => fs.map(f => c(f._3)).sum
      case Expr.ECopy(_, _, v, fs, _) => c(v) + fs.map(f => c(f._3)).sum
      case Expr.EInterp(parts, _) => parts.map { case IPart.ICode(x, _) => c(x); case _ => 0 }.sum
      case Expr.ERange(a, b, _, _) => c(a) + c(b)
      case _ => 0

  def lowerLambda(al: Aliases, params: List[Param], body: Expr, p: Pos): E =
    val (types, binds) = params.zipWithIndex.map { (q, i) =>
      val k = i + 1
      q match
        case Param.QName(n, np) => (Var("_", np), Some((acc: E) => Bind(n, pct(k, np), acc, np)))
        case Param.QWild(wp) => (Var("_", wp), None)
        case Param.QTyped(n, np, ty) => (lowerTy(al, Nil, ty), if n == "_" then None else Some((acc: E) => Bind(n, pct(k, np), acc, np)))
        case Param.QPat(pat) =>
          val pp = pat.pos
          (Var("_", pp), Some((acc: E) => Destr(lowerPat(al, pat), pct(k, pp), acc, pp)))
    }.unzip
    val seen = mutable.HashSet[String]()
    params.foreach { q =>
      val names = q match
        case Param.QName(n, np) => if n == "_" then Nil else List((n, np))
        case Param.QTyped(n, np, _) => if n == "_" then Nil else List((n, np))
        case Param.QPat(pat) => Syntax.patVars(pat)
        case Param.QWild(_) => Nil
      names.foreach { (n, np) =>
        if seen(n) then syntaxErr(np, "E0347", s"the parameter `$n` appears twice")
        seen += n
      }
    }
    val b = binds.foldRight(lower(al, body))((bd, acc) => bd.map(_(acc)).getOrElse(acc))
    Lam(types, b, p)

  /** { }: an unordered group of bindings and the last expression */
  def lowerBlock(al0: Aliases, items: List[Item], last: Expr, p: Pos): E =
    val al = aliasesOf(items) ++ al0
    val anns = mutable.HashMap[String, (Pos, E)]()
    val defs = mutable.ListBuffer[(String, Pos, E)]()
    val seen = mutable.HashSet[String]()
    def define(n: String, np: Pos, rhs: E): Unit =
      if seen(n) then syntaxErr(np, "E0348", s"`$n` is bound twice in the same `{ }` (make an inner `{ }` to hide a name)")
      seen += n
      defs += ((n, np, rhs))
    items.foreach {
      case Item.IValue(n, np, x, dep) =>
        dep.foreach((_, dp) => syntaxErr(dp, "E0349", "`deprecated` can only follow bindings directly inside a namespace"))
        define(n, np, lower(al, x))
      case Item.IAnn(n, np, ty, cons, _) =>
        if anns.contains(n) then syntaxErr(np, "E0350", s"`$n` has two type annotations")
        if hasHole(ty) then syntaxErr(np, "E0351", "names with per-type implementations (annotations with holes) can only be declared directly inside a namespace")
        cons.headOption.foreach(w => syntaxErr(w.pos, "E0352", "`where` constraints can only be written on annotations directly inside a namespace"))
        anns(n) = (np, lowerTy(al, Nil, ty))
      case Item.IDestr(pat, x, dp) =>
        val tmp = fresh("d")
        define(tmp, dp, lower(al, x))
        val core = lowerPat(al, pat)
        Syntax.patVars(pat).foreach((v, vp) => define(v, vp, Destr(core, Var(tmp, dp), Var(v, vp), dp)))
      case Item.IExpr(x) =>
        warnings += Diag.Warn(x.pos, "W0013", "this item has no name and is not evaluated (to run steps in order, use `do { }`)")
        define(fresh("u"), x.pos, lower(al, x))
      case Item.INsAlias(_, _, _, _) => ()
      case Item.IImpl(_, ip, _, _) => syntaxErr(ip, "E0353", "per-type implementations can only be written directly inside a namespace")
      case Item.IType(d) => syntaxErr(d.pos, "E0354", "type definitions can only be written directly inside a namespace (not inside `{ }`)")
      case Item.IEffect(d) => syntaxErr(d.pos, "E0383", "effect declarations can only be written directly inside a namespace (not inside `{ }`)")
      case Item.IAlias(_, ap, _, _, _) => syntaxErr(ap, "E0354", "type definitions can only be written directly inside a namespace (not inside `{ }`)")
      case Item.INs(_, np, _) => syntaxErr(np, "E0355", "a namespace can only be bound directly inside a file or a namespace (not inside `{ }` or `do { }`)")
      case Item.IProject(_, pp) => syntaxErr(pp, "E0356", "`project { }` can only be written directly inside a file")
    }
    anns.foreach { case (n, (np, _)) => if !seen(n) then syntaxErr(np, "E0357", s"the type annotation of `$n` has no definition") }
    val entries = defs.toList.map((n, np, rhs) => (n, np, anns.get(n).map(_._2), rhs))
    val body = lower(al, last)
    if entries.isEmpty then body else LetRec(entries, body, p)

  /** do: `x <- e, rest` is `then (\x. rest) e` */
  def lowerDo(al: Aliases, stmts: List[Stmt], p: Pos): E =
    val anns = mutable.HashMap[String, E]()
    def annotate(x: String, xp: Pos, e: E): E = anns.remove(x) match
      case Some(ty) => App(Lam(List(ty), pct(1, xp), xp), List(e), xp)
      case None => e
    def go(l: List[Stmt]): E = l match
      case Nil => syntaxErr(p, "E0358", "`do { }` is empty")
      case List(Stmt.SExpr(e)) =>
        anns.keys.headOption.foreach(x => syntaxErr(p, "E0357", s"the type annotation of `$x` has no definition"))
        lower(al, e)
      case List(s) =>
        val sp = s match
          case Stmt.SBind(_, sp, _) => sp
          case Stmt.SLet(_, sp, _) => sp
          case Stmt.SDestr(_, _, sp) => sp
          case Stmt.SAnn(_, sp, _) => sp
          case Stmt.SExpr(e) => e.pos
        syntaxErr(sp, "E0359", "the last item of `do { }` must be an expression, not a binding")
      case Stmt.SAnn(x, xp, ty) :: rest =>
        if anns.contains(x) then syntaxErr(xp, "E0350", s"`$x` has two type annotations")
        anns(x) = lowerTy(al, Nil, ty)
        go(rest)
      case Stmt.SBind(x, xp, e) :: rest =>
        val ty = anns.remove(x)
        val k = Lam(List(ty.getOrElse(Var("_", xp))), if x == "_" then go(rest) else Bind(x, pct(1, xp), go(rest), xp), xp)
        App(prelude("then", xp), List(k, App(Var("#dobind", xp), List(lower(al, e)), xp)), xp)
      case Stmt.SLet(x, xp, e) :: rest =>
        val tmp = fresh("t")
        val ex = annotate(x, xp, lower(al, e))
        Bind(tmp, ex, Bind(x, Var(tmp, xp), go(rest), xp), xp)
      case Stmt.SDestr(pat, e, dp) :: rest =>
        val tmp = fresh("t")
        Bind(tmp, lower(al, e), Destr(lowerPat(al, pat), Var(tmp, dp), go(rest), dp), dp)
      case Stmt.SExpr(e) :: rest =>
        val ep = e.pos
        App(prelude("then", ep), List(Lam(List(Var("_", ep)), go(rest), ep), lower(al, e)), ep)
    go(stmts)

  // ---- type definitions ----
  private def sameAst(a: E, b: E): Boolean = (a, b) match
    case (Var(x, _), Var(y, _)) => x == y
    case (App(f, xs, _), App(g, ys, _)) => sameAst(f, g) && xs.length == ys.length && xs.zip(ys).forall(sameAst.tupled)
    case _ => false

  /** derived implementations (`derive` lines): name, right side */
  private def deriveImpls(info: SumInfo, selfTy: E, name: String, np: Pos, p: Pos): List[(String, E)] =
    def v(n: String) = prelude(n, p)
    def str(x: String) = Str(x, p)
    def app(f: E, args: List[E]) = App(f, args, p)
    def concat(a: E, b: E) = app(v("#Text.concat"), List(a, b))
    def hasFn(e: E): Boolean = e match
      case Var("->", _) => true
      case App(f, args, _) => hasFn(f) || args.exists(hasFn)
      case _ => false
    val ctors = info.ctors
    def short(c: String) = Syntax.lastSegment(c)
    if ctors.exists(_._2.exists(hasFn)) then
      syntaxErr(np, "E0342", s"the type `${info.full}` has a field of function type, so `$name` cannot be derived for it")
    def twoArms(perPair: (Int, Int, Int, List[(E, E)]) => E): E =
      def arm(i: Int, c: (String, List[E], Option[List[String]])): E =
        val n = c._2.length
        def xf(j: Int) = Var("#x" + j, p)
        val yArms = ctors.zipWithIndex.map { case ((_, gs, _), j) => val k = gs.length; perPair(i, j, k, (1 to k).toList.map(q => (xf(q), pct(q, p)))) }
        val compareY = app(Var("#y", p), yArms)
        if n == 0 then compareY
        else Lam(holes(n, p), (1 to n).foldRight(compareY)((j, acc) => Bind("#x" + j, pct(j, p), acc, p)), p)
      Lam(List(selfTy, selfTy), Bind("#xv", pct(1, p), Bind("#y", pct(2, p), app(Var("#xv", p), ctors.zipWithIndex.map((c, i) => arm(i, c))), p), p), p)
    def const(k: Int, c: E) = if k == 0 then c else Lam(holes(k, p), c, p)
    name match
      case "inspect" =>
        def field(j: Int) = app(v("#inspect-field"), List(app(v("inspect"), List(pct(j + 1, p)))))
        def arm(c0: String, fs: List[E], names: Option[List[String]]): E =
          val n = fs.length
          // the prelude's constructors by their short names, except those of a type in a prelude namespace (Json.Null)
          val c = if info.path.isEmpty && !c0.contains('.') then short(c0) else c0
          if n == 0 then str(c)
          else names match
            // constructors with named fields: #record(C (f value) ...); those of the prelude keep the positional
            // form (N138)
            case Some(ns) if info.path.isDefined =>
              val parts = ns.zipWithIndex.map((f, j) => concat(str(" (" + f + " "), concat(app(v("inspect"), List(pct(j + 1, p))), str(")"))))
              Lam(holes(n, p), concat(parts.foldLeft(str("#record(" + c))(concat), str(")")), p)
            case _ => Lam(holes(n, p), (0 until n).map(field).foldLeft(str(c))((acc, x) => concat(acc, concat(str(" "), x))), p)
        List(("inspect", Lam(List(selfTy), app(pct(1, p), ctors.map(arm.tupled)), p)))
      case "=" =>
        val d = twoArms { (i, j, k, fields) =>
          if j != i then const(k, v("False"))
          else if k == 0 then v("True")
          else
            def conj(l: List[E]): E = l match
              case List(e) => e
              case e :: rest => app(v("and"), List(e, conj(rest)))
              case Nil => v("True")
            Lam(holes(k, p), conj(fields.map((x, y) => app(v("="), List(x, y)))), p)
        }
        List(("=", d))
      case "<" =>
        def gen(fname: String, lt: E, gt: E, eq: E, chain: String) = twoArms { (i, j, k, fields) =>
          if j < i then const(k, gt)
          else if j > i then const(k, lt)
          else if k == 0 then eq
          else Lam(holes(k, p), fields.foldRight(eq)((xy, acc) => app(v(chain), List(app(v(fname), List(xy._1, xy._2)), acc))), p)
        }
        def some(x: E) = app(v("Some"), List(x))
        val cdef = gen("compare", v("Lt"), v("Gt"), v("Eq"), "#c-then")
        derivedCompareDefs += cdef
        List(("partial-compare", gen("partial-compare", some(v("Lt")), some(v("Gt")), some(v("Eq")), "#pc-then")),
          ("compare", cdef))
      case "display" => List(("display", Lam(List(selfTy), app(v("inspect"), List(pct(1, p))), p)))
      case "json" =>
        // A74-4: to-json and of-json. Named fields are an object, positional ones an array; a type whose
        // constructors have no fields is a string ("Red"); with two or more constructors, one with fields is
        // {"C": payload}. The helpers are #json-... of the prelude.
        def list(xs: List[E]): E = xs.foldRight(v("Nil"))((x, acc) => app(v("Cons"), List(x, acc)))
        def pair(a: E, b: E) = app(v("Pair"), List(a, b))
        def lam1(n: String, body: E) = Lam(List(Var("_", p)), Bind(n, pct(1, p), body, p), p)
        def jthen(r: E, n: String, k: E) = app(v("#json-then"), List(r, lam1(n, k)))
        def ok(x: E) = app(v("Ok"), List(x))
        def num(k: Int) = E.Num(NumV.NNum(rana.eval.Num.small(k)), p)
        def ctorRef(c0: String) = refName(info.path, short(c0), p)
        val single = ctors.length == 1
        val enumOnly = ctors.forall(_._2.isEmpty)
        def fieldVar(j: Int) = Var("#f" + j, p)
        def payloadTo(n: Int, names: Option[List[String]]): E = names match
          case Some(ns) => app(v("#json-obj"), List(list(ns.zipWithIndex.map((f, j) => pair(str(f), app(v("to-json"), List(fieldVar(j))))))))
          case None => app(v("#json-arr"), List(list((0 until n).toList.map(j => app(v("to-json"), List(fieldVar(j)))))))
        def toArm(c0: String, fs: List[E], names: Option[List[String]]): E =
          val n = fs.length
          if n == 0 then app(v("#json-str"), List(str(short(c0))))
          else
            val body =
              if single then payloadTo(n, names)
              else app(v("#json-obj"), List(list(List(pair(str(short(c0)), payloadTo(n, names))))))
            Lam(holes(n, p), (0 until n).foldRight(body)((j, acc) => Bind("#f" + j, pct(j + 1, p), acc, p)), p)
        val toDef = Lam(List(selfTy), app(pct(1, p), ctors.map(toArm.tupled)), p)
        def build(c0: String, n: Int): E = if n == 0 then ctorRef(c0) else app(ctorRef(c0), (0 until n).toList.map(j => Var("#g" + j, p)))
        def decodeFields(src: E, c0: String, n: Int, names: Option[List[String]]): E = names match
          case Some(ns) =>
            jthen(app(v("#json-object"), List(src)), "#m",
              ns.zipWithIndex.foldRight(ok(build(c0, n))) { case ((f, j), acc) => jthen(app(v("#json-key"), List(str(f), Var("#m", p))), "#g" + j, acc) })
          case None =>
            jthen(app(v("#json-array"), List(num(n), src)), "#l",
              (0 until n).foldRight(ok(build(c0, n)))((j, acc) => jthen(app(v("#json-item"), List(num(j), Var("#l", p))), "#g" + j, acc)))
        val names = list(ctors.map(c => str(short(c._1))))
        def eqS(x: E, c0: String) = app(v("="), List(x, str(short(c0))))
        def iff(c: E, a: E, b: E) = app(v("#json-if"), List(c, a, b))
        val ofBody =
          if enumOnly then
            jthen(app(v("#json-string"), List(Var("#j", p))), "#s",
              ctors.foldRight(app(v("#json-unknown"), List(Var("#s", p), names)))((c, acc) => iff(eqS(Var("#s", p), c._1), ok(ctorRef(c._1)), acc)))
          else if single then
            val (c0, fs, ns) = ctors.head
            decodeFields(Var("#j", p), c0, fs.length, ns)
          else
            val tag = app(v("Pair.first"), List(Var("#v", p)))
            jthen(app(v("#json-variant"), List(Var("#j", p))), "#v",
              ctors.foldRight(app(v("#json-unknown"), List(tag, names))) { case ((c0, fs, ns), acc) =>
                val arm =
                  if fs.isEmpty then app(v("#json-none"), List(Var("#v", p), ok(ctorRef(c0))))
                  else app(v("#json-at"), List(str(short(c0)),
                    jthen(app(v("#json-payload"), List(Var("#v", p))), "#p", decodeFields(Var("#p", p), c0, fs.length, ns))))
                iff(eqS(tag, c0), arm, acc)
              })
        List(("to-json", toDef), ("of-json", lam1("#j", ofBody)))
      case other => syntaxErr(np, "E0343", s"`derive` can only create `=`, `inspect`, `display`, `<` and `json` (not `$other`)")

  /** expand a type definition: the items for the namespace and the accessor items for the namespace of the type's name */
  def expandType(al: Aliases, path: Option[List[String]], d: TDef): (List[XItem], List[XItem]) =
    val p = d.pos
    val params = d.params.map(_._1)
    val seen = mutable.HashSet[String]()
    d.ctors.foreach { c =>
      if seen(c.name) then syntaxErr(c.pos, "E0340", s"duplicate constructor name `${c.name}`")
      seen += c.name
    }
    val pseen = mutable.HashSet[String]()
    d.params.foreach { (v, vp) =>
      if pseen(v) then syntaxErr(vp, "E0360", s"the type parameter `$v` appears twice")
      pseen += v
    }
    val ctors = d.ctors.map { c =>
      val named = c.fields.forall(_.isInstanceOf[Field.FNamed])
      val anyNamed = c.fields.exists(_.isInstanceOf[Field.FNamed])
      if anyNamed && !named then syntaxErr(c.pos, "E0335", s"named and unnamed fields cannot be mixed in the constructor `${c.name}`")
      val fseen = mutable.HashSet[String]()
      val fs = c.fields.map {
        case Field.FPos(t) => lowerTy(al, params, t)
        case Field.FNamed(_, _, t) => lowerTy(al, params, t)
      }
      val names =
        if anyNamed then Some(c.fields.map {
          case Field.FNamed(f, fp, _) =>
            if fseen(f) then syntaxErr(fp, "E0334", s"duplicate field name `$f`")
            fseen += f
            f
          case _ => ""
        })
        else None
      (c.name, c.pos, fs, names, c.strict)
    }
    val nparams = params.length
    val key = fullName(path, d.name)
    val info = SumInfo(key, path, nparams, ctors.map(c => (fullName(path, c._1), c._3, c._4)), ctors.map(_._5))
    sumTable(key) = info
    // 1. the core type
    def fieldsOf(c: (String, Pos, List[E], Option[List[String]], List[Boolean])) =
      if c._3.isEmpty then Var("Fields", c._2) else App(Var("Fields", c._2), c._3, c._2)
    val sum = App(Var("Sum", p), ctors.map(fieldsOf), p)
    val rhs = if nparams == 0 then sum else Lam(d.params.map((_, vp) => Var("Type", vp)), sum, p)
    // 2. constructors: annotation and definition. %k becomes a type variable
    def subst(e: E): E = e match
      case Var(n, vp) if n.length > 1 && n(0) == '%' && n.substring(1).forall(_.isDigit) && n.length < 8 && {
        val k = n.substring(1).toInt; k >= 1 && k <= nparams } => Var(tvar(n.substring(1).toInt), vp)
      case App(f, args, ap) => App(subst(f), args.map(subst), ap)
      case e => e
    def selfTy(cp: Pos): E =
      val t = refName(path, d.name, cp)
      if nparams == 0 then t else App(t, (1 to nparams).toList.map(k => Var(tvar(k), cp)), cp)
    val m = ctors.length
    val ctorItems = ctors.zipWithIndex.flatMap { case ((c, cp, fs, _, strict), i) =>
      val n = fs.length
      val ann = fs.foldRight(selfTy(cp))((f, acc) => App(Var("->", cp), List(subst(f), acc), cp))
      def fname(j: Int) = "#f" + j
      val arm = pct(i + 1, cp)
      val arms0 = Lam(holes(m, cp), if n == 0 then arm else App(arm, (1 to n).toList.map(j => Var(fname(j), cp)), cp), cp)
      val arms = strict.zipWithIndex.foldRight(arms0) { case ((b, j), acc) =>
        if b then App(Var("#strict", cp), List(Var(fname(j + 1), cp), acc), cp) else acc
      }
      val df =
        if n == 0 then arms
        else Lam(holes(n, cp), (1 to n).foldRight(arms)((j, acc) => Bind(fname(j), pct(j, cp), acc, cp)), cp)
      generated += df
      List(XAnn(c, ann, cp, Nil), XDef(c, df, cp))
    }
    // 3. accessors: only for fields every constructor has with the same type
    val allNamed = ctors.flatMap(c => c._4.map(ns => ns.zip(c._3)))
    // in the order the fields first appear, so that rana check lists the accessors in the order of their declarations
    val fieldNames = ctors.flatMap(_._4.getOrElse(Nil)).distinct
    def common(f: String): Boolean =
      allNamed.length == m && (allNamed.head.find(_._1 == f) match
        case Some((_, t0)) => allNamed.forall(fl => fl.find(_._1 == f).exists(x => sameAst(x._2, t0)))
        case None => false)
    fieldNames.foreach(f => if !common(f) then uncommonFields += fullName(path, d.name + "." + f))
    def accessor(f: String): List[XItem] =
      val t0 = allNamed.head.find(_._1 == f).get._2
      val ann = App(Var("->", p), List(selfTy(p), subst(t0)), p)
      val arms = ctors.map { (c, cp, _, names, _) =>
        val full = path match
          case None => "prelude." + c
          case Some(ps) => "root." + (ps :+ c).mkString(".")
        val pat = FPat.PCon("#" + full, cp, names.get.map(nm => FPArg.APat(if nm == f then FPat.PVar("#x", cp) else FPat.PWild(cp))))
        FArm(List(pat), None, Var("#x", cp), cp)
      }
      val df = Lam(List(Var("_", p)), Case(pct(1, p), arms, p), p)
      generated += df
      List(XAnn(f, ann, p, Nil), XDef(f, df, p))
    val accessors = fieldNames.filter(common).flatMap(accessor)
    // 4. derived implementations
    val implTy = selfTy(p)
    val impls = d.derive.flatMap((n, np) => deriveImpls(info, selfTy(p), n, np, p).map((name, df) => XImpl(name, implTy, df, np, Some(info))))
    val dep = d.dep.map((desc, dp) => XDeprecated(d.name, dp, desc)).toList
    ((XType(d.name, rhs, p) :: ctorItems) ++ impls ++ dep, accessors)

  // ---- namespaces ----
  def collectNamespaces(path: List[String], items: List[Item]): Unit = items.foreach {
    case Item.INs(n, _, sub) => userNamespaces += (path :+ n).mkString("."); collectNamespaces(path :+ n, sub)
    case Item.IType(d) => userNamespaces += (path :+ d.name).mkString(".")
    case Item.IEffect(d) => userNamespaces += (path :+ d.name).mkString(".")
    case _ => ()
  }

  /** items of a namespace (or of the prelude when path = None) */
  def lowerItems(al0: Aliases, path: Option[List[String]], items: List[Item]): List[XItem] =
    val al = aliasesOf(items) ++ al0
    val pathL = path.getOrElse(Nil)
    val anns = mutable.HashMap[String, Ty]()
    items.foreach { case Item.IAnn(n, _, ty, _, _) => anns(n) = ty; case _ => () }
    val typeNs = mutable.LinkedHashMap[String, (Pos, List[XItem])]()
    val out = mutable.ListBuffer[XItem]()
    items.foreach {
      case Item.IType(d) =>
        val (own, accs) = expandType(al, path, d)
        out ++= own
        typeNs(d.name) = (d.pos, accs)
      case Item.IEffect(d) =>
        if typeNs.contains(d.name) then syntaxErr(d.pos, "E0384", s"`${d.name}` is defined twice in the same place")
        out += XEffect(d.name, d.params.length, d.pos)
        val p = d.pos
        val label = if d.params.isEmpty then Var(d.name, p) else App(Var(d.name, p), d.params.map((v, vp) => Var(v, vp)), p)
        val seen = mutable.HashSet[String]()
        val ops = d.ops.flatMap { (op, opPos, ty) =>
          if seen(op) then syntaxErr(opPos, "E0385", s"the operation `$op` is declared twice")
          seen += op
          def split(t: Ty): (List[Ty], Ty) = t match
            case Ty.TArrow(a, b, _) => val (args, r) = split(b); (a :: args, r)
            case t => (Nil, t)
          val (args, res) = split(ty)
          val row = App(Var("#row", opPos), List(label, Var("r#", opPos)), opPos)
          val eff = App(Var("Eff", opPos), List(row, lowerTy(al, Nil, res)), opPos)
          val full = args.foldRight(eff)((a, acc) => App(Var("->", opPos), List(lowerTy(al, Nil, a), acc), opPos))
          val key = (pathL :+ d.name :+ op).mkString(".")
          opKeys(key) = args.length
          val ekey = (pathL :+ d.name).mkString(".")
          effectOps(ekey) = key :: effectOps.getOrElse(ekey, Nil)
          List(XAnn(op, full, opPos, Nil), XDef(op, Var(s"#perform:${args.length}:$key", opPos), opPos))
        }
        typeNs(d.name) = (d.pos, ops)
      case _ => ()
    }
    val nsSeen = mutable.HashSet[String]()
    items.foreach {
      case Item.IType(_) | Item.INsAlias(_, _, _, _) | Item.IEffect(_) => ()
      case Item.IAlias(n, p, params, ty, dep) =>
        val body = lowerTy(al, params.map(_._1), ty)
        out += XType(n, if params.isEmpty then body else Lam(params.map((_, vp) => Var("Type", vp)), body, p), p)
        dep.foreach((desc, dp) => out += XDeprecated(n, dp, desc))
      case Item.IValue(n, p, Expr.EExtern(file, fn, ep), dep) =>
        val ty = anns.get(n) match
          case Some(t) => lowerTy(al, Nil, t)
          case None => syntaxErr(ep, "E0361", s"`$n`: an `extern` binding needs a type annotation `$n: Type`")
        val k = externs.length
        externs += ((ty, file, fn, (pathL :+ n).mkString("."), ep))
        out += XDef(n, Var("#extern:" + k, ep), p)
        dep.foreach((desc, dp) => out += XDeprecated(n, dp, desc))
      case Item.IValue(n, p, e, dep) =>
        out += XDef(n, lower(al, e), p)
        dep.foreach((desc, dp) => out += XDeprecated(n, dp, desc))
      case Item.IAnn(n, p, ty, cons, dep) =>
        if hasHole(ty) then
          cons.headOption.foreach(w => syntaxErr(w.pos, "E0362", "a declaration with holes cannot have `where` constraints"))
          out += XDecl(n, lowerTy(al, Nil, ty), p)
        else out += XAnn(n, lowerTy(al, Nil, ty), p, cons)
        dep.foreach((desc, dp) => out += XDeprecated(n, dp, desc))
      case Item.IImpl(n, p, ty, e) =>
        out += XImpl(if n.contains('.') then applyAlias(al, n) else n, lowerTy(al, Nil, ty), lower(al, e), p, None)
      case Item.IDestr(pat, e, dp) =>
        val tmp = fresh("d")
        out += XDef(tmp, lower(al, e), dp)
        val core = lowerPat(al, pat)
        Syntax.patVars(pat).foreach((v, vp) => out += XDef(v, Destr(core, Var(tmp, dp), Var(v, vp), dp), vp))
      case Item.INs(n, p, sub) =>
        if nsSeen(n) then syntaxErr(p, "E0363", s"there are two namespaces named `$n` in the same place")
        nsSeen += n
        val subPath = pathL :+ n
        val inner = lowerItems(al, Some(subPath), sub)
        val accs = typeNs.remove(n).map(_._2).getOrElse(Nil)
        accs.foreach {
          case XAnn(a, _, _, _) =>
            inner.foreach {
              case XDef(b, _, bp) if a == b => Diag.typeErr(bp, "E0364", s"`$b` clashes with the accessor `$n.$a` made from the type definition")
              case XDecl(b, _, bp) if a == b => Diag.typeErr(bp, "E0364", s"`$b` clashes with the accessor `$n.$a` made from the type definition")
              case XAnn(b, _, bp, _) if a == b => Diag.typeErr(bp, "E0364", s"`$b` clashes with the accessor `$n.$a` made from the type definition")
              case _ => ()
            }
          case _ => ()
        }
        out += XSub(XNs(n, subPath, p, accs ++ inner))
      case Item.IExpr(e) => syntaxErr(e.pos, "E0290", "expected a binding `name: value` (an expression cannot stand alone here)")
      case Item.IProject(_, pp) => syntaxErr(pp, "E0356", "`project { }` can only be written directly inside a file")
    }
    typeNs.foreach { case (n, (p, accs)) => if accs.nonEmpty then out += XSub(XNs(n, pathL :+ n, p, accs)) }
    out.toList

  /** the prelude: a flat list of items (namespaces become dotted names) */
  def lowerPrelude(items: List[Item]): List[XItem] =
    def flatten(prefix: String, x: XItem): List[XItem] = x match
      case XSub(ns) => ns.items.flatMap(flatten(prefix + ns.name + ".", _))
      case XAnn(n, t, p, c) => List(XAnn(prefix + n, t, p, c))
      case XDef(n, e, p) => List(XDef(prefix + n, e, p))
      case XDecl(n, t, p) => List(XDecl(prefix + n, t, p))
      case XImpl(n, t, e, p, d) => List(XImpl(prefix + n, t, e, p, d))
      case x => List(x)
    // a type in a namespace of the prelude (Json: { type Json: ... }) is lowered as a type of the prelude named
    // with the namespace, as are its constructors (Json.Json, Json.Null), before the namespace
    def lift(ns: String, d: TDef): TDef =
      val own = d.name
      def ty(t: Ty): Ty = t match
        case Ty.TName(n, p) if n == own => Ty.TName(ns + "." + n, p)
        case Ty.TApp(h, as, p) => Ty.TApp(ty(h), as.map(ty), p)
        case Ty.TArrow(a, b, p) => Ty.TArrow(ty(a), ty(b), p)
        case x => x
      d.copy(name = ns + "." + own, ctors = d.ctors.map(c => c.copy(name = ns + "." + c.name, fields = c.fields.map {
        case Field.FPos(t) => Field.FPos(ty(t))
        case Field.FNamed(n, p, t) => Field.FNamed(n, p, ty(t))
      })))
    val lifted = items.flatMap {
      case Item.INs(n, p, sub) if sub.exists(_.isInstanceOf[Item.IType]) =>
        val rest = sub.filterNot(_.isInstanceOf[Item.IType])
        sub.collect { case Item.IType(d) => Item.IType(lift(n, d)) } ++ (if rest.isEmpty then Nil else List(Item.INs(n, p, rest)))
      case x => List(x)
    }
    // keep the written order: each type definition is lowered where it stands
    val chunks = mutable.ListBuffer[List[Item]]()
    val cur = mutable.ListBuffer[Item]()
    lifted.foreach {
      case t @ (Item.IType(_) | Item.IEffect(_)) =>
        if cur.nonEmpty then { chunks += cur.toList; cur.clear() }
        chunks += List(t)
      case x => cur += x
    }
    if cur.nonEmpty then chunks += cur.toList
    chunks.toList.flatMap(c => lowerItems(Nil, None, c).flatMap(flatten("", _)))

  /** user sources: namespaces */
  def lowerProgram(nss: List[(String, Pos, List[Item])]): List[XNs] =
    nss.foreach { (n, _, items) => userNamespaces += n; collectNamespaces(List(n), items) }
    nss.map((n, p, items) => XNs(n, List(n), p, lowerItems(Nil, Some(List(n)), items)))

object Desugar:
  val initialNamespaces: List[String] =
    List("Num", "Float", "Text", "Bytes", "Array", "List", "Map", "Set", "Maybe", "Result", "Math", "Io", "Path", "Random", "Regex", "Debug",
      "Test", "Run", "Pair", "Rana", "Http", "Request", "Response", "Json", "Url", "Time")
