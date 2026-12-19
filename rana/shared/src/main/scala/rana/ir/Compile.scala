package rana.ir

import rana.Diag
import rana.core.*
import rana.eval.*
import scala.collection.mutable

/** Core to intermediate code: variables become (frame, slot) references, patterns become Switch/IfLit chains. */
final class Compile(prog: Program, prims: String => Option[PrimDef]):
  /** one thunk per global, created first so that code can point at them directly */
  val globals: Map[String, Thunk] = prog.defs.map((k, _) => k -> new Thunk(null, null, null)).toMap

  private val trueTag = prog.preludeCtors("True").tag

  def run(): Map[String, Thunk] =
    prog.defs.foreach { (k, d) =>
      val t = globals(k)
      d match
        case GlobalDef.Value(body, _) => t.code = new Deferred(() => expr(body, Scope.top))
        case GlobalDef.Ctor(info) => t.value = ctorValue(info)
        case GlobalDef.EffOp(key, arity) => t.value = performValue(key, arity)
    }
    globals

  private def performValue(key: String, arity: Int): Value =
    if arity == 0 then new IoOp(key, Machine.NoArgs)
    else new PrimV(new PrimDef(key, arity, 0, (_, a) => new IoOp(key, a)), Machine.NoArgs)

  private def ctorValue(info: CtorInfo): Value =
    if info.arity == 0 then
      if info.constant == null then info.constant = new Con(info, Machine.NoArgs)
      info.constant.asInstanceOf[Value]
    else new PrimV(Prims.ctorFn(info), Machine.NoArgs)

  /** where a variable lives: frame level and slot */
  private final case class Loc(level: Int, idx: Int)
  private final case class Scope(level: Int, vars: Map[Int, Loc]):
    def frame(ids: Seq[Int]): Scope =
      Scope(level + 1, vars ++ ids.zipWithIndex.map((id, i) => id -> Loc(level + 1, i)))
    def alias(id: Int, l: Loc): Scope = copy(vars = vars.updated(id, l))
    def ref(l: Loc): Code = new Ref(level - l.level, l.idx)
  private object Scope:
    val top: Scope = Scope(0, Map.empty)

  private def expr(c: Core, sc: Scope): Code = c match
    case Core.Local(id, p) => sc.ref(sc.vars.getOrElse(id, Diag.internal(s"unbound local at $p")))
    case Core.Global(name, p) => new Glob(name, globals.getOrElse(name, Diag.internal(s"no global $name at $p")))
    case Core.Prim(name, p) =>
      val pd = prims(name).orElse(Prims.dynamic(name)).getOrElse(Diag.internal(s"no built-in $name at $p"))
      new Lit(if pd.arity == 0 then pd.fn(null, Machine.NoArgs) else new PrimV(pd, Machine.NoArgs))
    case Core.Lit(v) => new Lit(v)
    case Core.Con(info, _) => new Lit(ctorValue(info))
    case Core.App(Core.Con(info, _), args, _) if args.size == info.arity => new MkCon(info, args.map(expr(_, sc)).toArray)
    case Core.App(f, args, _) => new App(expr(f, sc), args.map(expr(_, sc)).toArray)
    case Core.Lam(params, body) => new Lam(params.size, expr(body, sc.frame(params)))
    case Core.Let(binds, body) =>
      val sc2 = sc.frame(binds.map(_._1))
      new Let(binds.map(b => expr(b._2, sc2)).toArray, expr(body, sc2))
    case Core.Case(scrut, arms, p) =>
      scrut match
        case Core.Local(id, _) => caseArms(sc.vars(id), arms, sc, p.toString)
        case _ =>
          val sc2 = sc.frame(Seq(-1))
          new Let(Array(expr(scrut, sc2)), caseArms(Loc(sc2.level, 0), arms, sc2, p.toString))
    case Core.Handle(comp, ops, pure, _) =>
      new MkHandle(expr(comp, sc), ops.map(_._1).toArray, ops.map(o => expr(o._2, sc)).toArray, ops.map(_._3).toArray,
        pure.map(p => expr(p._1, sc)).orNull, pure.exists(_._2))
    case Core.Match(scrut, arms, _) =>
      // equal arms (Opt's case of case shares an outer arm between inner arms) are translated once
      val done = mutable.ArrayBuffer[(Core, Code)]()
      val codes = arms.map { a =>
        done.collectFirst { case (b, code) if (b eq a) || b == a => code }.getOrElse { val code = expr(a, sc); done += ((a, code)); code }
      }
      new Select(expr(scrut, sc), codes.toArray)
    case Core.Hole(h) =>
      if h.target == null then Diag.internal("unresolved implementation") else expr(h.target, sc)
    case Core.Perform(key, arity) => new Lit(performValue(key, arity))

  private def tests(p: CPat): Int = p match
    case CPat.Var(_) | CPat.Wild => 0
    case CPat.Lit(_) => 1
    case CPat.Con(_, args) => 1 + args.map(tests).sum
    case CPat.View(_, q) => tests(q)

  /** The arms in order. When an arm can fail at more than one place, the remaining arms are bound once as a thunk
    * (in tail position, so the jump costs no stack) instead of being compiled at every place. */
  private def caseArms(subj: Loc, arms: List[CArm], sc: Scope, where: String): Code = arms match
    case Nil => new NoMatch(where)
    case arm :: rest =>
      val points = tests(arm.pat) + (if arm.guard.isDefined then 1 else 0)
      if points > 1 && rest.nonEmpty then
        val sc2 = sc.frame(Seq(-1))
        val restCode = caseArms(subj, rest, sc2, where)
        val failLoc = Loc(sc2.level, 0)
        new Let(Array(restCode), armCode(subj, arm, sc2, s => s.ref(failLoc)))
      else armCode(subj, arm, sc, s => caseArms(subj, rest, s, where))

  private def armCode(subj: Loc, arm: CArm, sc: Scope, fail: Scope => Code): Code =
    matchPat(subj, arm.pat, sc, fail, s =>
      arm.guard match
        case Some(g) => new Switch(expr(g, s), trueTag, 0, expr(arm.body, s), fail(s))
        case None => expr(arm.body, s))

  private def matchPat(subj: Loc, p: CPat, sc: Scope, fail: Scope => Code, ok: Scope => Code): Code = p match
    case CPat.Var(id) => ok(sc.alias(id, subj))
    case CPat.Wild => ok(sc)
    case CPat.Lit(v) => new IfLit(sc.ref(subj), v, ok(sc), fail(sc))
    case CPat.View(fn, q) =>
      val inner = sc.frame(Seq(-1))
      new Let(Array(new App(expr(fn, inner), Array(inner.ref(subj)))),
        matchPat(Loc(inner.level, 0), q, inner, fail, ok))
    case CPat.Con(info, args) =>
      if info.arity == 0 then new Switch(sc.ref(subj), info.tag, 0, ok(sc), fail(sc))
      else
        val inner = sc.frame(Seq.fill(info.arity)(-1))
        def fields(i: Int, s: Scope): Code =
          if i == args.size then ok(s)
          else matchPat(Loc(inner.level, i), args(i), s, fail, s2 => fields(i + 1, s2))
        new Switch(sc.ref(subj), info.tag, info.arity, fields(0, inner), fail(sc))
