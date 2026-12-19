package rana.check

import scala.collection.mutable

/** Types and unification (a port of Rana's types.ml).
  *
  * Sum types are named types (TCon); only when unified with a function type are they unfolded one level into the
  * Scott-encoded form (-> arm1 arm2 ... r), r a fresh type variable per unfolding. Nodes are compared by identity where
  * the OCaml code uses `==`; a type variable is its own node (TVar), linked when bound. */
sealed abstract class Ty

final class TVar(val vid: Int, var level: Int, val hint: String) extends Ty:
  var link: Ty = null
final class TRigid(val rid: Int, val rname: String) extends Ty
final class TCon(val d: Decl, val args: List[Ty]) extends Ty
final class TFun(val a: Ty, val b: Ty) extends Ty
final class TParam(val i: Int) extends Ty                 // %n inside a type definition (0-based)
final class TApp(val f: Ty, val x: Ty) extends Ty         // a type variable applied to a type: `_m a`
object TEmpty extends Ty                                  // the empty effect row {}
final class TExt(val l: Ty, val r: Ty) extends Ty         // an effect row: one effect and the rest

object TCon:
  def unapply(t: TCon): (Decl, List[Ty]) = (t.d, t.args)
object TFun:
  def unapply(t: TFun): (Ty, Ty) = (t.a, t.b)
object TApp:
  def unapply(t: TApp): (Ty, Ty) = (t.f, t.x)
object TExt:
  def unapply(t: TExt): (Ty, Ty) = (t.l, t.r)

/** a type name: built-in, a sum type, or an effect */
final class Decl(val dname: String, val arity: Int, val isSum: Boolean, var dns: Option[List[String]] = None):
  var ctors: List[List[Ty]] = Nil
  var cnames: List[String] = Nil

enum TDef:
  case D(d: Decl)
  case Alias(n: Int, body: Ty)

final class UnifyFail extends Exception(null, null, false, false)

