package rana.ir

import rana.core.*
import scala.collection.mutable

/** A simplifier of core code before it is compiled, so that the dictionary passing of implementations (`<` on Num
  * takes `partial-compare @Num` and builds `Some order`) costs no more than a direct call of the built-in.
  *
  * Every step keeps the meaning under call-by-need: work is never duplicated (only functions and atoms are copied,
  * and a binding is moved into its body only when it is used once and not under a lambda), a binding that is never
  * used is dropped (it would never be evaluated), and a constructor with strict fields is never taken apart at
  * compile time (building it would evaluate them).
  *
  * - holes are replaced by the implementation the checker chose;
  * - a call of a small non-recursive global function is inlined (its binders renamed);
  * - `(\x. b) a` becomes `let x = a in b`; `(let bs in f) a` becomes `let bs in f a`;
  * - a binding to an atom (global, literal, built-in, constructor) or to another variable is substituted;
  * - a match on a known constructor becomes the arm applied to the fields. */
object Opt:
  /** the largest body (in nodes) of a global that is inlined, and the depth of inlining inside inlined code */
  private val maxSize = 40
  private val maxDepth = 4

  /** the program without simplification, except the code of the prelude when it comes simplified from a Snapshot
    * (the snapshot holds only that code) */
  def unoptimized(prog: Program): Program =
    if prog.preOptimized.isEmpty then prog
    else prog.copy(defs = prog.defs.map {
      case (k, GlobalDef.Value(b, p)) => (k, GlobalDef.Value(prog.preOptimized.getOrElse(k, b), p))
      case d => d
    })

  def run(prog: Program): Program =
    val o = new Opt(prog)
    prog.copy(defs = prog.defs.map {
      case (k, GlobalDef.Value(b, p)) =>
        (k, GlobalDef.Value(prog.preOptimized.getOrElse(k, o.optimize(k)), p))
      case d => d
    })

