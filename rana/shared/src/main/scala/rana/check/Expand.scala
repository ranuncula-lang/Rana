package rana.check

import rana.{Diag, Pos}
import rana.eval.{FloatV, Num}
import rana.front.{E, FArm, FPArg, FPat, SumInfo}
import rana.syntax.NumV
import scala.collection.mutable

/** constructor information (from type definitions; no type checking needed) */
final class CtorEntry(val full: String, val short: String, val tinfo: SumInfo, val index: Int, val arity: Int, val fields: Option[List[String]])

/** patterns of the expansion. PView matches the value computed from the scrutinee (back-mode list patterns) */
enum XPat:
  case PWild
  case PVar(n: String, p: Pos)
  case PLit(e: E)
  case PCon(c: CtorEntry, ps: List[XPat])
  case PView(view: String => E, q: XPat)

/** The sugars of the name resolution stage: case (with the missing and unreachable arms), destructuring, `#record(`
  * and `#copy(` (a port of Rana's checker.ml). A `case` becomes applications of the value to its arms. */
trait Expand:
  self: Checker =>
  import XPat.*

  val ctorTbl = mutable.HashMap[String, CtorEntry]()
  /** whether a value name is defined in a namespace (expansion does not use value types) */
  val nsNames = mutable.HashSet[(List[String], String)]()

  def buildCtorTbl(): Unit =
    ctorTbl.clear()
    ds.sumTable.values.foreach { info =>
      info.ctors.zipWithIndex.foreach { case ((c, fs, names), i) =>
        ctorTbl(c) = new CtorEntry(c, lastPart(c), info, i, fs.length, names)
      }
    }

  /** look up name as a constructor, ignoring bindings inside expressions */
  def lookupCtor(name: String, pos: Pos = null): Option[CtorEntry] =
    if hasPrefix(preludePrefix, name) then ctorTbl.get(dropPrefix(preludePrefix, name))
    else if curNs == null then ctorTbl.get(name)
    else
      lookupName((ns, n) => if nsNames((ns.npath, n)) then Some(()) else None, curNs, name, pos) match
        case Some((f, _, _)) =>
          ctorTbl.get(fullName(f.npath, lastPart(name))) match
            case Some(c) if c.tinfo.path.isDefined => Some(c)
            case _ => None
        case None =>
          if hasPrefix(rootPrefix, name) || hiddenInitial(name) then None
          else ctorTbl.get(name) match
            case Some(c) if c.tinfo.path.isEmpty => Some(c)
            case _ => None

  def ctorRef(c: CtorEntry, p: Pos): E = E.Var((if c.tinfo.path.isEmpty then preludePrefix else rootPrefix) + c.full, p)
  def typeRef(info: SumInfo, p: Pos): E =
    val t = E.Var((if info.path.isEmpty then preludePrefix else rootPrefix) + info.full, p)
    if info.nparams == 0 then t else E.App(t, List.fill(info.nparams)(E.Var("_", p)), p)

  private[rana] var freshCounter = 0
  def fresh(base: String): String = { freshCounter += 1; s"#$base$freshCounter" }

  def patText(p: XPat, top: Boolean = true): String = p match
    case PWild | _: PVar | _: PView => "_"
    case PLit(E.Num(NumV.NNum(q), _)) => Num.show(q)
    case PLit(E.Num(NumV.NFloat(f), _)) => FloatV.repr(f)
    case PLit(E.Str(s, _)) => { val sb = new java.lang.StringBuilder; rana.eval.Show.quote(s, sb); sb.toString }
    case PLit(_) => "?"
    case PCon(c, Nil) => if c.short == "Nil" && c.tinfo.path.isEmpty then "[]" else c.short
    case PCon(c, ps) =>
      val t = (c.short :: ps.map(patText(_, top = false))).mkString(" ")
      if top then t else "(" + t + ")"

  def preludeCtor(n: String): CtorEntry = ctorTbl.getOrElse(n, Diag.internal(n + " is missing"))

  private[rana] var backMax = 0
  private[rana] var backName = ""

  def convPat(locals: List[String], p: FPat): XPat = p match
    case FPat.PWild(_) => PWild
    case FPat.PVar(n, vp) => PVar(n, vp)
    case FPat.PLit(e) => PLit(e)
    case FPat.PCon(n, np, args) => convCtorPat(locals, n, np, args)
    case FPat.PList(front, rest, Nil, _) =>
      val tail = rest match
        case None => PCon(preludeCtor("Nil"), Nil)
        case Some(("_", _)) => PWild
        case Some((r, rp)) => PVar(r, rp)
      front.foldRight(tail)((x, acc) => PCon(preludeCtor("Cons"), List(convPat(locals, x), acc)))
    case FPat.PList(front, rest, back, lp) =>
      val m = back.length
      if m > backMax then backMax = m
      val bi = backName
      val frontPat = convPat(locals, FPat.PList(front, Some(rest.getOrElse(("_", lp))), Nil, lp))
      val backPat = convPat(locals, FPat.PList(back, None, Nil, lp))
      val view = (scrut: String) =>
        E.App(E.Var(preludePrefix + "#List.back-split", lp), List(E.Num(NumV.NNum(Num.small(m)), lp), E.Var(bi, lp), E.Var(scrut, lp)), lp)
      PView(view, PCon(preludeCtor("Some"), List(PCon(preludeCtor("Pair"), List(frontPat, backPat)))))

  private def convCtorPat(locals: List[String], n: String, p: Pos, args: List[FPArg]): XPat =
    (if locals.contains(n) then None else lookupCtor(n, p)) match
      case Some(c) =>
        val named = args.exists { case FPArg.AField(_, _, Some(_)) => true; case _ => false }
        c.fields match
          case Some(fs) if args.nonEmpty && args.forall(_.isInstanceOf[FPArg.AField]) =>
            val seen = mutable.HashSet[String]()
            val givenF = args.map {
              case FPArg.AField(f, fp, sub) =>
                if !fs.contains(f) then tErr(fp, "E0487", s"the constructor `${c.short}` has no field `$f`")
                if seen(f) then tErr(fp, "E0489", s"the field `$f` appears twice in the pattern")
                seen += f
                (f, sub match
                  case None => PVar(f, fp)
                  case Some(q) => convPat(locals, q))
              case _ => Diag.internal("field pattern")
            }
            PCon(c, fs.map(f => givenF.find(_._1 == f).map(_._2).getOrElse(PWild)))
          case Some(_) if named || args.exists(_.isInstanceOf[FPArg.AField]) =>
            tErr(p, "E0488", s"named and positional fields cannot be mixed in a pattern for the constructor `${c.short}`")
          case _ =>
            if named then tErr(p, "E0503", s"the constructor `${c.short}` has no named fields")
            val ps = args.map {
              case FPArg.APat(q) => convPat(locals, q)
              case FPArg.AField(f, fp, _) => PVar(f, fp)
            }
            if ps.length != c.arity then tErr(p, "E0481", s"the constructor `${c.short}` has ${c.arity} fields (the pattern has ${ps.length})")
            PCon(c, ps)
      case None => tErr(p, "E0491", s"`${if hasPrefix(rootPrefix, n) then dropPrefix(rootPrefix, n) else n}` in the pattern is not a constructor")

  def patVars(p: XPat): List[(String, Pos)] = p match
    case PVar(n, vp) => List((n, vp))
    case PCon(_, ps) => ps.flatMap(patVars)
    case PView(_, q) => patVars(q)
    case _ => Nil

  def checkDupVars(pat: XPat): Unit =
    val seen = mutable.HashSet[String]()
    patVars(pat).foreach { (n, p) =>
      if seen(n) then tErr(p, "E0494", s"the variable `$n` is used twice in one pattern")
      seen += n
    }

  // ---- missing and unreachable arms (by pattern matrices) ----
  private def sameCtorType(p: Pos, cs: List[CtorEntry]): Unit = cs match
    case c :: rest =>
      rest.foreach(d => if d.tinfo.full != c.tinfo.full then
        tErr(p, "E0495", s"constructors of different types, `${c.short}` and `${d.short}`, appear in the same position"))
    case Nil => ()

  private def litEq(a: E, b: E): Boolean = (a, b) match
    case (E.Num(NumV.NNum(x), _), E.Num(NumV.NNum(y), _)) => Num.equal(x, y)
    case (E.Num(NumV.NFloat(x), _), E.Num(NumV.NFloat(y), _)) => x == y
    case (E.Str(x, _), E.Str(y, _)) => x == y
    case _ => false

  private def wildLike(p: XPat) = p match
    case PWild | _: PVar => true
    case _ => false

  private def specializeCtor(c: CtorEntry, rows: List[List[XPat]]): List[List[XPat]] = rows.flatMap {
    case PCon(d, ps) :: rest => if d.index == c.index && d.tinfo.full == c.tinfo.full then Some(ps ++ rest) else None
    case p :: rest if wildLike(p) => Some(List.fill(c.arity)(PWild) ++ rest)
    case _ => None
  }

  private def specializeLit(l: E, rows: List[List[XPat]]): List[List[XPat]] = rows.flatMap {
    case PLit(m) :: rest => if litEq(l, m) then Some(rest) else None
    case p :: rest if wildLike(p) => Some(rest)
    case _ => None
  }

  private def defaultRows(rows: List[List[XPat]]): List[List[XPat]] = rows.flatMap {
    case p :: rest if wildLike(p) => Some(rest)
    case _ => None
  }

  private def headCtors(p: Pos, rows: List[List[XPat]]): List[CtorEntry] =
    val cs = rows.collect { case PCon(c, _) :: _ => c }
    val hasLit = rows.exists { case PLit(_) :: _ => true; case _ => false }
    if cs.nonEmpty && hasLit then tErr(p, "E0496", "constructors and literals are mixed in the same position")
    sameCtorType(p, cs)
    cs

  private def allCtorsOf(c: CtorEntry): List[CtorEntry] = c.tinfo.ctors.flatMap(x => ctorTbl.get(x._1))

  private val patStepLimit = 50000
  private var patSteps = 0

  private def tickPat(p: Pos): Unit =
    patSteps += 1
    if patSteps > patStepLimit then
      tErr(p, "E0624", "implementation limit: `case` is too complex to check for missing or unreachable arms")

  private def useful(p: Pos, rows: List[List[XPat]], q: List[XPat]): Boolean =
    tickPat(p)
    q match
    case Nil => rows.isEmpty
    case PCon(c, ps) :: rest => useful(p, specializeCtor(c, rows), ps ++ rest)
    case PLit(l) :: rest => useful(p, specializeLit(l, rows), rest)
    case _ :: rest =>
      headCtors(p, rows) match
        case cs @ (c :: _) =>
          val all = allCtorsOf(c)
          val complete = all.forall(a => cs.exists(_.index == a.index))
          if complete then all.exists(a => useful(p, specializeCtor(a, rows), List.fill(a.arity)(PWild) ++ rest))
          else useful(p, defaultRows(rows), rest)
        case Nil => useful(p, defaultRows(rows), rest)

  private def missing(p: Pos, rows: List[List[XPat]], n: Int): Option[List[XPat]] =
    tickPat(p)
    if n == 0 then (if rows.isEmpty then Some(Nil) else None)
    else
      headCtors(p, rows) match
        case cs @ (c :: _) =>
          val all = allCtorsOf(c)
          val complete = all.forall(a => cs.exists(_.index == a.index))
          if complete then
            all.foldLeft(Option.empty[List[XPat]]) { (acc, a) =>
              acc.orElse(missing(p, specializeCtor(a, rows), a.arity + n - 1).map { w =>
                val (args, rest) = w.splitAt(a.arity)
                PCon(a, args) :: rest
              })
            }
          else
            missing(p, defaultRows(rows), n - 1).map { w =>
              val absent = all.find(a => !cs.exists(_.index == a.index)).get
              PCon(absent, List.fill(absent.arity)(PWild)) :: w
            }
        case Nil => missing(p, defaultRows(rows), n - 1).map(PWild :: _)

  /** the part of a pattern used for the missing/unreachable analysis */
  private def cover(p: XPat): Option[XPat] = p match
    case PView(_, PCon(_, List(PCon(_, List(front, back))))) =>
      def elems(acc: List[XPat], q: XPat): (List[XPat], XPat) = q match
        case PCon(c, List(h, t)) if c.short == "Cons" => elems(h :: acc, t)
        case t => (acc.reverse, t)
      val (fs, _) = elems(Nil, front)
      val (bs, _) = elems(Nil, back)
      if (fs ++ bs).forall(wildLike) then Some((fs ++ bs).foldRight(PWild: XPat)((_, acc) => PCon(preludeCtor("Cons"), List(PWild, acc))))
      else None
    case _: PView => None
    case PCon(c, ps) =>
      val cs = ps.map(cover)
      if cs.forall(_.isDefined) then Some(PCon(c, cs.map(_.get))) else None
    case p => Some(p)

  // ---- expansion ----
  /** an expression matching the value of name scrut against pat: success on a match, the name fail otherwise */
  private def matchCode(scrut: String, pat: XPat, success: E, fail: String, p: Pos): E = pat match
    case PWild => success
    case PVar(n, vp) => E.Bind(n, E.Var(scrut, vp), success, vp)
    case PLit(l) =>
      val q = fresh("q")
      E.Bind(q, E.App(E.Var("#prelude.=", p), List(E.Var(scrut, p), l), p), E.App(E.Var(q, p), List(success, E.Var(fail, p)), p), p)
    case PView(view, q) =>
      val tmp = fresh("w")
      E.Bind(tmp, view(scrut), matchCode(tmp, q, success, fail, p), p)
    case PCon(c, ps) =>
      val arms = allCtorsOf(c).map { a =>
        if a.index != c.index then (if a.arity == 0 then E.Var(fail, p) else E.SLam(a.arity, E.Var(fail, p), p))
        else if a.arity == 0 then success
        else
          val names = ps.map(_ => fresh("m"))
          val inner = names.zip(ps).foldRight(success)((np, acc) => matchCode(np._1, np._2, acc, fail, p))
          val body = names.zip(ps).zipWithIndex.foldRight(inner) { case (((nm, sub), i), acc) =>
            val v = E.Var("#s" + (i + 1), p)
            sub match
              case PCon(sc, _) => E.LetRec(List((nm, p, Some(typeRef(sc.tinfo, p)), v)), acc, p)
              case _ => E.Bind(nm, v, acc, p)
          }
          E.SLam(a.arity, body, p)
      }
      E.App(E.Var(scrut, p), arms, p)

  private def firstCtor(p: XPat): Option[CtorEntry] = p match
    case PCon(c, _) => Some(c)
    case _: PView => Some(preludeCtor("Cons"))
    case _ => None

  /** bind the analyzed value v to a name and annotate it with the type of its constructors */
  private def bindScrut(v: E, c: Option[CtorEntry], bodyOf: String => E, p: Pos): E =
    val x = fresh("c")
    val body = bodyOf(x)
    c match
      case Some(c1) => E.LetRec(List((x, p, Some(typeRef(c1.tinfo, p)), v)), body, p)
      case None => E.Bind(x, v, body, p)

  private def boolType(p: Pos) = E.Var(preludePrefix + "Bool", p)

  /** A61: mark the places of a right side checked against an annotation with (has ...) */
  def coerceSites(e0: E): E =
    def pre(n: String) = preludePrefix + n
    def wrap(e: E) = E.App(E.Var("#coerce", e.pos), List(e), e.pos)
    def go(e: E): E = e match
      case E.Lam(ts, b, p) => E.Lam(ts, go(b), p)
      case E.SLam(n, b, p) => E.SLam(n, go(b), p)
      case E.Bind(n, r, b, p) => E.Bind(n, r, go(b), p)
      case E.LetRec(es, b, p) => E.LetRec(es, go(b), p)
      case E.Destr(pt, r, b, p) => E.Destr(pt, r, go(b), p)
      case E.Case(v, arms, p) => E.Case(v, arms.map(a => a.copy(body = go(a.body))), p)
      case E.App(E.Var(n, fp), List(k: E.Lam, m), p) if n == pre("then") => E.App(E.Var(n, fp), List(go(k), wrap(m)), p)
      case E.App(E.Var(n, fp), List(x, _), _) if n == pre("Cons") && fp.off == x.pos.off => list(e)
      case E.App(E.Var(n, _), List(_), _) if n == pre("#List.concat") => list(e)
      case E.App(E.Var(n, fp), List(l), p) if n == pre("Map.of") => E.App(E.Var(n, fp), List(list(l)), p)
      case E.Var(n, _) if n == pre("Nil") => e
      case e => wrap(e)
    def list(e: E): E = e match
      case E.App(E.Var(n, fp), List(x, rest), p) if n == pre("Cons") =>
        val x1 = go(x) match
          case w @ E.App(E.Var("#coerce", _), _, _) => w
          case x2 => wrap(x2)
        E.App(E.Var(n, fp), List(x1, list(rest)), p)
      case E.App(E.Var(n, fp), List(l), p) if n == pre("#List.concat") => E.App(E.Var(n, fp), List(chunks(l)), p)
      case e => e
    def chunks(e: E): E = e match
      case E.App(E.Var(n, fp), List(x, rest), p) if n == pre("Cons") => E.App(E.Var(n, fp), List(list(x), chunks(rest)), p)
      case e => e
    go(e0)

  def hasInTypeExpr(e: E): Boolean = e match
    case E.App(E.Var("#has", _), _, _) => true
    case E.App(f, args, _) => hasInTypeExpr(f) || args.exists(hasInTypeExpr)
    case _ => false

  def nexp(locals: List[String], e: E): E = e match
    case _: E.Var | _: E.Num | _: E.Str => e
    case E.App(f @ E.Lam(List(ty), E.Var("%1", _), _), List(x), p) if hasInTypeExpr(ty) =>
      E.App(nexp(locals, f), List(nexp(locals, coerceSites(x))), p)
    case E.App(f, args, p) => E.App(nexp(locals, f), args.map(nexp(locals, _)), p)
    case E.Lam(ts, body, p) => E.Lam(ts, nexp(locals, body), p)
    case E.SLam(n, body, p) => E.SLam(n, nexp(locals, body), p)
    case E.Bind(n, rhs, body, p) =>
      val l = n :: locals
      E.Bind(n, nexp(l, rhs), nexp(l, body), p)
    case E.LetRec(entries, body, p) =>
      val l = entries.map(_._1) ++ locals
      E.LetRec(entries.map { (n, np, a, rhs) =>
        (n, np, a, nexp(l, a match
          case Some(t) if hasInTypeExpr(t) => coerceSites(rhs)
          case _ => rhs))
      }, nexp(l, body), p)
    case E.At(x, t, p) => E.At(nexp(locals, x), t, p)
    case E.Case(v, arms, p) => expandCase(locals, nexp(locals, v), arms, p)
    case E.Destr(pat, rhs, body, p) => expandDestr(locals, pat, nexp(locals, rhs), body, p)
    case E.Handle(c, arms, p) => E.Handle(nexp(locals, c), arms.map(a => a.copy(fn = nexp(locals, a.fn))), p)
    case E.Sugar("record", items, p) => expandNew(locals, items, p)
    case E.Sugar("copy", items, p) => expandCopy(locals, items, p)
    case E.Sugar(_, _, p) => Diag.internal("unknown sugar")

  private def expandCase(locals: List[String], v: E, arms: List[FArm], p: Pos): E =
    val savedMax = backMax
    val savedName = backName
    backMax = 0
    backName = fresh("bi")
    val bi = backName
    val conv = arms.map { a =>
      val alts = a.pats.map(convPat(locals, _))
      alts.foreach(checkDupVars)
      def names(pt: XPat) = patVars(pt).map(_._1).sorted
      alts match
        case first :: rest =>
          rest.foreach(q => if names(q) != names(first) then
            tErr(a.pos, "E0502", s"both sides of `|` in a pattern must bind the same names (${names(first).mkString(" ")} and ${names(q).mkString(" ")})"))
        case Nil => ()
      (alts, a)
    }
    val m = backMax
    backMax = savedMax
    backName = savedName
    val rows = mutable.ListBuffer[List[XPat]]()
    patSteps = 0
    conv.foreach { (alts, a) =>
      alts.foreach { pt =>
        cover(pt) match
          case Some(c) =>
            if !useful(p, rows.toList, List(c)) then warn(a.pos, "W0008", "this arm is unreachable (an earlier arm always matches first)")
            if a.guard.isEmpty then rows += List(c)
          case None => ()
      }
    }
    missing(p, rows.toList, 1) match
      case Some(List(PWild)) => tErr(p, "E0549", "`case` does not handle every value: add a last arm `| _ -> ...` for the values not listed")
      case Some(List(w)) => tErr(p, "E0497", s"`case` does not handle the case `${patText(w)}`")
      case Some(_) => tErr(p, "E0498", "`case` does not handle all cases")
      case None => ()
    val ctor = conv.iterator.flatMap(_._1.iterator.flatMap(firstCtor)).nextOption()
    bindScrut(v, ctor, x => {
      val fails = conv.map(_ => fresh("f"))
      val last = fails.last
      def armCode(arm: (List[XPat], FArm), f: String): E =
        val (alts, a) = arm
        val vars = patVars(alts.head).map(_._1).distinct.sorted
        val innerLocals = vars ++ locals
        val body = nexp(innerLocals, a.body)
        def guarded(call: E): E = a.guard match
          case None => call
          case Some(g) =>
            val gn = fresh("g")
            E.LetRec(List((gn, a.pos, Some(boolType(a.pos)), nexp(innerLocals, g))), E.App(E.Var(gn, a.pos), List(call, E.Var(f, a.pos)), a.pos), a.pos)
        alts match
          case List(pt) => matchCode(x, pt, guarded(body), f, a.pos)
          case _ =>
            val an = fresh("a")
            val nv = vars.length
            val fn =
              if nv == 0 then body
              else E.Lam(vars.map(_ => E.Var("_", a.pos)),
                vars.zipWithIndex.foldRight(body) { case ((v1, k), acc) => E.Bind(v1, E.Var("%" + (k + 1), a.pos), acc, a.pos) }, a.pos)
            val call = if nv == 0 then E.Var(an, a.pos) else E.App(E.Var(an, a.pos), vars.map(v1 => E.Var(v1, a.pos)), a.pos)
            def chain(l: List[XPat]): E = l match
              case Nil => Diag.internal("chain")
              case List(pt) => matchCode(x, pt, guarded(call), f, a.pos)
              case pt :: rest =>
                val fa = fresh("f")
                E.Bind(fa, chain(rest), matchCode(x, pt, guarded(call), fa, a.pos), a.pos)
            E.Bind(an, fn, chain(alts), a.pos)
      def build(l: List[((List[XPat], FArm), String)]): E = l match
        case Nil => Diag.internal("build")
        case List((arm, f)) => armCode(arm, f)
        case (arm, f) :: rest => E.Bind(f, build(rest), armCode(arm, f), arm._2.pos)
      def simpleArm(arm: (List[XPat], FArm)) = arm match
        case (List(pt), a) if a.guard.isEmpty => pt match
          case PCon(_, ps) => ps.forall(wildLike)
          case q => wildLike(q)
        case _ => false
      val direct: Option[E] = ctor match
        case Some(c) if m == 0 && conv.forall(simpleArm) =>
          val all = allCtorsOf(c)
          def choice(a: CtorEntry) = conv.find {
            case (List(PCon(d, _)), _) => d.index == a.index
            case (List(q), _) => wildLike(q)
            case _ => false
          }
          val chosen = all.map(choice)
          if chosen.exists(_.isEmpty) || !conv.forall(arm => chosen.exists(_.exists(_ eq arm))) then None
          else
            val shared = mutable.ListBuffer[(AnyRef, String, E)]()
            val armEs = all.lazyZip(chosen).map { (a, ch) =>
              val (pt, arm) = ch.get match
                case (List(pt), arm) => (pt, arm)
                case _ => Diag.internal("direct")
              val vars = patVars(pt).map(_._1)
              def body() = nexp(vars ++ locals, arm.body)
              val ap = arm.pos
              def lam(b: E) = if a.arity == 0 then b else E.SLam(a.arity, b, ap)
              pt match
                case PCon(_, ps) =>
                  lam(ps.zipWithIndex.foldRight(body()) { case ((q, k), acc) =>
                    q match
                      case PVar(n, np) => E.Bind(n, E.Var("#s" + (k + 1), np), acc, np)
                      case _ => acc
                  })
                case q =>
                  val name = shared.find(_._1 eq arm) match
                    case Some((_, n, _)) => n
                    case None =>
                      val n = fresh("f")
                      val b = q match
                        case PVar(v1, vp) => E.Bind(v1, E.Var(x, vp), body(), vp)
                        case _ => body()
                      shared += ((arm, n, b))
                      n
                  lam(E.Var(name, ap))
            }.toList
            Some(shared.foldLeft(E.App(E.Var(x, p), armEs, p): E)((acc, s) => E.Bind(s._2, s._3, acc, p)))
        case _ => None
      direct.getOrElse {
        val code = E.Bind(last, E.Var(last, p), build(conv.zip(fails)), p)
        if m > 0 then E.Bind(bi, E.App(E.Var(preludePrefix + "#List.back-info", p), List(E.Num(NumV.NNum(Num.small(m)), p), E.Var(x, p)), p), code, p)
        else code
      }
    }, p)

  private def expandDestr(locals: List[String], pat: FPat, rhs: E, body: E, p: Pos): E =
    val pt = convPat(locals, pat)
    checkDupVars(pt)
    def irrefutable(q: XPat): Unit = q match
      case PLit(l) => tErr(l.pos, "E0500", "a destructuring pattern cannot contain literals (use `case` when the value might not match)")
      case _: PView => tErr(p, "E0504", "a list pattern can fail to match, so it cannot destructure (use `case`)")
      case PCon(c, ps) =>
        if c.tinfo.ctors.length != 1 then
          tErr(p, "E0501", s"the type of the constructor `${c.short}` has ${c.tinfo.ctors.length} constructors, so the pattern can fail to match (use `case`)")
        ps.foreach(irrefutable)
      case _ => ()
    irrefutable(pt)
    val vars = patVars(pt)
    bindScrut(rhs, firstCtor(pt), x => {
      def only(n: String, q: XPat): XPat = q match
        case PVar(m, mp) => if m == n then PVar(m, mp) else PWild
        case PCon(c, ps) => PCon(c, ps.map(only(n, _)))
        case q => q
      val body1 = nexp(vars.map(_._1) ++ locals, body)
      vars.foldRight(body1) { case ((n, np), acc) =>
        val f = fresh("f")
        val tmp = fresh("v")
        val extract = E.Bind(f, E.Var(f, np), matchCode(x, only(n, pt), E.Var(n, np), f, np), np)
        E.Bind(tmp, extract, E.Bind(n, E.Var(tmp, np), acc, np), np)
      }
    }, p)

  private def fieldItems(what: String, locals: List[String], items: List[(E, Boolean)]): List[(String, Pos, E)] =
    items.map {
      case (E.App(E.Var(f, fp), List(e), _), true) => (f, fp, nexp(locals, e))
      case (e, _) => tErr(e.pos, "E0511", s"write the fields of `#$what(` as `(field expression)`")
    }

  private def namedCtor(what: String, locals: List[String], item: (E, Boolean)): (CtorEntry, List[String], Pos) = item match
    case (E.Var(n, np), _) =>
      (if locals.contains(n) then None else lookupCtor(n, np)) match
        case Some(c) =>
          c.fields match
            case Some(names) => (c, names, np)
            case None => tErr(np, "E0512", s"`#$what(` can only be used with constructors that have named fields (the fields of `${c.short}` have no names)")
        case None => tErr(np, "E0513", s"`#$what(`: `$n` is not a constructor")
    case (e, _) => tErr(e.pos, "E0514", s"`#$what(` must start with a constructor name")

  private def checkFields(what: String, c: CtorEntry, names: List[String], fields: List[(String, Pos, E)]): Unit =
    val seen = mutable.HashSet[String]()
    fields.foreach { (f, fp, _) =>
      if !names.contains(f) then tErr(fp, "E0487", s"the constructor `${c.short}` has no field `$f`")
      if seen(f) then tErr(fp, "E0515", s"`#$what(`: the field `$f` is given twice")
      seen += f
    }

  private def expandNew(locals: List[String], items: List[(E, Boolean)], p: Pos): E = items match
    case Nil => tErr(p, "E0516", "`#record(` needs a constructor name")
    case first :: rest =>
      val (c, names, np) = namedCtor("record", locals, first)
      val fields = fieldItems("record", locals, rest)
      checkFields("record", c, names, fields)
      val args = names.map(f => fields.find(_._1 == f).map(_._3).getOrElse(
        tErr(p, "E0517", s"`#record(`: the constructor `${c.short}` is missing the field `$f`")))
      if args.isEmpty then ctorRef(c, np) else E.App(ctorRef(c, np), args, p)

  private def expandCopy(locals: List[String], items: List[(E, Boolean)], p: Pos): E = items match
    case first :: (v, _) :: rest =>
      val (c, names, _) = namedCtor("copy", locals, first)
      val fields = fieldItems("copy", locals, rest)
      checkFields("copy", c, names, fields)
      fields.foreach { (f, fp, _) =>
        val tname = c.tinfo.full
        if ds.uncommonFields.contains(tname + "." + f) then
          tErr(fp, "E0518", s"the field `$f` is not shared by all constructors of the type (there is no accessor `${lastPart(tname)}.$f`), so `#copy(` cannot change it")
      }
      val v1 = nexp(locals, v)
      val all = allCtorsOf(c)
      bindScrut(v1, Some(c), x => {
        val arms = all.map { a =>
          val anames = a.fields.getOrElse(Nil)
          val args = anames.zipWithIndex.map((f, i) => fields.find(_._1 == f).map(_._3).getOrElse(E.Var("#s" + (i + 1), p)))
          if a.arity == 0 then ctorRef(a, p) else E.SLam(a.arity, E.App(ctorRef(a, p), args, p), p)
        }
        E.App(E.Var(x, p), arms, p)
      }, p)
    case _ => tErr(p, "E0519", "write `#copy(` as `#copy(Constructor value (field expression)...)`")