object Types:
  val generic: Int = Int.MaxValue

  private[rana] var counter = 0
  def freshVar(level: Int, hint: String = null): TVar = { counter += 1; new TVar(counter, level, hint) }
  def newRigid(name: String): TRigid = { counter += 1; new TRigid(counter, name) }

  // ---- the trail of changes that rollback undoes ----
  private val trail = mutable.ArrayBuffer[() => Unit]()
  def pushUndo(f: () => Unit): Unit = trail += f
  def mark(): Int = trail.length
  def rollback(m: Int): Unit =
    while trail.length > m do
      val f = trail.remove(trail.length - 1)
      f()
  def clearTrail(): Unit = trail.clear()

  def prune(t: Ty): Ty = t match
    case v: TVar if v.link != null =>
      val t1 = v.link
      val r = prune(t1)
      t1 match
        case v1: TVar if v1.link != null && (r ne t1) =>
          val old = v.link
          pushUndo(() => v.link = old)
          v.link = r
        case _ => ()
      r
    case a: TApp =>
      prune(a.f) match
        case c: TCon => new TCon(c.d, c.args :+ a.x)
        case f1 => if f1 eq a.f then t else new TApp(f1, a.x)
    case _ => t

  def funChain(ps: List[Ty], r: Ty): Ty = ps.foldRight(r)((p, acc) => new TFun(p, acc))

  def substParams(t: Ty, args: List[Ty]): Ty = prune(t) match
    case p: TParam => args(p.i)
    case TCon(d, a) => new TCon(d, a.map(substParams(_, args)))
    case TFun(a, b) => new TFun(substParams(a, args), substParams(b, args))
    case TApp(f, x) => new TApp(substParams(f, args), substParams(x, args))
    case TExt(l, r) => new TExt(substParams(l, args), substParams(r, args))
    case t => t

  def unfold(d: Decl, args: List[Ty], level: Int): Ty =
    val r = freshVar(level, "r")
    val arms = d.ctors.map(fields => funChain(fields.map(substParams(_, args)), r))
    funChain(arms, r)

  def composite(t: Ty): Boolean = t match
    case _: TFun | _: TApp | _: TExt => true
    case c: TCon => c.args.nonEmpty
    case _ => false

  final class IdSet[A <: AnyRef]:
    private val m = new java.util.IdentityHashMap[A, java.lang.Boolean]()
    def contains(a: A): Boolean = m.containsKey(a)
    def add(a: A): Unit = m.put(a, java.lang.Boolean.TRUE)

  final class PairSet:
    private val m = new java.util.IdentityHashMap[Ty, IdSet[Ty]]()
    def contains(a: Ty, b: Ty): Boolean = { val s = m.get(a); s != null && s.contains(b) }
    def add(a: Ty, b: Ty): Unit =
      var s = m.get(a)
      if s == null then { s = new IdSet[Ty]; m.put(a, s) }
      s.add(b)

  private def occursAdjust(v: TVar, t0: Ty): Unit =
    val seen = new IdSet[Ty]
    def go(t1: Ty): Unit = prune(t1) match
      case u: TVar =>
        if u eq v then throw new UnifyFail
        if u.level > v.level then
          val old = u.level
          pushUndo(() => u.level = old)
          u.level = v.level
      case t if composite(t) && seen.contains(t) => ()
      case t =>
        if composite(t) then seen.add(t)
        t match
          case TFun(a, b) => go(a); go(b)
          case TApp(a, b) => go(a); go(b)
          case TExt(a, b) => go(a); go(b)
          case TCon(_, args) => args.foreach(go)
          case _ => ()
    go(t0)

  def bind(v: TVar, t: Ty): Unit =
    occursAdjust(v, t)
    pushUndo(() => v.link = null)
    v.link = t

  private var unifySeen: PairSet = null

  def unify(a: Ty, b: Ty): Unit =
    if unifySeen != null then unifyIn(a, b)
    else
      unifySeen = new PairSet
      try unifyIn(a, b) finally unifySeen = null

  private def unifyIn(a0: Ty, b0: Ty): Unit =
    val a = prune(a0)
    val b = prune(b0)
    val seen = unifySeen
    if composite(a) && composite(b) && seen.contains(a, b) then ()
    else
      if composite(a) && composite(b) then seen.add(a, b)
      (a, b) match
        case (x: TVar, y: TVar) if x eq y => ()
        case (x: TVar, _) => bind(x, b)
        case (_, y: TVar) => bind(y, a)
        case (TFun(a1, b1), TFun(a2, b2)) => unify(a1, a2); unify(b1, b2)
        case (TCon(d1, x), TCon(d2, y)) =>
          if (d1 ne d2) || x.length != y.length then throw new UnifyFail
          x.lazyZip(y).foreach(unify)
        case (r1: TRigid, r2: TRigid) if r1 eq r2 => ()
        case (TApp(f1, x1), TApp(f2, x2)) => unify(f1, f2); unify(x1, x2)
        case (TApp(f, x), TCon(d, args)) => unifyAppCon(f, x, d, args)
        case (TCon(d, args), TApp(f, x)) => unifyAppCon(f, x, d, args)
        case (TEmpty, TEmpty) => ()
        case (TExt(l, r), other) => unifyExt(l, r, other)
        case (other, TExt(l, r)) => unifyExt(l, r, other)
        case _ => throw new UnifyFail

  private def unifyAppCon(f: Ty, x: Ty, d: Decl, args: List[Ty]): Unit =
    if args.isEmpty then throw new UnifyFail
    unify(f, new TCon(d, args.init))
    unify(x, args.last)

  // rows: the order of effects does not matter. Find the effect of l in the other row (extending its tail if needed)
  private def unifyExt(l: Ty, r: Ty, other: Ty): Unit =
    val d = prune(l) match
      case c: TCon => c.d
      case _ => throw new UnifyFail
    val tail = rowTail(r)
    val (l2, rest2) = rewrite(d, other)
    tail match
      case v: TVar if v.link != null => throw new UnifyFail
      case _ => ()
    unify(l, l2)
    unify(r, rest2)

  private def rewrite(d: Decl, row: Ty): (Ty, Ty) = prune(row) match
    case TExt(l, rest) =>
      prune(l) match
        case c: TCon if c.d eq d => (l, rest)
        case _ =>
          val (lf, rest1) = rewrite(d, rest)
          (lf, new TExt(l, rest1))
    case v: TVar =>
      val lf = new TCon(d, List.fill(d.arity)(freshVar(v.level)))
      val beta = freshVar(v.level, "r")
      bind(v, new TExt(lf, beta))
      (lf, beta)
    case _ => throw new UnifyFail

  def rowTail(r: Ty): Ty = prune(r) match
    case TExt(_, rest) => rowTail(rest)
    case t => t

  def rowItems(r: Ty): (List[Ty], Ty) = prune(r) match
    case TExt(l, rest) =>
      val (ls, t) = rowItems(rest)
      (l :: ls, t)
    case t => (Nil, t)

  /** Place a value (actual) at a position of type expected. A function-typed value cannot be placed at a sum-type
    * position; a sum-type value at a function-type position is checked by unfolding. Reversed at argument positions. */
  def unifyFlow(expected: Ty, actual: Ty): Unit = (prune(expected), prune(actual)) match
    case (c: TCon, _: TFun) if c.d.isSum => throw new UnifyFail
    case (TFun(a1, b1), TFun(a2, b2)) => unifyFlow(a2, a1); unifyFlow(b1, b2)
    case (TCon(d1, x), TCon(d2, y)) if (d1 eq d2) && x.length == y.length => x.lazyZip(y).foreach(unifyFlow)
    case (e, a) => unify(e, a)

  /** Match an annotation (expected) against the type of a definition (actual): at positions checked against a sum
    * type, the return type r of the unfolded sum type becomes a rigid type variable. */
  def unifyCheck(expected: Ty, actual: Ty): Unit = (prune(expected), prune(actual)) match
    case (TFun(a1, b1), TFun(a2, b2)) => unifyFlow(a2, a1); unifyCheck(b1, b2)
    case (TCon(d, args), a: TFun) if d.isSum =>
      val r = newRigid("r")
      val arms = d.ctors.map(fields => funChain(fields.map(substParams(_, args)), r))
      unifyCheck(funChain(arms, r), a)
    case (TCon(d1, x), TCon(d2, y)) if (d1 eq d2) && x.length == y.length => x.lazyZip(y).foreach(unifyCheck)
    case (e, a) => unify(e, a)

  // ---- traversal ----
  def freeVars(t0: Ty): List[TVar] =
    val acc = mutable.ListBuffer[TVar]()
    val vs = new IdSet[TVar]
    val seen = new IdSet[Ty]
    def go(t1: Ty): Unit = prune(t1) match
      case v: TVar => if !vs.contains(v) then { vs.add(v); acc += v }
      case t if composite(t) && seen.contains(t) => ()
      case t =>
        if composite(t) then seen.add(t)
        t match
          case TFun(a, b) => go(a); go(b)
          case TApp(a, b) => go(a); go(b)
          case TExt(a, b) => go(a); go(b)
          case TCon(_, args) => args.foreach(go)
          case _ => ()
    go(t0)
    acc.toList

  def rigids(t0: Ty): List[TRigid] =
    var acc = List.empty[TRigid]
    val seen = new IdSet[Ty]
    def go(t1: Ty): Unit = prune(t1) match
      case r: TRigid => if !acc.exists(_ eq r) then acc = r :: acc
      case t if composite(t) && seen.contains(t) => ()
      case t =>
        if composite(t) then seen.add(t)
        t match
          case TFun(a, b) => go(a); go(b)
          case TApp(a, b) => go(a); go(b)
          case TExt(a, b) => go(a); go(b)
          case TCon(_, args) => args.foreach(go)
          case _ => ()
    go(t0)
    acc

  /** replace where f gives a type; copies the structure (shared nodes once) */
  def copyType(t0: Ty)(f: Ty => Ty): Ty =
    val memo = new java.util.IdentityHashMap[Ty, Ty]()
    def go(t1: Ty): Ty =
      val t = prune(t1)
      val r = f(t)
      if r != null then r
      else if composite(t) then
        val m = memo.get(t)
        if m != null then m
        else
          val n = node(t)
          memo.put(t, n)
          n
      else t
    def node(t: Ty): Ty = t match
      case TFun(a, b) => new TFun(go(a), go(b))
      case TCon(d, args) => new TCon(d, args.map(go))
      case TApp(a, b) =>
        go(a) match
          case c: TCon => new TCon(c.d, c.args :+ go(b))
          case a1 => new TApp(a1, go(b))
      case TExt(a, b) => new TExt(go(a), go(b))
      case t => t
    go(t0)

  def generalize(t: Ty, level: Int): Unit = freeVars(t).foreach(v => if v.level > level then v.level = generic)

  /** equal up to renaming of type variables */
  def alphaEq(a0: Ty, b0: Ty): Boolean =
    val m = mutable.ListBuffer[(TVar, TVar)]()
    val seen = new PairSet
    def go(a1: Ty, b1: Ty): Boolean =
      val a = prune(a1)
      val b = prune(b1)
      if composite(a) && composite(b) && seen.contains(a, b) then true
      else
        if composite(a) && composite(b) then seen.add(a, b)
        (a, b) match
          case (x: TVar, y: TVar) =>
            m.find(_._1 eq x) match
              case Some((_, y1)) => y1 eq y
              case None => if m.exists(_._2 eq y) then false else { m += ((x, y)); true }
          case (TFun(a1, b1), TFun(a2, b2)) => go(a1, a2) && go(b1, b2)
          case (TApp(a1, b1), TApp(a2, b2)) => go(a1, a2) && go(b1, b2)
          case (TExt(a1, b1), TExt(a2, b2)) => go(a1, a2) && go(b1, b2)
          case (TCon(d1, x), TCon(d2, y)) => (d1 eq d2) && x.length == y.length && x.lazyZip(y).forall(go)
          case (r1: TRigid, r2: TRigid) => r1 eq r2
          case (TEmpty, TEmpty) => true
          case _ => false
    go(a0, b0)

  def sameType(a0: Ty, b0: Ty): Boolean =
    val seen = new PairSet
    def go(a1: Ty, b1: Ty): Boolean =
      val a = prune(a1)
      val b = prune(b1)
      (a eq b) || (composite(a) && composite(b) && seen.contains(a, b)) || {
        if composite(a) && composite(b) then seen.add(a, b)
        (a, b) match
          case (x: TVar, y: TVar) => x eq y
          case (TFun(a1, b1), TFun(a2, b2)) => go(a1, a2) && go(b1, b2)
          case (TApp(a1, b1), TApp(a2, b2)) => go(a1, a2) && go(b1, b2)
          case (TExt(a1, b1), TExt(a2, b2)) => go(a1, a2) && go(b1, b2)
          case (TCon(d1, x), TCon(d2, y)) => (d1 eq d2) && x.length == y.length && x.lazyZip(y).forall(go)
          case (r1: TRigid, r2: TRigid) => r1 eq r2
          case (TEmpty, TEmpty) => true
          case _ => false
      }
    go(a0, b0)

  /** a canonical fingerprint of types (equal up to the naming of variables iff the fingerprints are equal), linear
    * in the size of the type as a graph (C4): variables are numbered by first appearance, nodes are interned, and the
    * definitions of new nodes are appended to buf */
  final class SigState:
    val sv = mutable.HashMap[Int, Int]()
    val sn = mutable.HashMap[String, Int]()
    val smemo = new java.util.IdentityHashMap[Ty, Integer]()
    val sbuf = new StringBuilder

  def typeSig(st: SigState, t0: Ty): Int =
    def intern(key: String): Int = st.sn.get(key) match
      case Some(i) => i
      case None =>
        val i = st.sn.size
        st.sn(key) = i
        st.sbuf.append(i).append('=').append(key).append(';')
        i
    def go(t1: Ty): Int =
      val t = prune(t1)
      t match
        case v: TVar => intern("v" + st.sv.getOrElseUpdate(v.vid, st.sv.size))
        case _ if composite(t) && st.smemo.containsKey(t) => st.smemo.get(t)
        case _ =>
          def ids(l: List[Ty]) = l.map(go).mkString(",")
          val key = t match
            case r: TRigid => s"r${r.rname}#${r.rid}"
            case TCon(d, args) => s"c${d.dname}(${ids(args)})"
            case TFun(a, b) => s"f(${ids(List(a, b))})"
            case TApp(a, b) => s"a(${ids(List(a, b))})"
            case TExt(a, b) => s"x(${ids(List(a, b))})"
            case p: TParam => s"p${p.i}"
            case _ => "e"
          val i = intern(key)
          if composite(t) then st.smemo.put(t, i)
          i
    go(t0)

  // ---- printing (in Ranuncula syntax) ----
  def letter(k: Int): String = ('a' + k % 26).toChar.toString + (if k >= 26 then (k / 26).toString else "")

  private val showBudget = 400

  final class Names:
    val m = mutable.HashMap[Int, String]()

  def show(t0: Ty, names: Names = new Names): String =
    var budget = showBudget
    def nameOf(v: TVar): String = names.m.get(v.vid) match
      case Some(s) => s
      case None =>
        val used = names.m.values.toSet
        def ok(h: String) = h.nonEmpty && ((h(0) >= 'a' && h(0) <= 'z') || h(0) == '_') && !used(h)
        val hint = if v.hint == null then null else v.hint.replace("#", "")
        val cand =
          if hint != null && ok(hint) then hint
          else
            var k = 0
            while used(letter(k)) do k += 1
            letter(k)
        names.m(v.vid) = cand
        cand
    // prec: 0 top, 1 left of `->`, 2 argument of a type application
    def go(t1: Ty, prec: Int): String =
      budget -= 1
      prune(t1) match
        case t if budget < 0 && composite(t) => "..."
        case v: TVar => nameOf(v)
        case r: TRigid => r.rname
        case p: TParam => "%" + (p.i + 1)
        case TCon(d, Nil) => d.dname
        case TCon(d, List(row, a)) if d.dname == "Eff" && d.dns.isEmpty && d.arity == 2 =>
          val r = prune(row) match
            case r @ (TEmpty | _: TExt) => go(r, 2)
            case t => "{.." + go(t, 2) + "}"
          val s = "Eff " + r + " " + go(a, 2)
          if prec >= 2 then "(" + s + ")" else s
        case TCon(d, args) =>
          val s = d.dname + " " + args.map(go(_, 2)).mkString(" ")
          if prec >= 2 then "(" + s + ")" else s
        case TApp(f, x) =>
          val s = go(f, 1) + " " + go(x, 2)
          if prec >= 2 then "(" + s + ")" else s
        case TFun(a, b) =>
          val s = go(a, 1) + " -> " + go(b, 0)
          if prec >= 1 then "(" + s + ")" else s
        case r @ (TEmpty | _: TExt) =>
          val (ls, tail) = rowItems(r)
          def key(s: String) = if s.nonEmpty && s(0) == '(' then s.substring(1) else s
          val items0 = ls.map(go(_, 2)).sortWith((x, y) => key(x) < key(y))
          val items = items0.filter(_ == "Io") ++ items0.filter(_ != "Io")
          val tl = prune(tail) match
            case TEmpty => Nil
            case t => List(".." + go(t, 2))
          val effs = items.mkString(" ")
          "{" + (tl match
            case Nil => effs
            case List(t) => if effs.isEmpty then t else effs + " " + t
            case _ => effs) + "}"
    go(t0, 0)