final class Opt(prog: Program):
  import Opt.*

  /** the code of the globals (the prelude's already simplified, when it comes from a Snapshot) */
  private val bodies: Map[String, Core] =
    prog.defs.collect { case (k, GlobalDef.Value(b, _)) => k -> prog.preOptimized.getOrElse(k, b) }.toMap

  private val ctorGlobals: Map[String, CtorInfo] =
    // (from `bodies`: with a Snapshot the prelude's code in prog.defs is only a placeholder)
    prog.defs.collect { case (k, GlobalDef.Ctor(i)) => k -> i }.toMap ++
      bodies.collect { case (k, Core.Con(i, _)) => k -> i }

  /** the constructor that code stands for, if it is one */
  private object ConOf:
    def unapply(c: Core): Option[CtorInfo] = c match
      case Core.Con(i, _) => Some(i)
      case Core.Global(k, _) => ctorGlobals.get(k)
      case _ => None

  /** fresh ids start above every id of the program (found when the first is needed) */
  private var nextId: Int = -1
  private def maxId(): Int =
    var m = 0
    def pat(p: CPat): Unit = p match
      case CPat.Var(id) => m = math.max(m, id)
      case CPat.Con(_, ps) => ps.foreach(pat)
      case CPat.View(f, q) => go(f); pat(q)
      case _ =>
    def go(c: Core): Unit = c match
      case Core.Local(id, _) => m = math.max(m, id)
      case Core.Lam(ps, b) => ps.foreach(p => m = math.max(m, p)); go(b)
      case Core.App(f, as, _) => go(f); as.foreach(go)
      case Core.Let(bs, b) => bs.foreach((i, r) => { m = math.max(m, i); go(r) }); go(b)
      case Core.Case(s, arms, _) => go(s); arms.foreach(a => { pat(a.pat); a.guard.foreach(go); go(a.body) })
      case Core.Handle(cm, ops, pu, _) => go(cm); ops.foreach(o => go(o._2)); pu.foreach(p => go(p._1))
      case Core.Match(s, arms, _) => go(s); arms.foreach(go)
      case Core.Hole(h) => if h.target != null then go(h.target)
      case _ =>
    bodies.values.foreach(go)
    m + 1
  private def fresh(): Int =
    if nextId < 0 then nextId = maxId()
    nextId += 1
    nextId
  /** the largest id made so far */
  def lastId: Int = { if nextId < 0 then nextId = maxId(); nextId }

  /** holes replaced, cached per global */
  private val stripped = mutable.HashMap[String, Core]()
  private def strippedBody(k: String): Core = stripped.getOrElseUpdate(k, strip(bodies(k)))

  /** the globals that may be inlined: small functions (or aliases of atoms) that do not mention themselves */
  private val inlinable = mutable.HashMap[String, Option[Core]]()
  private def inlineBody(k: String): Option[Core] =
    inlinable.getOrElseUpdate(k, bodies.get(k) match
      case None => None
      case Some(_) =>
        val b = strippedBody(k)
        b match
          case Core.Lam(_, _) if size(b, maxSize + 1) <= maxSize && !mentions(b, k) => Some(b)
          case Core.Global(g, _) if g != k => Some(b)
          case Core.Prim(_, _) | Core.Con(_, _) => Some(b)
          case _ => None
    )

  def optimize(k: String): Core =
    var c = strippedBody(k)
    var i = 0
    while i < 3 do { c = simp(c, Map.empty, maxDepth); i += 1 }
    c

  // ---------------- helpers ----------------

  private def strip(c: Core): Core = c match
    case Core.Hole(h) => if h.target == null then c else rename(strip(h.target), Map.empty) // a target can be shared
    case Core.Lam(ps, b) => Core.Lam(ps, strip(b))
    case Core.App(f, as, p) => Core.App(strip(f), as.map(strip), p)
    case Core.Let(bs, b) => Core.Let(bs.map((i, r) => (i, strip(r))), strip(b))
    case Core.Case(s, arms, p) => Core.Case(strip(s), arms.map(a => CArm(stripPat(a.pat), a.guard.map(strip), strip(a.body))), p)
    case Core.Handle(cm, ops, pu, p) => Core.Handle(strip(cm), ops.map((k, f, w) => (k, strip(f), w)), pu.map((f, w) => (strip(f), w)), p)
    case Core.Match(s, arms, p) => Core.Match(strip(s), arms.map(strip), p)
    case _ => c

  private def stripPat(p: CPat): CPat = p match
    case CPat.Con(i, ps) => CPat.Con(i, ps.map(stripPat))
    case CPat.View(f, q) => CPat.View(strip(f), stripPat(q))
    case _ => p

  /** the number of nodes, counting up to `limit` */
  private def size(c: Core, limit: Int): Int =
    var n = 0
    def go(c: Core): Unit =
      if n < limit then
        n += 1
        c match
          case Core.Lam(_, b) => go(b)
          case Core.App(f, as, _) => go(f); as.foreach(go)
          case Core.Let(bs, b) => bs.foreach(x => go(x._2)); go(b)
          case Core.Case(s, arms, _) => go(s); arms.foreach(a => { n += 2; a.guard.foreach(go); go(a.body) })
          case Core.Handle(cm, ops, pu, _) => go(cm); ops.foreach(o => go(o._2)); pu.foreach(p => go(p._1))
          case Core.Match(s, arms, _) => go(s); arms.foreach(go)
          case _ =>
    go(c)
    n

  private def mentions(c: Core, k: String): Boolean = c match
    case Core.Global(g, _) => g == k
    case Core.Lam(_, b) => mentions(b, k)
    case Core.App(f, as, _) => mentions(f, k) || as.exists(mentions(_, k))
    case Core.Let(bs, b) => bs.exists(x => mentions(x._2, k)) || mentions(b, k)
    case Core.Case(s, arms, _) => mentions(s, k) || arms.exists(a => patMentions(a.pat, k) || a.guard.exists(mentions(_, k)) || mentions(a.body, k))
    case Core.Handle(cm, ops, pu, _) => mentions(cm, k) || ops.exists(o => mentions(o._2, k)) || pu.exists(p => mentions(p._1, k))
    case Core.Match(s, arms, _) => mentions(s, k) || arms.exists(mentions(_, k))
    case _ => false

  private def patMentions(p: CPat, k: String): Boolean = p match
    case CPat.Con(_, ps) => ps.exists(patMentions(_, k))
    case CPat.View(f, q) => mentions(f, k) || patMentions(q, k)
    case _ => false

  /** a copy with fresh binders */
  private def rename(c: Core, m: Map[Int, Int]): Core = c match
    case Core.Local(id, p) => m.get(id).fold(c)(Core.Local(_, p))
    case Core.Lam(ps, b) =>
      val ps2 = ps.map(_ => fresh())
      Core.Lam(ps2, rename(b, m ++ ps.zip(ps2)))
    case Core.App(f, as, p) => Core.App(rename(f, m), as.map(rename(_, m)), p)
    case Core.Let(bs, b) =>
      val m2 = m ++ bs.map(x => x._1 -> fresh())
      Core.Let(bs.map((i, r) => (m2(i), rename(r, m2))), rename(b, m2))
    case Core.Case(s, arms, p) =>
      Core.Case(rename(s, m), arms.map { a =>
        var m2 = m
        def pat(q: CPat): CPat = q match
          case CPat.Var(id) => val n = fresh(); m2 = m2.updated(id, n); CPat.Var(n)
          case CPat.Con(i, ps) => CPat.Con(i, ps.map(pat))
          case CPat.View(f, q2) => val f2 = rename(f, m); CPat.View(f2, pat(q2))
          case other => other
        val p2 = pat(a.pat)
        CArm(p2, a.guard.map(rename(_, m2)), rename(a.body, m2))
      }, p)
    case Core.Handle(cm, ops, pu, p) =>
      Core.Handle(rename(cm, m), ops.map((k, f, w) => (k, rename(f, m), w)), pu.map((f, w) => (rename(f, m), w)), p)
    case Core.Match(s, arms, p) => Core.Match(rename(s, m), arms.map(rename(_, m)), p)
    case _ => c

  private def isAtom(c: Core): Boolean = c match
    case Core.Global(_, _) | Core.Lit(_) | Core.Prim(_, _) | Core.Con(_, _) | Core.Perform(_, _) => true
    case _ => false

  /** how often the variable occurs: 0, 1, or 2 for more (an occurrence under a lambda or a handler counts as 2) */
  /** whether c introduces a variable (so that a copy would repeat its id) */
  private def binds(c: Core): Boolean = c match
    case _: Core.Lam | _: Core.Let | _: Core.Case | _: Core.Handle => true
    case Core.App(f, as, _) => binds(f) || as.exists(binds)
    case Core.Match(sc, arms, _) => binds(sc) || arms.exists(binds)
    case _ => false

  private def occ(c: Core, id: Int): Int =
    var n = 0
    def go(c: Core, under: Boolean): Unit =
      if n < 2 then c match
        case Core.Local(i, _) => if i == id then n += (if under then 2 else 1)
        case Core.Lam(_, b) => go(b, true)
        case Core.App(f, as, _) => go(f, under); as.foreach(go(_, under))
        case Core.Let(bs, b) => bs.foreach(x => go(x._2, true)); go(b, under)
        case Core.Case(s, arms, _) =>
          go(s, under)
          // only one arm runs: the most occurrences in one arm (patterns with views count as under)
          val saved = n
          var most = 0
          arms.foreach { a =>
            n = 0
            patGo(a.pat)
            a.guard.foreach(go(_, under))
            go(a.body, under)
            most = math.max(most, n)
          }
          n = saved + most
        case Core.Handle(cm, ops, pu, _) => go(cm, true); ops.foreach(o => go(o._2, true)); pu.foreach(p => go(p._1, true))
        case Core.Match(s, arms, _) =>
          go(s, under)
          // one arm runs, once (an arm that is a lambda is applied to the fields once)
          val saved = n
          var most = 0
          arms.foreach { a =>
            n = 0
            a match
              case Core.Lam(_, b) => go(b, under)
              case _ => go(a, under)
            most = math.max(most, n)
          }
          n = saved + most
        case _ =>
    def patGo(p: CPat): Unit = p match
      case CPat.Con(_, ps) => ps.foreach(patGo)
      case CPat.View(f, q) => go(f, true); patGo(q)
      case _ =>
    go(c, false)
    n

  private def freeIn(c: Core, ids: Set[Int]): Boolean = ids.exists(i => occ(c, i) > 0)

  /** the places where `id` is written (0, 1, or 2 for two or more), whichever arms run: what moving a binding into
    * them copies */
  private def places(c: Core, id: Int): Int =
    var n = 0
    def go(c: Core): Unit =
      if n < 2 then c match
        case Core.Local(i, _) => if i == id then n += 1
        case Core.Lam(_, b) => go(b)
        case Core.App(f, as, _) => go(f); as.foreach(go)
        case Core.Let(bs, b) => bs.foreach(x => go(x._2)); go(b)
        case Core.Case(s, arms, _) => go(s); arms.foreach(a => { patGo(a.pat); a.guard.foreach(go); go(a.body) })
        case Core.Handle(cm, ops, pu, _) => go(cm); ops.foreach(o => go(o._2)); pu.foreach(p => go(p._1))
        case Core.Match(s, arms, _) => go(s); arms.foreach(go)
        case _ =>
    def patGo(p: CPat): Unit = p match
      case CPat.Con(_, ps) => ps.foreach(patGo)
      case CPat.View(f, q) => go(f); patGo(q)
      case _ =>
    go(c)
    math.min(n, 2)

  /** replace variables (no further simplification) */
  private def subst(c: Core, s: Map[Int, Core]): Core = if s.isEmpty then c else c match
    case Core.Local(id, _) => s.getOrElse(id, c)
    case Core.Lam(ps, b) => Core.Lam(ps, subst(b, s))
    case Core.App(f, as, p) => Core.App(subst(f, s), as.map(subst(_, s)), p)
    case Core.Let(bs, b) => Core.Let(bs.map((i, r) => (i, subst(r, s))), subst(b, s))
    case Core.Case(sc, arms, p) => Core.Case(subst(sc, s), arms.map(a => CArm(substPat(a.pat, s), a.guard.map(subst(_, s)), subst(a.body, s))), p)
    case Core.Handle(cm, ops, pu, p) => Core.Handle(subst(cm, s), ops.map((k, f, w) => (k, subst(f, s), w)), pu.map((f, w) => (subst(f, s), w)), p)
    case Core.Match(sc, arms, p) => Core.Match(subst(sc, s), arms.map(subst(_, s)), p)
    case _ => c

  private def substPat(p: CPat, s: Map[Int, Core]): CPat = p match
    case CPat.Con(i, ps) => CPat.Con(i, ps.map(substPat(_, s)))
    case CPat.View(f, q) => CPat.View(subst(f, s), substPat(q, s))
    case _ => p

  // ---------------- the simplifier ----------------

  private def simp(c: Core, s: Map[Int, Core], depth: Int): Core = c match
    case Core.Local(id, _) => s.getOrElse(id, c)
    case Core.Lam(ps, b) => Core.Lam(ps, simp(b, s, depth))
    case Core.App(f, as, p) => app(simp(f, s, depth), as.map(simp(_, s, depth)), p, depth)
    case Core.Let(bs, b) => let(bs, b, s, depth)
    case Core.Case(sc, arms, p) =>
      Core.Case(simp(sc, s, depth), arms.map(a => CArm(simpPat(a.pat, s, depth), a.guard.map(simp(_, s, depth)), simp(a.body, s, depth))), p)
    case Core.Handle(cm, ops, pu, p) =>
      Core.Handle(simp(cm, s, depth), ops.map((k, f, w) => (k, simp(f, s, depth), w)), pu.map((f, w) => (simp(f, s, depth), w)), p)
    case Core.Match(sc, arms, p) => matchOn(simp(sc, s, depth), arms.map(simp(_, s, depth)), p, depth)
    case _ => c

  private def simpPat(p: CPat, s: Map[Int, Core], depth: Int): CPat = p match
    case CPat.Con(i, ps) => CPat.Con(i, ps.map(simpPat(_, s, depth)))
    case CPat.View(f, q) => CPat.View(simp(f, s, depth), simpPat(q, s, depth))
    case _ => p

  /** an application of simplified parts */
  private def app(f: Core, as: List[Core], p: rana.Pos, depth: Int): Core =
    if as.isEmpty then f
    else f match
      case Core.App(g, as0, _) => app(g, as0 ++ as, p, depth)
      case Core.Global(k, _) if depth > 0 =>
        inlineBody(k) match
          case Some(b) => app(rename(b, Map.empty), as, p, depth - 1)
          case None => Core.App(f, as, p)
      case Core.Lam(ps, b) =>
        val n = math.min(ps.length, as.length)
        val binds = ps.take(n).zip(as.take(n))
        val inner = if n < ps.length then Core.Lam(ps.drop(n), b) else b
        val body = if n < as.length then Core.App(inner, as.drop(n), p) else inner
        // the parameters are fresh (inlined copies are renamed; parameters are unique in the program)
        simp(Core.Let(binds, body), Map.empty, depth)
      case Core.Let(bs, b) if !as.exists(freeIn(_, bs.map(_._1).toSet)) =>
        Core.Let(bs, app(b, as, p, depth))
      case _ => Core.App(f, as, p)

  private def let(bs: List[(Int, Core)], body: Core, s: Map[Int, Core], depth: Int): Core =
    val ids = bs.map(_._1).toSet
    var s2 = s
    val kept = mutable.ListBuffer[(Int, Core)]()
    bs.foreach { (i, r) =>
      val r2 = simp(r, s, depth)
      r2 match
        case Core.Local(j, _) if !ids(j) => s2 = s2.updated(i, r2)
        case _ if isAtom(r2) => s2 = s2.updated(i, r2)
        case _ => kept += ((i, r2))
    }
    // substitutions found above also apply to the other right sides
    val kept2 = kept.toList.map((i, r) => (i, subst(r, s2 -- s.keySet)))
    var b = simp(body, s2, depth)
    var rest = kept2
    // a binding used once (not under a lambda) and not by the other bindings moves into the body. Used once may
    // mean once in each of several arms of a match: it is then copied into each, so only a small one moves (a large
    // one, such as the rest of a `case` that several tests fall through to, would be copied again at every level
    // of nesting: exponential in the number of arms)
    def movable(i: Int, r: Core): Boolean =
      occ(b, i) == 1 && occ(r, i) == 0 && (places(b, i) == 1 || size(r, maxSize + 1) <= maxSize)
    var changed = true
    while changed do
      changed = false
      // (one never used, even by itself only, is dropped)
      rest.find((i, r) => !rest.exists(x => x._1 != i && occ(x._2, i) > 0) && (occ(b, i) == 0 || movable(i, r))) match
        case Some((i, r)) =>
          rest = rest.filterNot(_._1 == i)
          if occ(b, i) == 1 then b = simp(subst(b, Map(i -> r)), Map.empty, 0)
          changed = true
        case None =>
    if rest.isEmpty then b else Core.Let(rest, b)

  /** a match of simplified parts */
  private def matchOn(sc: Core, arms: List[Core], p: rana.Pos, depth: Int): Core = sc match
    case ConOf(info) if info.arity == 0 && info.tag < arms.length => arms(info.tag)
    case Core.App(ConOf(info), args, ap) if args.length == info.arity && !info.anyStrict && info.tag < arms.length =>
      app(arms(info.tag), args, ap, depth)
    case Core.Let(bs, b) if !arms.exists(freeIn(_, bs.map(_._1).toSet)) =>
      Core.Let(bs, matchOn(b, arms, p, depth))
    // a match whose arms are all constants (`<` gives True or False from an Order): the outer arms go into it
    // (an outer arm used by more than one inner arm is copied when it is small, or shared when it binds nothing:
    // Compile translates equal arms of a match once)
    case Core.Match(isc, iarms, ip) if iarms.forall { case ConOf(i) => i.arity == 0 && i.tag < arms.length; case _ => false } =>
      val tags = iarms.map { case ConOf(i) => i.tag; case _ => -1 }
      val copied = tags.groupBy(identity).forall((t, ts) =>
        ts.length == 1 || size(arms(t), maxSize + 1) <= maxSize || !binds(arms(t)))
      if copied then Core.Match(isc, tags.map(arms(_)), ip) else Core.Match(sc, arms, p)
    case _ => Core.Match(sc, arms, p)
