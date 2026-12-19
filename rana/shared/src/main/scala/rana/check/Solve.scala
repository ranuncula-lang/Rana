package rana.check

import rana.{Diag, Pos}
import rana.core.Core
import rana.front.E
import rana.check.Types.*
import scala.collection.mutable

/** Instance selection (reference "Type-directed instance selection") and the checking of top-level definitions,
  * implementations and annotated definitions (a port of Rana's checker.ml). */
trait Solve:
  self: Checker =>

  def groupOf(p: Ph): Group = if p.pgroup != null then p.pgroup else Diag.internal("group of a hole")

  private def tryUnify(f: => Unit): Boolean =
    try { f; true } catch case _: UnifyFail => false

  def candidates(g: Group, t: Ty): List[Instance] =
    allInsts(g).filter { inst =>
      val m = mark()
      val ok = tryUnify(unify(instantiate(level, new Scheme(inst.ischeme.sty))._1, t))
      rollback(m)
      ok
    }

  /** whether some instance unifies with the required type t (rigid type variables count as type variables) */
  def unifiableAny(g: Group, t: Ty): Boolean =
    val m = mark()
    val ok = allInsts(g).exists { inst =>
      val m2 = mark()
      val r = tryUnify {
        val rs = mutable.ListBuffer[(TRigid, Ty)]()
        val t1 = copyType(t) {
          case r: TRigid =>
            rs.find(_._1 eq r) match
              case Some((_, v)) => v
              case None =>
                val v = freshVar(level)
                rs += ((r, v))
                v
          case _ => null
        }
        unify(instantiate(level, new Scheme(inst.ischeme.sty))._1, t1)
      }
      rollback(m2)
      r
    }
    rollback(m)
    ok

  /** instances of which the required type t is a specialization (t's type variables are fixed while matching) */
  def matching(g: Group, t: Ty): List[Instance] =
    allInsts(g).filter { inst =>
      val m = mark()
      val ok = tryUnify {
        val fixed = freeVars(t).map(v => (v, newRigid("t")))
        val t1 = copyType(t) {
          case v: TVar => fixed.find(_._1 eq v).map(_._2).orNull
          case _ => null
        }
        unify(instantiate(level, new Scheme(inst.ischeme.sty))._1, t1)
      }
      rollback(m)
      ok
    }

  def shortGroupName(n: String): String =
    val k = n.lastIndexOf('.')
    if k >= 0 && k + 1 < n.length then n.substring(k + 1) else n

  def selfCode(slot: String, k: Int, frame: DictFrame, p: Pos): Core =
    if k == 0 then Core.Global(slot, p)
    else Core.App(Core.Global(slot, p), (0 until k).toList.map(i => Core.Local(frame.id(i), p)), p)

  /** a body taking k dictionary arguments */
  def wrapBody(k: Int, body: Core, frame: DictFrame): Core =
    if k == 0 then body else Core.Lam(frame.first(k), body)

  def rigidDeferable(sks: List[TRigid])(t: Ty): Boolean =
    rigids(t).exists(r => sks.exists(_ eq r)) && freeVars(t).isEmpty

  private def subsOf(p: Ph, cons: List[(Group, Ty)]): List[Ph] =
    cons.map { (g, ct) =>
      val q = newPh(g, ct, p.ppos, p.frame, p.depth + 1)
      q.packing = p.packing
      q
    }

  private def instCode(inst: Instance, subs: List[Ph], p: Pos): Core =
    if subs.isEmpty then Core.Global(inst.islot, p) else Core.App(Core.Global(inst.islot, p), subs.map(s => Core.Hole(s.hole)), p)

  def commit(p: Ph, inst: Instance, owner: Instance): List[Ph] =
    if inst.state == IState.Pending then finalizeInstance(inst)
    val gname = groupOf(p).gname
    if inst.state == IState.Solving && !(owner != null && (owner eq inst)) then
      // instances using each other: resolve with the dictionary arguments found in the previous round
      val (it, cons, _) = instantiate(level, inst.ischeme)
      unify(it, p.pty)
      val subs = subsOf(p, cons)
      p.hole.target = instCode(inst, subs, p.ppos)
      subs
    else if inst.state == IState.Solving then
      val (it, _, mapping) = instantiate(level, new Scheme(inst.ischeme.sty))
      unify(it, p.pty)
      inst.gens.lazyZip(inst.skolems).foreach { (g, sk) =>
        mapping.find(_._1 eq g) match
          case Some((_, v)) if (prune(v) match { case r: TRigid => r ne sk; case _ => true }) =>
            tErr(p.ppos, "E0461", s"inside an implementation of `$gname`, it cannot call itself at a different type (polymorphic recursion; see the reference section on polymorphic recursion)")
          case _ => ()
      }
      inst.selfRefs = p :: inst.selfRefs
      Nil
    else
      val (it, cons, _) = instantiate(level, inst.ischeme)
      unify(it, p.pty)
      val subs = subsOf(p, cons)
      subs.foreach { s =>
        if s.depth > maxDepth then
          tErr(p.ppos, "E0462", s"resolving the implementation of `${groupOf(s).gname}` does not terminate (the type required by the implementation is not smaller than the original type)")
      }
      p.hole.target = instCode(inst, subs, p.ppos)
      subs

  /** whether instance o uses itself at the same type (rigid type variables unchanged) */
  def selfMatch(o: Instance, t: Ty): Boolean =
    val m = mark()
    val ok =
      try
        val (it, _, mapping) = instantiate(level, new Scheme(o.ischeme.sty))
        unify(it, t)
        o.gens.lazyZip(o.skolems).forall { (g, sk) =>
          mapping.find(_._1 eq g) match
            case Some((_, v)) => prune(v) match
              case r: TRigid => r eq sk
              case _ => false
            case None => true
        }
      catch case _: UnifyFail => false
    rollback(m)
    ok

  /** Resolve constraints: a concrete type chooses an instance; one with type variables left becomes a dictionary argument */
  def solve(phs: List[Ph], deferable: Ty => Boolean, owner: Instance): List[(Group, Ty)] =
    val deferred = mutable.ListBuffer[(Group, Ty)]()
    def process(p: Ph): Unit =
      val g = groupOf(p)
      val t = p.pty
      def ty() = show(t)
      def holeTy(): (String, String) =
        val m = mark()
        val (a, _, mapping) = instantiate(level, g.gscheme)
        val r =
          try
            unify(a, t)
            mapping.filter((v, _) => isHoleVar(v)) match
              case List((_, h)) =>
                val kind = prune(h) match
                  case c: TCon if c.d eq dEff => "eff"
                  case _: TFun => "fun"
                  case _ => "other"
                (kind, show(h))
              case _ => ("other", ty())
          catch case _: UnifyFail => ("other", ty())
        rollback(m)
        r
      if owner != null && allInsts(g).exists(_ eq owner) && selfMatch(owner, t) then commit(p, owner, owner)
      else
        val varHeaded =
          val m = mark()
          val (a, _, mapping0) = instantiate(level, g.gscheme)
          val r =
            try
              unify(a, t)
              val mapping = mapping0.filter((v, _) => isHoleVar(v)) match
                case Nil => mapping0
                case hs => hs
              mapping.exists((_, v) => prune(v) match { case _: TVar | _: TRigid => true; case _ => false })
            catch case _: UnifyFail => true
          rollback(m)
          r
        val holes = genVarsOf(g.gscheme.sty).filter(isHoleVar)
        if varHeaded && holes.length > 1 then
          tErr(p.ppos, "E0565", s"`${g.gname}`: the types of its holes are not all decided here (the type is `${ty()}`); write them with `@`, such as `${shortGroupName(g.gname)} ${holes.indices.map(i => s"@T${i + 1}").mkString(" ")}`, or write the type of the argument (`(x Num)` in the parameters of the lambda)")
        else if varHeaded then
          if !unifiableAny(g, t) then
            tErr(p.ppos, "E0463", s"no implementation of `${g.gname}` matches the type `${ty()}` (it matches none of the implementation types)")
          if deferable(t) then
            val i = deferred.indexWhere((g1, t1) => (g1 eq g) && sameType(t1, t)) match
              case -1 => deferred += ((g, t)); deferred.length - 1
              case i => i
            p.hole.target = Core.Local(p.frame.id(i), p.ppos)
          else tErr(p.ppos, "E0464", s"`${g.gname}`: type variables remain in the type `${ty()}`, so no implementation can be selected")
        else
          matching(g, t) match
            case List(inst) => commit(p, inst, owner).foreach(process)
            case Nil =>
              if candidates(g, t).nonEmpty then
                tErr(p.ppos, "E0465", s"`${g.gname}`: the type `${ty()}` is not an instance of any implementation type, so no implementation can be selected")
              else
                holeTy() match
                  case (_, h) if p.packing != null =>
                    val (hs, vt) = p.packing
                    val vts = show(vt)
                    if vts == h then tErr(p.ppos, "E0560", s"`$h` has no implementation of `${g.gname}`, so it cannot be packed as `$hs`")
                    else tErr(p.ppos, "E0561", s"`$h` has no implementation of `${g.gname}`, which `$vts` needs to be packed as `$hs`")
                  case ("eff", h) =>
                    tErr(p.ppos, "E0552", s"`${g.gname}` has no implementation for the type `$h` (an `Eff` value is a computation, not its result: take its result with `<-` in a `do`)")
                  case ("fun", h) if g.gname == "inspect" || g.gname == "display" =>
                    tErr(p.ppos, "E0554", s"`${g.gname}` has no implementation for the function type `$h` (is an argument missing?)")
                  case (_, "Text") if g.gname == "+" => tErr(p.ppos, "E0568", "`+` adds only numbers (A68-27): join texts with `cat`")
                  case (_, "Text") if g.gname == "List.sum" || g.gname == "Array.sum" =>
                    tErr(p.ppos, "E0569", s"`${g.gname}` has no implementation for the type `Text`: join texts with `Text.join \"\"`")
                  case (_, h) => tErr(p.ppos, "E0466", s"`${g.gname}` has no implementation for the type `$h`")
            case cs =>
              tErr(p.ppos, "E0467", s"`${g.gname}`: the type `${ty()}` matches ${cs.length} implementations, and one cannot be chosen")
    phs.reverse.filter(p => !p.isSelf && p.hole.target == null).foreach(process)
    deferred.toList

  def finalizeInstance(inst: Instance): Unit =
    if inst.state == IState.Pending then
      inst.state = IState.Solving
      val deferred = solve(inst.ipending, rigidDeferable(inst.skolems), inst)
      val pairs = inst.skolems.zip(inst.gens)
      inst.ischeme.cons = deferred.map((g, t) => (g, replaceRigids(pairs, t)))
      val k = deferred.length
      codes(inst.islot) = wrapBody(k, inst.ibody, inst.frame)
      inst.selfRefs.foreach(p => p.hole.target = selfCode(inst.islot, k, p.frame, p.ppos))
      inst.state = IState.Done

  def newInstance(group: Group, itype: Ty, slot: String, derived: Boolean): Instance =
    val inst = new Instance(group, derived, slot, new Scheme(itype))
    inst.gens = genVarsOf(itype)
    inst

  /** check an instance body; the instance type's variables are fixed (rigid) throughout the body */
  def inferInstance(inst: Instance, rhs: E, what: String): Unit =
    beginDef()
    val rig = inst.gens.map(g => (g, newRigid(if g.hint == null then "a" else g.hint)))
    rig.foreach((g, r) => if g.hint != null then defVm.vars = (g.hint, r) :: defVm.vars)
    val instT = copyType(inst.ischeme.sty) {
      case v: TVar => rig.find(_._1 eq v).map(_._2).orNull
      case _ => null
    }
    val (t, code) = infer(rhs)
    checkAt(instT, t, rhs.pos, what)
    resolveApps()
    inst.skolems = rig.map(_._2)
    inst.ipending = pending
    inst.ibody = code
    inst.frame = curDicts
    inst.state = IState.Pending
    inst.selfRefs = Nil
    endDef()

  /** constraints of an annotation (`where a has inspect`): every implementation the body needs through a type
    * variable of the annotation must be declared */
  def checkConstraints(name: String, declared: List[rana.syntax.Where], deferred: List[(Group, Ty)], p: Pos): Unit =
    def resolve(n: String, np: Pos): Group =
      (if curNs == null then globals.get(n) else resolveValue(n)) match
        case Some(Entry.EGroup(g)) => if g.gparent != null then g.gparent else g
        case _ => tErr(np, "E0426", s"`where ... has $n`: `$n` is not a name with per-type implementations")
    val decl = declared.flatMap { w =>
      w.names.map { (n, np) =>
        val g = resolve(n, np)
        if genVarsOf(g.gscheme.sty).count(isHoleVar) > 1 then
          tErr(np, "E0566", s"`where ... has $n`: `$n` has two or more kinds of holes, so it cannot be a constraint (A58)")
        (w.v, g)
      }
    }
    deferred.foreach { (g, ct) =>
      val m = mark()
      val hole =
        try
          val (a, _, mapping) = instantiate(level, g.gscheme)
          unify(a, ct)
          mapping.collectFirst { case (v, t) if isHoleVar(v) => prune(t) }
        catch case _: UnifyFail => None
      rollback(m)
      val v = hole match
        case Some(r: TRigid) => Some(r.rname)
        case Some(TApp(r: TRigid, _)) => Some(r.rname)
        case _ => None
      val short = lastPart(g.gname)
      v match
        case Some(v1) if decl.exists((v2, g2) => v2 == v1 && (g2 eq g)) => ()
        case Some(v1) => tErr(p, "E0425", s"`$name` uses `$short` for the type variable `$v1`, so its annotation needs `where $v1 has $short`")
        case None => ()
    }

  /** an annotated name definition: annotation type variables are fixed throughout the body */
  def inferPoly(name: String, gname: String, ann: Scheme, rhs: E, slot: String, setEntry: Entry => Unit,
                polyRec: Boolean = false, declared: List[rana.syntax.Where] = Nil, ctorCode: Core = null): GDef =
    declared.foreach(w => w.names.foreach { (n, np) =>
      (if curNs == null then globals.get(n) else resolveValue(n)) match
        case Some(Entry.EGroup(g)) if genVarsOf(g.gscheme.sty).count(isHoleVar) > 1 =>
          tErr(np, "E0566", s"`where ... has $n`: `$n` has two or more kinds of holes, so it cannot be a constraint (A58)")
        case _ => ()
    })
    beginDef()
    val dummy = new Group(name, ann, null, None)
    val tn = new Tent(dummy)
    if !polyRec then setEntry(Entry.ETent(tn))
    val (_, _, mapping) = instantiate(level, ann)
    val rig = mapping.map((g, _) => (g, newRigid(if g.hint == null then "a" else g.hint)))
    rig.foreach((g, r) => if g.hint != null then defVm.vars = (g.hint, r) :: defVm.vars)
    val instT = copyType(ann.sty) {
      case v: TVar if v.level == generic => rig.find(_._1 eq v).map(_._2).orNull
      case _ => null
    }
    val (t, code) = infer(rhs)
    checkAt(instT, t, rhs.pos, s"the type of the definition of `$name` does not match its annotation")
    resolveApps()
    tn.occ.foreach { p =>
      pending = pending.filter(_ ne p)
      p.isSelf = true
      unifyAt(p.pty, instT, p.ppos, s"the types of the recursive uses of `$name` do not match")
    }
    val sks = rig.map(_._2)
    val deferred = solve(pending, rigidDeferable(sks), null)
    checkConstraints(name, declared, deferred, rhs.pos)
    val pairs = rig.map((g, r) => (r, g))
    val cons = deferred.map((g, ct) => (g, replaceRigids(pairs, ct)))
    val k = deferred.length
    tn.occ.foreach(p => p.hole.target = selfCode(slot, k, p.frame, p.ppos))
    val frame = curDicts
    endDef()
    codes(slot) = if ctorCode != null && k == 0 then ctorCode else wrapBody(k, code, frame)
    val g = new GDef(gname, slot, new Scheme(ann.sty, cons), rhs.isInstanceOf[E.Lam])
    setEntry(Entry.EDef(g))
    g

  /** overlapping instances (reference "Coherence") */
  def overlapCheck(name: String, target: List[Instance], itype: Ty, p: Pos): Unit =
    target.foreach { o =>
      if alphaEq(o.ischeme.sty, itype) then
        tErr(p, "E0469", s"`$name` has two implementations for the type `${show(itype)}` (see the reference section on coherence)")
      val m = mark()
      val overlap = tryUnify {
        val a = instantiate(1, new Scheme(o.ischeme.sty))._1
        val b = instantiate(1, new Scheme(itype))._1
        unify(a, b)
      }
      rollback(m)
      if overlap then
        tErr(p, "E0470", s"`$name`: the implementation `${show(itype)}` overlaps with the implementation `${show(o.ischeme.sty)}` (see the reference section on coherence)")
    }

  /** a declaration with holes */
  def declarationScheme(ty: E, p: Pos): Scheme =
    val a = annotationScheme(ty)
    if genVarsOf(a.sty).filter(isHoleVar).isEmpty then
      tErr(p, "E0471", "a declaration of a name with per-type implementations needs a hole like `_a`")
    a

  /** the type of an implementation `name @T`: the declaration with its hole replaced by T */
  def implType(g: Group, ty: E, p: Pos): Ty =
    val vm = new VarMap(generic)
    val tys = ty match
      case E.App(E.Var("#ats", _), ts, _) => ts
      case _ => List(ty)
    tys.foreach {
      case E.Var(n, np) if !isTypeName(n) => tErr(np, "E0424", s"`@` takes a type, not the type variable `$n`")
      case E.App(E.Var(n, np), _, _) if !isTypeName(n) => tErr(np, "E0424", s"`@` takes a type, not the type variable `$n`")
      case _ => ()
    }
    val ts = tys.map(convType(Some(vm), _, partial = true))
    genVarsOf(g.gscheme.sty).filter(isHoleVar) match
      case Nil => tErr(p, "E0422", s"`@` can only follow a name with per-type implementations (`${g.gname}` is not one)")
      case hs =>
        if hs.length != ts.length then
          tErr(p, "E0563", s"the declaration of `${g.gname}` has ${hs.length} kinds of holes, so its implementation is written with ${hs.length} types after `@` (`${shortGroupName(g.gname)} ${hs.indices.map(i => s"@T${i + 1}").mkString(" ")}: ...`)")
        hs.lazyZip(ts).foreach { (h, t) =>
          val m = mark()
          val (_, _, mapping) = instantiate(1, g.gscheme)
          val ok = tryUnify {
            mapping.find(_._1 eq h) match
              case Some((_, hv)) => unify(hv, copyType(t) {
                case v: TVar if v.level == generic => freshVar(1)
                case _ => null
              })
              case None => throw new UnifyFail
          }
          rollback(m)
          if !ok then tErr(p, "E0428", s"the type `${show(t)}` does not fit the hole of `${g.gname}`")
        }
        val pairs = hs.zip(ts)
        copyType(g.gscheme.sty) {
          case v: TVar => pairs.find(_._1 eq v).map(_._2).orNull
          case _ => null
        }

  /** a definition without annotation in the prelude */
  def processPlain(name: String, rhs: E): GDef =
    warnHides(name, rhs.pos)
    val slot = newSlot("prelude:" + name)
    beginDef()
    val ent = new SelfMono(freshVar(1))
    globals(name) = Entry.ESelf(ent)
    val (t, code) = infer(rhs)
    resolveApps()
    unifyAt(ent.stype, t, rhs.pos, s"the types of the recursive uses of `$name` do not match (a recursive function that takes a sum type value needs a type annotation)")
    val deferred = solve(pending, t1 => freeVars(t1).exists(_.level > 0), null)
    closeRows(t :: deferred.map(_._2))
    generalize(t, 0)
    deferred.foreach { (g, ct) =>
      if freeVars(ct).exists(_.level != generic) then
        tErr(rhs.pos, "E0468", s"`${g.gname}`: the type `${show(ct)}` is ambiguous, so no implementation can be selected (write `${shortGroupName(g.gname)} @Type` to choose one)")
    }
    val k = deferred.length
    ent.refs.foreach(p => p.hole.target = selfCode(slot, k, p.frame, p.ppos))
    val frame = curDicts
    endDef()
    codes(slot) = wrapBody(k, code, frame)
    val g = new GDef(name, slot, new Scheme(t, deferred), rhs.isInstanceOf[E.Lam])
    globals(name) = Entry.EDef(g)
    g
