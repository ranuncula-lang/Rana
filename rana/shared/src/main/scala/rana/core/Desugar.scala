package rana.core

import rana.Diag
import rana.syntax.*
import scala.collection.mutable

/** Surface syntax to the core language: resolves names, removes `do`, string embedding, list literals and ranges.
  * Files are given in order (the prelude first). Values written directly in a user file go to the namespace `Main`. */
final class Desugar:
  private val defs = mutable.LinkedHashMap[String, GlobalDef]()
  private val annots = mutable.HashMap[String, TypeExpr]()
  private val namespaces = mutable.HashSet[String]("")
  private var entry: Option[(String, Pos)] = None
  private var nextId = 0
  private def fresh(): Int = { nextId += 1; nextId }

  private def err(p: Pos, msg: String): Nothing = throw Diag.Error(p, "error", msg)
  private def key(ns: List[String], name: String) = (ns :+ name).mkString(".")

  /** Bodies to resolve after every file's names are known (names may be used before their definition). */
  private val pending = mutable.ArrayBuffer[() => Unit]()

  def addFile(decls: List[Decl], prelude: Boolean): Unit =
    val topNs = if prelude then Nil else List("Main")
    decls.foreach {
      case d @ (Decl.Value(_, _, _) | Decl.Annot(_, _, _) | Decl.Destructure(_, _, _)) => declare(topNs, d, prelude)
      case d => declare(Nil, d, prelude)
    }

  private def define(k: String, d: GlobalDef, p: Pos): Unit =
    if defs.contains(k) then err(p, s"`$k` is bound twice")
    defs(k) = d

  private def declare(ns: List[String], d: Decl, prelude: Boolean): Unit =
    namespaces += ns.mkString(".")
    d match
      case Decl.Value(name, rhs, p) =>
        val k = key(ns, name)
        if defs.contains(k) then err(p, s"`$k` is bound twice")
        defs(k) = null // placeholder keeps source order
        pending += (() => defs(k) = GlobalDef.Value(expr(rhs, Scope(ns, Map.empty, prelude)), annots.get(k), p))
      case Decl.Annot(name, ty, _) => annots(key(ns, name)) = ty
      case Decl.Destructure(pat, rhs, p) => err(p, "destructuring at the top of a namespace is not supported yet")
      case Decl.TypeDef(name, _, ctors, p) =>
        namespaces += key(ns, name)
        ctors.zipWithIndex.foreach { (c, i) =>
          define(key(ns, c.name), GlobalDef.Ctor(CtorInfo(c.name, key(ns, name), i, c.fields.size)), c.pos)
        }
      case Decl.EffectDef(name, _, ops, p) =>
        namespaces += key(ns, name)
        ops.foreach { (op, ty, op_p) =>
          val k = key(ns :+ name, op)
          define(k, GlobalDef.EffOp(k, ty.arity, ty), op_p)
        }
      case Decl.Namespace(name, body, _) =>
        body.foreach(declare(ns :+ name, _, prelude))
      case Decl.Project(entries, p) =>
        if entry.isDefined then err(p, "`project { }` is written twice")
        entries.foreach {
          case ("entry", List(Token(Tok.Qual(path, n), ep))) => entry = Some((key(path, n), ep))
          case ("entry", _) => err(p, "`entry` must be a fully qualified name (such as `Main.main`)")
          case ("spec" | "libs", _) => ()
          case (other, _) => err(p, s"unknown project item `$other`")
        }

  def result(): Program =
    pending.foreach(_())
    pending.clear()
    entry.foreach { (k, p) => if !defs.get(k).exists(_.isInstanceOf[GlobalDef.Value]) then err(p, s"the entry `$k` is not defined") }
    Program(defs.toVector, entry, annots.toMap)

  // ---------------- names ----------------

  private final case class Scope(ns: List[String], locals: Map[String, Int], prelude: Boolean):
    def bind(n: String, id: Int) = copy(locals = locals.updated(n, id))

  private def findGlobal(ns: List[String], path: List[String], name: String): Option[String] =
    (ns.length to 0 by -1).iterator.map(i => key(ns.take(i) ++ path, name)).find(defs.contains)

  private def global(sc: Scope, path: List[String], name: String, p: Pos): Core =
    findGlobal(sc.ns, path, name) match
      case Some(k) => defs(k) match
        case GlobalDef.Ctor(info) => Core.Con(info, p)
        case _ => Core.Global(k, p)
      case None => err(p, s"unknown name `${key(path, name)}`")

  private def ctor(sc: Scope, path: List[String], name: String, p: Pos): CtorInfo =
    findGlobal(sc.ns, path, name).map(defs) match
      case Some(GlobalDef.Ctor(info)) => info
      case _ => err(p, s"unknown constructor `${key(path, name)}`")

  private def prelude(name: String, p: Pos): Core = Core.Global(name, p)
  private def preludeCtor(name: String): CtorInfo = defs(name) match
    case GlobalDef.Ctor(info) => info
    case _ => Diag.internal(s"$name is not a constructor")

  // ---------------- expressions ----------------

  private def expr(e: Expr, sc: Scope): Core = e match
    case Expr.Var(n, p) =>
      sc.locals.get(n) match
        case Some(id) => Core.Local(id, p)
        case None => global(sc, Nil, n, p)
    case Expr.QVar(path, n, p) => global(sc, path, n, p)
    case Expr.Con(path, n, p) => Core.Con(ctor(sc, path, n, p), p)
    case Expr.PrimRef(n, p) =>
      if !sc.prelude then err(p, s"`#$n` is an internal name of the prelude")
      Core.Prim(n, p)
    case Expr.NumLit(t, p) => Core.NumLit(t, p)
    case Expr.StrLit(parts, p) =>
      val cs = parts.map {
        case Left(s) => Core.TextLit(s)
        case Right(x) => Core.App(prelude("display", p), List(expr(x, sc)), p)
      }
      cs.reduceRight((a, b) => Core.App(Core.Prim("Text.concat", p), List(a, b), p))
    case Expr.App(f, args, p) => Core.App(expr(f, sc), args.map(expr(_, sc)), p)
    case Expr.Lam(params, body, _) => lambda(params, sc, body)
    case Expr.Case(scrut, arms, p) =>
      Core.Case(expr(scrut, sc), arms.flatMap { a =>
        a.alts.map { alt =>
          val (cp, sc2) = pat(alt, sc)
          CArm(cp, a.guard.map(expr(_, sc2)), expr(a.body, sc2))
        }
      }, p)
    case Expr.Block(binds, result, p) =>
      var sc2 = sc
      val ids = binds.collect { case Decl.Value(n, _, bp) =>
        if sc2.locals.get(n).exists(id => !sc.locals.get(n).contains(id)) then err(bp, s"`$n` is bound twice in this block")
        val id = fresh(); sc2 = sc2.bind(n, id); id
      }
      binds.foreach {
        case Decl.Value(_, _, _) | Decl.Annot(_, _, _) => ()
        case d => err(d.pos, "only bindings can be written in a block")
      }
      val rhss = binds.collect { case Decl.Value(_, rhs, _) => rhs }
      Core.Let(ids.zip(rhss.map(expr(_, sc2))), expr(result, sc2))
    case Expr.Do(lines, p) => doLines(lines, sc)
    case Expr.Handle(comp, arms, pure, p) =>
      val ops = arms.map { a =>
        val k = findGlobal(sc.ns, a.effPath, a.op).filter(k => defs(k).isInstanceOf[GlobalDef.EffOp])
          .getOrElse(err(a.pos, s"unknown operation `${key(a.effPath, a.op)}`"))
        val resumeId = fresh()
        val fn = lambdaIds(a.args, sc.bind("resume", resumeId), a.body, extra = List(resumeId))
        (k, fn)
      }
      Core.Handle(expr(comp, sc), ops, pure.map((pt, body) => lambda(List(pt), sc, body)), p)
    case Expr.ListLit(items, p) =>
      val cons = preludeCtor("Cons")
      items.foldRight(Core.Con(preludeCtor("Nil"), p): Core)((x, rest) => Core.App(Core.Con(cons, p), List(expr(x, sc), rest), p))
    case Expr.Range(a, b, incl, p) =>
      Core.App(prelude(if incl then "List.range" else "List.range-until", p), List(expr(a, sc), expr(b, sc)), p)

  private def lambda(params: List[Pat], sc: Scope, body: Expr): Core = lambdaIds(params, sc, body, Nil)

  /** a lambda whose parameters are patterns; `extra` are parameters added after them (resume) */
  private def lambdaIds(params: List[Pat], sc: Scope, body: Expr, extra: List[Int]): Core =
    var sc2 = sc
    val wraps = mutable.ArrayBuffer[(Int, CPat)]()
    val ids = params.map {
      case Pat.PVar(n, _) => val id = fresh(); sc2 = sc2.bind(n, id); id
      case Pat.PWild(_) => fresh()
      case other =>
        val id = fresh()
        val (cp, s3) = pat(other, sc2)
        sc2 = s3
        wraps += ((id, cp))
        id
    }
    val b = wraps.foldRight(expr(body, sc2))((w, inner) => Core.Case(Core.Local(w._1, body.pos), List(CArm(w._2, None, inner)), body.pos))
    Core.Lam(ids ++ extra, b)

  private def doLines(lines: List[DoLine], sc: Scope): Core = lines match
    case List(DoLine.Exec(e, _)) => expr(e, sc)
    case List(l) => err(l match { case DoLine.Bind(_, _, p) => p; case DoLine.Let(_, _, p) => p; case DoLine.Exec(_, p) => p },
      "the last line of `do` must be an expression")
    case DoLine.Exec(e, p) :: rest =>
      Core.App(prelude("then", p), List(Core.Lam(List(fresh()), doLines(rest, sc)), expr(e, sc)), p)
    case DoLine.Bind(pt, e, p) :: rest =>
      val (ids, body) = pt match
        case Pat.PVar(n, _) => val id = fresh(); (id, doLines(rest, sc.bind(n, id)))
        case Pat.PWild(_) => (fresh(), doLines(rest, sc))
        case other =>
          val id = fresh()
          val (cp, sc2) = pat(other, sc)
          (id, Core.Case(Core.Local(id, p), List(CArm(cp, None, doLines(rest, sc2))), p))
      Core.App(prelude("then", p), List(Core.Lam(List(ids), body), expr(e, sc)), p)
    case DoLine.Let(n, e, p) :: rest =>
      val id = fresh()
      Core.Let(List((id, expr(e, sc))), doLines(rest, sc.bind(n, id)))
    case Nil => Diag.internal("empty do")

  // ---------------- patterns ----------------

  private def pat(p: Pat, sc: Scope): (CPat, Scope) = p match
    case Pat.PVar(n, _) => val id = fresh(); (CPat.Var(id), sc.bind(n, id))
    case Pat.PWild(_) => (CPat.Wild, sc)
    case Pat.PNum(t, _) => (CPat.NumLit(t), sc)
    case Pat.PStr(t, _) => (CPat.TextLit(t), sc)
    case Pat.PCon(path, n, args, pp) =>
      val info = ctor(sc, path, n, pp)
      if info.arity != args.size then err(pp, s"the constructor `$n` takes ${info.arity} fields but the pattern gives ${args.size}")
      var s = sc
      val cps = args.map { a => val (c, s2) = pat(a, s); s = s2; c }
      (CPat.Con(info, cps), s)
    case Pat.PList(items, rest, pp) =>
      var s = sc
      val cps = items.map { a => val (c, s2) = pat(a, s); s = s2; c }
      val tail = rest match
        case Some(r) => val (c, s2) = pat(r, s); s = s2; c
        case None => CPat.Con(preludeCtor("Nil"), Nil)
      (cps.foldRight(tail)((h, t) => CPat.Con(preludeCtor("Cons"), List(h, t))), s)
