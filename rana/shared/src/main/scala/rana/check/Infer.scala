package rana.check

import rana.{Diag, Pos}
import rana.core.{Core, ExternSpec, HoleRef, XSumT, XTy}
import rana.eval.{Extern, FloatV, Num, Small, Ratio, Text}
import rana.platform.Platform
import rana.front.{E, FPat}
import rana.syntax.NumV
import rana.check.Types.*
import scala.collection.mutable

/** an application whose head's type may not be known yet (case analysis or a function call) */
final class PendingApp(var head: Ty, var args: List[(Ty, Pos)], val result: Ty, val alevel: Int, val apos: Pos,
                       val internal: Boolean, val fname: String, val nargs: Int, val argVars: List[(Int, String)]):
  /** called when the head turns out to be a sum type value (case analysis) */
  var onMatch: () => Unit = null

/** Inference of expressions (a port of the inference part of Rana's checker.ml). Each expression gives its type and
  * its code in the core language. */
trait Infer:
  self: Checker =>

  var pendingApps: List[PendingApp] = Nil
  /** non-function values that refer to themselves (A1): checked once the types of a definition are known */
  var selfChecks: List[(Pos, String, E)] = Nil
  /** `<-` on a Result (or an undecided type variable) in do, decided at the end of the definition */
  var dobinds: List[(Ty, Ty, HoleRef, Core, Pos)] = Nil
  /** places where a value meets a (has ...) type: value type, place type, hole, code, position, depth, whether `<-` */
  var coercions: List[(Ty, Ty, HoleRef, Core, Pos, Int, Boolean)] = Nil

  def preludeDecl(name: String): Option[Decl] =
    val t = if preludeTenv != null then preludeTenv else tenv
    t.get(name) match
      case Some(TDef.D(d)) => Some(d)
      case _ => None

  /** pass arguments one by one as long as the head's type is known. true if all were passed */
  def tryApp(app: PendingApp): Boolean = app.args match
    case Nil =>
      unifyAt(app.result, app.head, app.apos, "the result type of the function application does not match")
      true
    case (ta, p) :: rest =>
      def step(pt: Ty, r: Ty): Boolean =
        flowAt(pt, ta, p, "the argument type does not match")
        app.head = r
        app.args = rest
        tryApp(app)
      prune(app.head) match
        case _: TVar => false
        case TFun(pt, r) => step(pt, r)
        case TCon(d, targs) if d.isSum && app.internal =>
          if app.onMatch != null then { app.onMatch(); app.onMatch = null }
          unfold(d, targs, app.alevel) match
            case TFun(pt, r) => step(pt, r)
            case _ => Diag.internal("unfold")
        case t =>
          val taken = app.nargs - app.args.length
          if app.fname != null && taken > 0 then
            tErr(p, "E0547", s"`${app.fname}` takes $taken argument${if taken == 1 then "" else "s"}, but ${app.nargs} are given (its value with $taken is `${show(t)}`, not a function)")
          def isOp(n: String) = n.nonEmpty && n != "|>" && n.forall(c => "+-*/=<>!&|^%~".contains(c))
          app.argVars.find(_._1 == p.off).map(_._2) match
            case Some(op) if isOp(op) => tErr(p, "E0550", s"`$op` is written before its arguments: `$op a b`, not `a $op b`")
            case _ =>
              val get = t match
                case c: TCon if c.d.dns.isEmpty => c.d.dname match
                  case "List" | "Array" => Some(c.d.dname + ".get i x")
                  case "Map" => Some("Map.get key m")
                  case _ => None
                case _ => None
              get match
                case Some(g) => tErr(p, "E0551", s"a value of type `${show(t)}` is not a function (to get an element, write `$g`)")
                case None => tErr(p, "E0420", s"applying arguments to a value that is not a function (type `${show(t)}`)")

  /** end of inferring a definition: an undecided head is a function type */
  def resolveApps(): Unit =
    resolveAppsLoop()
    if dobinds.nonEmpty then { processDobinds(); resolveAppsLoop() }
    if coercions.nonEmpty then { processCoercions(); resolveAppsLoop() }
    checkSelfRefs()

  private def resolveAppsLoop(): Unit =
    var go = true
    while go do
      val blocked = pendingApps.filter(a => !tryApp(a))
      pendingApps = blocked
      blocked match
        case Nil => go = false
        case a :: _ =>
          (prune(a.head), a.args) match
            case (h: TVar, (_, p) :: _) =>
              unifyAt(h, new TFun(freshVar(a.alevel), freshVar(a.alevel)), p, "not a function")
            case _ => ()

  // ---- names referenced in an expression (not bound inside it) ----
  def freeNames(bound: List[String], e: E, acc0: List[String]): List[String] = e match
    case E.Var(n, _) =>
      if bound.contains(n) || n == "_" || n == "#coerce" || pctIndex(n).isDefined || hasPrefix(preludePrefix, n) || hasPrefix("#extern:", n) then acc0
      else n :: acc0
    case E.App(f, args, _) => args.foldLeft(freeNames(bound, f, acc0))((acc, a) => freeNames(bound, a, acc))
    case E.Lam(_, body, _) => freeNames(bound, body, acc0)
    case E.SLam(_, body, _) => freeNames(bound, body, acc0)
    case E.Bind(n, rhs, body, _) =>
      val b = n :: bound
      freeNames(b, body, freeNames(b, rhs, acc0))
    case E.LetRec(entries, body, _) =>
      val b = entries.map(_._1) ++ bound
      entries.foldLeft(freeNames(b, body, acc0))((acc, en) => freeNames(b, en._4, acc))
    case E.At(x, _, _) => freeNames(bound, x, acc0)
    case E.Sugar(_, items, _) =>
      items.foldLeft(acc0) {
        case (acc, (E.App(_, args, _), true)) => args.foldLeft(acc)((acc1, a) => freeNames(bound, a, acc1))
        case (acc, (x, _)) => freeNames(bound, x, acc)
      }
    case E.Case(v, arms, _) =>
      arms.foldLeft(freeNames(bound, v, acc0)) { (acc, a) =>
        val vs = a.pats.flatMap(E.patVarNames) ++ bound
        val acc1 = a.guard.map(g => freeNames(vs, g, acc)).getOrElse(acc)
        freeNames(vs, a.body, acc1)
      }
    case E.Destr(pat, rhs, body, _) => freeNames(E.patVarNames(pat) ++ bound, body, freeNames(bound, rhs, acc0))
    case _ => acc0

  /** A35: a binding may refer to itself only when its right side starts with `\`, a constructor application or a list literal */
  def selfRefOk(rhs: E): Boolean =
    def ctorName(n0: String) =
      val n = shownName(n0)
      val last = lastPart(n)
      last.nonEmpty && ((last(0) >= 'A' && last(0) <= 'Z') || (last.length > 1 && last(0) == '_' && last(1) >= 'A' && last(1) <= 'Z'))
    rhs match
      case _: E.Lam | _: E.SLam => true
      case E.App(E.Var(n, _), _, _) if ctorName(n) || n == preludePrefix + "#List.concat" => true
      case _ => freeNames(Nil, rhs, Nil).exists(n => hasPrefix("#d", n))

  def selfRefError(p: Pos, name: String): Nothing =
    if name.nonEmpty && name(0) == '#' then
      tErr(p, "E0531", "the right side of this destructuring refers to the names it binds, directly or through other bindings (only a right side starting with `\\`, a constructor application or a list literal can refer to itself)")
    else
      tErr(p, "E0530", s"`$name` refers to itself, directly or through other bindings, but its right side does not start with `\\`, a constructor application or a list literal")

  def checkSelfRefs(): Unit =
    selfChecks.reverse.foreach((p, name, rhs) => if !selfRefOk(rhs) then selfRefError(p, name))
    selfChecks = Nil

  /** Tarjan's strongly connected components, dependencies first */
  def sccs(nodes: List[Int], succ: Int => List[Int]): List[List[Int]] =
    val index = mutable.HashMap[Int, Int]()
    val low = mutable.HashMap[Int, Int]()
    val onStack = mutable.HashMap[Int, Boolean]()
    var stack = List.empty[Int]
    var counter = 0
    val out = mutable.ListBuffer[List[Int]]()
    def visit(v: Int): Unit =
      index(v) = counter
      low(v) = counter
      counter += 1
      stack = v :: stack
      onStack(v) = true
      succ(v).foreach { w =>
        if !index.contains(w) then { visit(w); low(v) = math.min(low(v), low(w)) }
        else if onStack.getOrElse(w, false) then low(v) = math.min(low(v), index(w))
      }
      if low(v) == index(v) then
        var comp = List.empty[Int]
        var go = true
        while go && stack.nonEmpty do
          val w = stack.head
          stack = stack.tail
          onStack(w) = false
          comp = w :: comp
          if w == v then go = false
        out += comp
    nodes.foreach(v => if !index.contains(v) then visit(v))
    out.toList

  def numLit(v: NumV): (Ty, Core) = v match
    case NumV.NNum(q) => (new TCon(dNum, Nil), Core.Lit(q))
    case NumV.NFloat(f) => (new TCon(dFloat, Nil), Core.Lit(new FloatV(f)))

  def isInt(q: Num): Boolean = q match
    case _: Small => true
    case r: Ratio => rana.platform.Platform.big.isOne(r.d)

  // ---- inference ----
  def infer(e: E): (Ty, Core) = e match
    case E.Var(name, p) => inferVar(name, p)
    case E.Num(v, _) => numLit(v)
    case E.Str(s, _) => (new TCon(dText, Nil), Core.Lit(new Text(s)))
    case E.App(E.Var("#dobind", _), List(x), _) => inferDobind(x)
    case E.App(E.Var("#coerce", _), List(x0), p) =>
      val (x, isBind) = x0 match
        case E.App(E.Var("#dobind", _), List(y), _) => (y, true)
        case x => (x, false)
      val (tx, cx) = infer(x)
      val u = freshVar(level)
      val h = new HoleRef
      coercions = (tx, u, h, cx, p, scope.length - 1, isBind) :: coercions
      (u, Core.Hole(h))
    case E.App(f, args, _) =>
      (f, args) match
        case (E.Var("^", _), List(_, E.Num(NumV.NNum(q), qp)))
            if !isInt(q) && !locallyBound("^") && ((resolveValue("^"), preludeValue("^")) match
              case (Some(a), Some(b)) => a == b
              case _ => false) =>
          warn(qp, "W0007", s"the exponent ${Num.show(q)} of `^` is not an integer (it is truncated to ${Num.show(Num.trunc(q))}; use `Math.pow` for approximate powers)")
        case _ => ()
      val (tf, cf) = infer(f)
      val params =
        if hasInfo.isEmpty then Nil
        else
          def split(t: Ty): List[Ty] = prune(t) match
            case TFun(a, b) => a :: split(b)
            case _ => Nil
          split(tf)
      val targs = args.zipWithIndex.map { (a0, i) =>
        val a = params.lift(i) match
          case Some(pt) if hasInside(pt) => coerceSites(a0)
          case _ => a0
        val (ta, ca) = infer(a)
        ((ta, a.pos), ca)
      }
      val internal = f match
        case E.Var(n, _) => n.nonEmpty && (n(0) == '#' || n(0) == '%') && !hasPrefix(preludePrefix, n) && !hasPrefix(rootPrefix, n)
        case _ => false
      val fname = f match
        case E.Var(n, _) if !internal => shownName(n)
        case _ => null
      val app = new PendingApp(tf, targs.map(_._1), freshVar(level), level, f.pos, internal, fname, args.length,
        args.collect { case E.Var(n, vp) => (vp.off, n) })
      val listLiteral = (f, args, targs) match
        case (E.Var(n, fp), List(x, _), List(((tx, _), _), ((trest, _), _))) if n == preludePrefix + "Cons" && fp.off == x.pos.off => Some((tx, trest))
        case _ => None
      val code = new HoleRef
      val argCodes = targs.map(_._2)
      code.target = Core.App(cf, argCodes, e.pos)
      if internal then app.onMatch = () => code.target = Core.Match(cf, argCodes, e.pos)
      val done =
        try tryApp(app)
        catch
          case err: Diag.Error if err.code == "E0403" && listLiteral.isDefined && err.pos.isDefined =>
            val (tx, trest) = listLiteral.get
            val names = new Names
            val elem = prune(trest) match
              case TCon(_, List(e1)) => e1
              case t => t
            (prune(elem), prune(tx)) match
              case (_: TFun, c: TCon) if c.d.isSum => throw err
              case (c: TCon, _: TFun) if c.d.isSum => throw err
              case _ => ()
            val se = show(elem, names)
            val sx = show(tx, names)
            tErr(err.pos.get, "E0548", s"the elements of a list must have the same type: this element has the type `$se`, but the one before it has the type `$sx`")
      if !done then pendingApps = app :: pendingApps
      (app.result, if internal then Core.Hole(code) else code.target)
    case E.Lam(types, body, _) =>
      val ps = types.map(convType(Some(defVm), _))
      val ids = ps.map(_ => freshId())
      pushFrame(Frame.FLam(ps, ids))
      val (tb, cb) = infer(body)
      popFrame()
      (funChain(ps, tb), Core.Lam(ids, cb))
    case E.SLam(n, body, _) =>
      val ps = List.fill(n)(freshVar(level): Ty)
      val ids = ps.map(_ => freshId())
      pushFrame(Frame.FSLam(ps, ids))
      val (tb, cb) = infer(body)
      popFrame()
      (funChain(ps, tb), Core.Lam(ids, cb))
    case E.Bind(name, rhs, body, p) => localDef(name, rhs, body, p, None)
    case E.LetRec(entries, body, p) => inferLetrec(entries, body, p)
    case E.At(x, ty, p) => inferAt(x, ty, p)
    case E.Handle(c, arms, p) => inferHandle(c, arms, p)
    case _ => Diag.internal(s"unexpanded sugar at ${e.pos}")

  def inferVar(name: String, p: Pos): (Ty, Core) =
    checkPct(name, p)
    if hasPrefix("#perform:", name) then
      name.split(":", 3) match
        case Array(_, n, key) =>
          val k = n.toInt
          val t = funChain(List.fill(k)(freshVar(level): Ty), freshVar(level))
          (t, Core.Perform(key, k))
        case _ => Diag.internal("perform")
    else
      if name == "_" then tErr(p, "E0441", "`_` is a reserved symbol and cannot be used as a value")
      if hasPrefix(preludePrefix, name) then inferEntry(preludeValue(dropPrefix(preludePrefix, name)), dropPrefix(preludePrefix, name), p)
      else if hasPrefix("#extern:", name) then inferExtern(dropPrefix("#extern:", name).toInt, p)
      else if hasPrefix("#s", name) && pctIndex("%" + dropPrefix("#s", name)).isDefined then
        val k = pctIndex("%" + dropPrefix("#s", name)).get
        scope.collectFirst { case Frame.FSLam(ts, ids) => (ts(k - 1), Core.Local(ids(k - 1), p)) }
          .getOrElse(Diag.internal("reference to an inserted argument"))
      else
        pctIndex(name) match
          case Some(k) =>
            scope.collectFirst { case Frame.FLam(ts, ids) => (ts, ids) } match
              case Some((ts, ids)) =>
                if k < 1 || k > ts.length then tErr(p, "E0442", s"there is no argument for `$name` (there are ${ts.length} arguments)")
                (ts(k - 1), Core.Local(ids(k - 1), p))
              case None => tErr(p, "E0443", s"`$name` cannot be used outside a lambda")
          case None =>
            val local: Option[(Ty, Core)] =
              if !locallyBound(name) then None
              else scope.iterator.map {
                case Frame.FBind(b) if b.bname == name =>
                  val t = if b.bscheme != null then openRows(instantiate(level, b.bscheme)._1) else b.mono
                  if Record.on && !inPrelude then Record.refs += ((p, name, RefTarget.TLocal(b.bpos), t))
                  Some((t, Core.Local(b.id, p)))
                case Frame.FGroup(frs) => frs.find(_.bname == name).map { b =>
                  if Record.on && !inPrelude then Record.refs += ((p, name, RefTarget.TLocal(b.bpos), b.mono))
                  (b.mono, Core.Local(b.id, p))
                }
                case _ => None
              }.collectFirst { case Some(r) => r }
            local match
              case Some(r) => r
              case None =>
                resolveValueFull(name, p) match
                  case Some((_, Some((f, q)))) if privateViolation(f, q, name) =>
                    tErr(p, "E0445", s"`${if hasPrefix(rootPrefix, name) then dropPrefix(rootPrefix, name) else name}` is a private name (it starts with `_`) and cannot be referenced from outside the namespace `${f.npath.mkString(".")}`")
                  case r =>
                    val res = inferEntry(r.map(_._1), name, p, user = true)
                    if Record.on && !inPrelude then
                      val tg = r match
                        case Some((_, Some((f, _)))) => RefTarget.TGlobal(fullName(f.npath, lastPart(name)))
                        case _ => RefTarget.TPrelude(name)
                      Record.refs += ((p, name, tg, res._1))
                    res

  def inferEntry(entry: Option[Entry], name: String, p: Pos, user: Boolean = false): (Ty, Core) = entry match
    case Some(Entry.EPending) => Diag.internal(s"`$name` is not inferred yet")
    case Some(Entry.EAnn(sch)) =>
      val (t, _, _) = instantiate(level, sch)
      (openRows(t), Core.Lit(Num.zero))
    case Some(Entry.EDef(g)) =>
      val (t0, cons, _) = instantiate(level, g.gsch)
      val t = openRows(t0)
      if cons.isEmpty then (t, Core.Global(g.slot, p))
      else (t, Core.App(Core.Global(g.slot, p), cons.map((gr, ct) => Core.Hole(addPh(gr, ct, p).hole)), p))
    case Some(Entry.ESelf(s)) =>
      val ph = newPh(null, s.stype, p, curDicts, scope.length - 1)
      s.refs = ph :: s.refs
      (s.stype, Core.Hole(ph.hole))
    case Some(Entry.EGroup(g)) =>
      val (t, _, _) = instantiate(level, g.gscheme)
      (t, Core.Hole(addPh(g, t, p).hole))
    case Some(Entry.ETent(tn)) =>
      val (t, _, _) = instantiate(level, tn.tgroup.gscheme)
      val ph = addPh(tn.tgroup, t, p)
      tn.occ = ph :: tn.occ
      (t, Core.Hole(ph.hole))
    case None =>
      val hidden = user && hiddenInitial(name)
      (if hidden then None else PrimSigs.table.get(name)) match
        case Some((sig, _)) => (openRows(primType(name, sig)), Core.Prim(name, p))
        case None =>
          val key = if hasPrefix(rootPrefix, name) then dropPrefix(rootPrefix, name) else name
          def suffix(x: String) = x == key || x.endsWith("." + key)
          if user && ds.uncommonFields.exists(suffix) then
            tErr(p, "E0446", s"there is no accessor `$name` (it is not created because the field is not shared by all constructors; use `case`)")
          val shown = if hasPrefix(preludePrefix, key) then dropPrefix(preludePrefix, key) else key
          (if user then removedName(shown) else None) match
            case Some(r) => tErr(p, "E0562", s"`$shown` is not part of Ranuncula 0.16 ($r)")
            case None =>
              (if user then foreignHint(shown) else None) match
                case Some(h) => tErr(p, "E0546", s"the name `$shown` is not defined ($h)")
                case None =>
                  (if user then similarName(shown) else None) match
                    case Some(s) => tErr(p, "E0553", s"the name `$shown` is not defined (did you mean `$s`?)")
                    case None => tErr(p, "E0447", s"the name `$shown` is not defined")

  /** `x <- e` in do: a Result in an Eff do is a Fail operation (A43-8), decided when the definition's types are known */
  def inferDobind(x: E): (Ty, Core) =
    val (tx, cx) = infer(x)
    prune(tx) match
      case TCon(d, List(_, _)) if preludeDecl("Result").exists(_ eq d) =>
        val out = freshVar(level)
        val h = new HoleRef
        dobinds = (out, tx, h, cx, x.pos) :: dobinds
        (out, Core.Hole(h))
      case _: TVar =>
        val out = freshVar(level)
        val h = new HoleRef
        dobinds = (out, tx, h, cx, x.pos) :: dobinds
        (out, Core.Hole(h))
      case _ => (tx, cx)

  def processDobinds(): Unit =
    val result = preludeDecl("Result").getOrElse(Diag.internal("Result"))
    def head(t: Ty): Ty = prune(t) match
      case TApp(f, _) => head(f)
      case t => t
    def resolveOne(out: Ty, tx: Ty, h: HoleRef, cx: Core, p: Pos): Unit =
      prune(tx) match
        case TCon(d, List(err, a)) if d eq result =>
          head(out) match
            case _: TVar => unifyAt(out, new TCon(dEff, List(freshVar(level), a)), p, "the lines of `do` have different types")
            case _ => ()
          if isEffType(out) then
            val (tf, cf) = infer(E.Var(preludePrefix + "Fail.from-result", p))
            unifyAt(tf, new TFun(new TCon(result, List(err, a)), out), p, "`<-` on a Result in an Eff `do`: the failure type differs from the other `Fail` of the `do`")
            h.target = Core.App(cf, List(cx), p)
          else
            unifyAt(out, new TCon(result, List(err, a)), p, "the lines of `do` have different types")
            h.target = cx
        case _ =>
          unifyAt(out, tx, p, "the lines of `do` have different types")
          h.target = cx
    var remaining = dobinds.reverse
    dobinds = Nil
    var progress = true
    while progress && remaining.nonEmpty do
      progress = false
      val next = mutable.ListBuffer[(Ty, Ty, HoleRef, Core, Pos)]()
      remaining.foreach { item =>
        val (out, tx, h, cx, p) = item
        if prune(tx).isInstanceOf[TVar] then next += item
        else { resolveOne(out, tx, h, cx, p); progress = true }
      }
      remaining = next.toList
      if progress then resolveAppsLoop()
    remaining.foreach { (out, tx, h, cx, p) =>
      resolveOne(out, tx, h, cx, p)
      resolveAppsLoop()
    }

  /** handle c | E.op pats -> body ... */
  def inferHandle(c: E, arms: List[rana.front.FHArm], p0: Pos): (Ty, Core) =
    val (tc, cc) = infer(c)
    val opArms = arms.filter(_.op != "pure")
    val pureArm = arms.find(_.op == "pure")
    val resolved = opArms.map { a =>
      def notOp() = tErr(a.opPos, "E0543", s"`${a.op}` is not an operation of an effect")
      def schemeType(e: Entry): Ty = e match
        case Entry.EAnn(s) => instantiate(level, s)._1
        case Entry.EDef(g) => instantiate(level, g.gsch)._1
        case _ => notOp()
      val (key, t) = resolveValueFull(a.op, a.opPos) match
        case Some((e, Some((f, _)))) =>
          val key = fullName(f.npath, lastPart(a.op))
          if !ds.opKeys.contains(key) then notOp()
          (key, schemeType(e))
        case Some((e, None)) =>
          val key = if hasPrefix(preludePrefix, a.op) then dropPrefix(preludePrefix, a.op) else a.op
          if !ds.opKeys.contains(key) then notOp()
          (key, schemeType(e))
        case None =>
          val key = if hasPrefix(preludePrefix, a.op) then dropPrefix(preludePrefix, a.op) else a.op
          PrimSigs.table.get(key) match
            case Some((sig, _)) if PrimSigs.ioActions(key) && !hiddenInitial(key) => (key, primType(key, sig))
            case _ => notOp()
      val isIoOp = !ds.opKeys.contains(key) && PrimSigs.ioActions(key)
      val ekey = key.substring(0, key.lastIndexOf('.'))
      def peel(t: Ty): (List[Ty], Ty) = prune(t) match
        case TFun(x, y) => val (ps, r) = peel(y); (x :: ps, r)
        case r => (Nil, r)
      val (args, res) = peel(t)
      prune(res) match
        case TCon(d, List(row, r)) if d eq dEff =>
          def mine(l: Ty) = prune(l) match
            case c: TCon => if isIoOp then c.d eq dIoEff else c.d.dname == ekey
            case _ => false
          rowItems(row)._1.filter(mine) match
            case l :: _ =>
              prune(l) match
                case TCon(e, eargs) =>
                  val keep = eargs.flatMap(freeVars)
                  val rig = mutable.ListBuffer[(TVar, Ty)]()
                  val f: Ty => Ty = {
                    case v: TVar if !keep.exists(_ eq v) =>
                      rig.find(_._1 eq v) match
                        case Some((_, r1)) => r1
                        case None =>
                          val r1 = newRigid(if v.hint == null then "a" else v.hint)
                          rig += ((v, r1))
                          r1
                    case _ => null
                  }
                  (a, key, e, eargs, args.map(copyType(_)(f)), copyType(r)(f))
                case _ => Diag.internal("operation label")
            case Nil => Diag.internal("operation row")
        case _ => tErr(a.opPos, "E0543", s"`${a.op}` is not an operation of an effect")
    }
    val effects = mutable.ListBuffer[(Decl, List[Ty])]()
    resolved.foreach { (a, _, e, eargs, _, _) =>
      effects.find(_._1 eq e) match
        case Some((_, args0)) => args0.lazyZip(eargs).foreach((x, y) => unifyAt(x, y, a.opPos, "the arms of `handle` use the effect with different types"))
        case None => effects += ((e, eargs))
    }
    val rho = freshVar(level, "r")
    def allHandled(e: Decl): Boolean =
      (e ne dIoEff) && {
        val ekey = resolved.find(_._3 eq e) match
          case Some((_, k, _, _, _, _)) => k.substring(0, k.lastIndexOf('.'))
          case None => ""
        val ops = ds.effectOps.getOrElse(ekey, Nil)
        ops.forall(k => resolved.exists(_._2 == k))
      }
    val inRow = effects.toList.foldRight(rho: Ty)((ea, acc) => new TExt(new TCon(ea._1, ea._2), acc))
    val outRow = effects.toList.foldRight(rho: Ty)((ea, acc) => if allHandled(ea._1) then acc else new TExt(new TCon(ea._1, ea._2), acc))
    val a = freshVar(level)
    val b = freshVar(level)
    unifyAt(new TCon(dEff, List(inRow, a)), tc, c.pos, "the value given to `handle` is not a computation with the effects of its arms")
    if pureArm.isEmpty then unify(b, a)
    val out = new TCon(dEff, List(outRow, b))
    def armCode(fn: E, ps: List[Ty]): (Core, Boolean) = fn match
      case E.Lam(_, body, _) =>
        val ids = ps.map(_ => freshId())
        pushFrame(Frame.FLam(ps, ids))
        val (tb, cb) = infer(body)
        popFrame()
        val wrap =
          if isEffType(tb) then { unifyAt(out, tb, body.pos, "the arm of `handle` has a different type from the result of `handle`"); false }
          else { unifyAt(b, tb, body.pos, "the arm of `handle` has a different type from the result of `handle`"); true }
        (Core.Lam(ids, cb), wrap)
      case _ => Diag.internal("handle arm")
    val opCodes = resolved.map { (arm, key, _, _, args, r) =>
      val fnParams = arm.fn match
        case E.Lam(ts, _, _) => ts.length
        case _ => 0
      if fnParams - 1 != args.length then
        tErr(arm.opPos, "E0544", s"the operation `${arm.op}` takes ${args.length} arguments, but the arm has ${fnParams - 1} patterns")
      val (code, wrap) = armCode(arm.fn, args :+ new TFun(r, out))
      (key, code, wrap)
    }
    val pureCode = pureArm.map(arm => armCode(arm.fn, List(a)))
    (out, Core.Handle(cc, opCodes, pureCode, p0))

  /** the entry of a name for `@`: not a local binding */
  def groupEntry(name: String, p: Pos): Option[Entry] =
    if locallyBound(name) then None
    else if hasPrefix(preludePrefix, name) then preludeValue(dropPrefix(preludePrefix, name))
    else resolveValueFull(name, p).map(_._1)

  /** name @Type: fix the hole of the name's declaration to Type */
  def inferAt(e0: E, ty: E, p: Pos): (Ty, Core) =
    def chain(e: E, acc: List[E]): (E, List[E]) = e match
      case E.At(e1, t, _) => chain(e1, t :: acc)
      case _ => (e, acc)
    val (e, tys) = chain(e0, List(ty))
    e match
      case E.Var(name, vp) =>
        val (g, occ) = groupEntry(name, vp) match
          case Some(Entry.EGroup(g)) => (g, None)
          case Some(Entry.ETent(tn)) => (tn.tgroup, Some(tn))
          case _ => tErr(p, "E0422", s"`@` can only follow a name with per-type implementations (`$name` is not one)")
        val (t, _, mapping) = instantiate(level, g.gscheme)
        genVarsOf(g.gscheme.sty).filter(isHoleVar) match
          case Nil => tErr(p, "E0422", s"`@` can only follow a name with per-type implementations (`$name` is not one)")
          case hs =>
            if hs.length != tys.length then
              tErr(p, "E0564", s"`$name` has ${hs.length} kinds of holes, so write a type after `@` for each of them, or none (`$name ${hs.indices.map(i => s"@T${i + 1}").mkString(" ")}`)")
            hs.lazyZip(tys).foreach { (h, ty1) =>
              val at = convAtType(ty1)
              unifyAt(mapping.find(_._1 eq h).get._2, at, p, s"the type after `@` does not fit the declaration of `$name`")
            }
        val ph = addPh(g, t, vp)
        occ.foreach(tn => tn.occ = ph :: tn.occ)
        (t, Core.Hole(ph.hole))
      case _ => tErr(p, "E0423", "`@` must follow a name")

  def convAtType(ty: E): Ty =
    ty match
      case E.Var(n, p) if !isTypeName(n) => tErr(p, "E0424", s"`@` takes a type, not the type variable `$n`")
      case E.App(E.Var(n, p), _, _) if !isTypeName(n) => tErr(p, "E0424", s"`@` takes a type, not the type variable `$n`")
      case _ => ()
    convType(Some(defVm), ty, partial = true)

  /** a { } block: bindings see each other regardless of order; they are not generalized */
  def inferLetrec(entries: List[(String, Pos, Option[E], E)], body: E, p: Pos): (Ty, Core) =
    entries.foreach((n, np, _, _) => if !locallyBound(n) then warnHides(n, np))
    val outer = level
    setLevel(outer + 1)
    val frs = entries.map { (n, np, ann, _) =>
      val mono = ann match
        case Some(a) => convType(Some(defVm), a)
        case None => freshVar(level)
      if Record.on && !inPrelude && n.nonEmpty && n(0) != '#' then Record.locals += ((np, n, mono))
      new BindFrame(n, np, mono, freshId())
    }.toArray
    pushBindFrame(Frame.FGroup(frs))
    val cs = entries.zipWithIndex.map { case ((n, _, ann, rhs), j) =>
      val (t, c) = infer(rhs)
      val mono = frs(j).mono
      ann match
        case Some(_) => checkAt(mono, t, rhs.pos, s"the type of the definition of `$n` does not match its annotation")
        case None => unifyAt(mono, t, rhs.pos, s"the types of the uses of `$n` do not match")
      c
    }
    setLevel(outer)
    val names = entries.map(_._1)
    val arr = entries.toArray
    def succ(j: Int): List[Int] =
      freeNames(Nil, arr(j)._4, Nil).flatMap(n => names.indexOf(n) match { case -1 => None; case k => Some(k) })
    sccs(arr.indices.toList, succ).foreach { comp =>
      val cyclic = comp match
        case List(j) => succ(j).contains(j)
        case _ => true
      if cyclic then comp.foreach(j => selfChecks = (arr(j)._2, arr(j)._1, arr(j)._4) :: selfChecks)
    }
    val (tb, cb) = infer(body)
    popBindFrame()
    (tb, Core.Let(frs.toList.map(_.id).zip(cs), cb))

  def localDef(name: String, rhs: E, body: E, p: Pos, ann: Option[Ty]): (Ty, Core) =
    if !inPrelude && name.contains('.') && !(name.nonEmpty && name(0) == '#') then
      tErr(p, "E0449", s"the binding name `$name` must not contain `.`")
    if !locallyBound(name) then warnHides(name, p)
    val outer = level
    setLevel(outer + 1)
    val mono = ann.getOrElse(freshVar(level))
    val fr = new BindFrame(name, p, mono, freshId())
    pushBindFrame(Frame.FBind(fr))
    if Record.on && !inPrelude && name.nonEmpty && name(0) != '#' then Record.locals += ((p, name, mono))
    val (t, crhs) = infer(rhs)
    setLevel(outer)
    unifyAt(mono, t, rhs.pos, s"the types of the uses of `$name` do not match")
    val (tb, cb) = infer(body)
    popBindFrame()
    (tb, Core.Let(List(fr.id -> crhs), cb))

  // ---- A61: values of (has ...) types ----
  def coerceMismatch(u: Ty, t: Ty, p: Pos): Unit = flowAt(u, t, p, "the value does not fit the type written in the annotation")

  def coerce(t0: Ty, u0: Ty, c: Core, p: Pos, dep: Int): Core =
    val t = prune(t0)
    val u = prune(u0)
    (t, u) match
      case _ if !hasInside(u) => coerceMismatch(u, t, p); c
      case (_: TVar, _) => coerceMismatch(u, t, p); c
      case _ if sameType(t, u) => c
      case (TCon(d1, Nil), TCon(d2, Nil)) if isHasDecl(d1) && isHasDecl(d2) =>
        val gs1 = hasGroups(d1)
        val idx = hasGroups(d2).map { g =>
          val i = gs1.indexWhere(_ eq g)
          if i < 0 then tErr(p, "E0559", s"a value of the type `${d1.dname}` cannot be used as `${d2.dname}`: it has no `${g.gname}`")
          i + 1
        }
        Core.App(Core.Prim("#has-narrow:" + idx.mkString(","), p), List(c), p)
      case (_, TCon(d, Nil)) if isHasDecl(d) =>
        val impls = hasGroups(d).map { g =>
          val (gt, _, mapping) = instantiate(level, g.gscheme)
          mapping.find((v, _) => isHoleVar(v)).foreach((_, hv) => unify(hv, t))
          val ph = newPh(g, gt, p, curDicts, dep)
          ph.packing = (d.dname, t)
          pending = ph :: pending
          Core.Hole(ph.hole)
        }
        Core.App(Core.Prim(s"#has-pack:${impls.length + 1}", p), c :: impls, p)
      case (TCon(d1, _), TCon(d2, _)) if d1 eq d2 =>
        def decl(n: String) = preludeDecl(n).exists(_ eq d1)
        def via(helper: String, ty: Ty = null): Core =
          val g = preludeValue(helper) match
            case Some(Entry.EDef(g)) => g
            case _ => Diag.internal("missing " + helper)
          val ht = if ty != null then ty else instantiate(level, g.gsch)._1
          def split(t1: Ty): (List[Ty], Ty) = prune(t1) match
            case TFun(a, b) => val (ps, r) = split(b); (a :: ps, r)
            case r => (Nil, r)
          val (ps, r) = split(ht)
          val fs = ps.init
          val tv = ps.last
          coerceMismatch(tv, t, p)
          coerceMismatch(r, u, p)
          val fcodes = fs.map { f =>
            prune(f) match
              case TFun(a, b) =>
                val id = freshId()
                Core.Lam(List(id), coerce(a, b, Core.Local(id, p), p, dep + 1))
              case _ => Diag.internal("coerce")
          }
          Core.App(Core.Global(g.slot, p), fcodes :+ c, p)
        if decl("List") then via("#has-list")
        else if decl("Maybe") then via("#has-maybe")
        else if decl("Result") then via("#has-result")
        else if decl("Pair") then via("#has-pair")
        else if d1 eq dArray then via("#has-array")
        else if d1 eq dMap then via("#has-map")
        else if d1 eq dEff then
          (t, u) match
            case (TCon(_, List(trow, _)), TCon(_, List(urow, _))) =>
              val fail = preludeDecl("Fail")
              def failOf(r: Ty) = rowItems(r)._1.collectFirst { case l if (prune(l) match { case TCon(fd, List(_)) => fail.exists(_ eq fd); case _ => false }) => prune(l).asInstanceOf[TCon].args.head }
              val tOpen = prune(rowItems(trow)._2).isInstanceOf[TVar]
              failOf(urow) match
                case Some(x) if hasInside(x) && (failOf(trow).isDefined || tOpen) =>
                  val fd = fail.get
                  def v() = freshVar(level)
                  val (e1, f1, a1, b1, r1) = (v(), v(), v(), v(), v())
                  val ty = funChain(List(new TFun(e1, f1), new TFun(a1, b1), new TCon(dEff, List(new TExt(new TCon(fd, List(e1)), r1), a1))),
                    new TCon(dEff, List(new TExt(new TCon(fd, List(f1)), r1), b1)))
                  via("#has-eff", ty)
                case _ => via("#has-eff-map")
            case _ => coerceMismatch(u, t, p); c
        else { coerceMismatch(u, t, p); c }
      case _ => coerceMismatch(u, t, p); c

  def processCoercions(): Unit =
    val l = coercions.reverse
    coercions = Nil
    l.foreach { (t0, u, h, c0, p, dep, isBind) =>
      val result = preludeDecl("Result")
      val (t, c) = prune(t0) match
        case TCon(d, List(err, a)) if isBind && result.exists(_ eq d) =>
          def head(t1: Ty): Ty = prune(t1) match
            case TApp(f, _) => head(f)
            case t1 => t1
          head(u) match
            case _: TVar => unifyAt(u, new TCon(dEff, List(freshVar(level), freshVar(level))), p, "the lines of `do` have different types")
            case _ => ()
          if isEffType(u) then
            val g = preludeValue("Fail.from-result") match
              case Some(Entry.EDef(g)) => g
              case _ => Diag.internal("Fail.from-result")
            val (ft, _, _) = instantiate(level, g.gsch)
            val out = freshVar(level)
            unifyAt(ft, new TFun(new TCon(d, List(err, a)), out), p, "`<-` on a Result in an Eff `do`")
            (openRows(out), Core.App(Core.Global(g.slot, p), List(c0), p))
          else (t0, c0)
        case _ => (t0, c0)
      h.target = coerce(t, u, c, p, dep)
    }

  // ---- extern (reference "Extensions") ----
  private[rana] val externCache = mutable.HashMap[Int, (Ty, Core)]()

  def inferExtern(k: Int, p: Pos): (Ty, Core) =
    externCache.getOrElseUpdate(k, {
      val (tyE, file, fname, full, epos) = ds.externs(k)
      val vm = new VarMap(1)
      val t = convType(Some(vm), tyE)
      if vm.order.nonEmpty then tErr(epos, "E0433", "`extern`: the type must be concrete (no type variables)")
      def peel(t1: Ty): (List[Ty], Ty) = prune(t1) match
        case TFun(a, b) => val (ps, r) = peel(b); (a :: ps, r)
        case r => (Nil, r)
      val (params, ret0) = peel(t)
      val (io, ret) = prune(ret0) match
        case TCon(d, List(row, r)) if d eq dEff =>
          rowItems(row) match
            case (List(l), tail) if (prune(l) match { case c: TCon => c.d eq dIoEff; case _ => false }) && (prune(tail) eq TEmpty) => (true, r)
            case _ => tErr(epos, "E0539", "`extern`: a function with effects is declared with the type `Eff {Io} a`")
        case r => (false, r)
      if params.isEmpty && !io then tErr(epos, "E0434", "`extern`: the type must be a function type or a non-function `Io a`")
      val xs = params.map(xtyOf(epos, _))
      val xr = xtyOf(epos, ret)
      val path = Platform.join(Extern.baseDir, file)
      val w = Extern.loadModule(file, path) match
        case Right(w) => w
        case Left((code, msg)) => tErr(epos, code, "`extern`: " + msg)
      w.imports.find(_._1 != "wasi_snapshot_preview1").foreach { (mn, n) =>
        tErr(epos, "E0435", s"`extern`: the module `$file` imports `$mn.$n`, which cannot be provided (only WASI 0.1 imports are provided)")
      }
      if w.imports.nonEmpty && !io then
        tErr(epos, "E0436", s"`extern`: the module `$file` has imports, so `$full` must be declared with an Io return type")
      List(fname, "alloc").foreach { f =>
        if !w.exports.contains(f) then tErr(epos, "E0437", s"`extern`: the module `$file` does not export the function `$f`")
      }
      val key = s"#extern:$k"
      externSpecs(key) = ExternSpec(w, file, full, fname, xs, xr, io, path)
      (t, Core.Prim(key, p))
    })

  /** the extern functions of the program, by their built-in name */
  val externSpecs = mutable.LinkedHashMap[String, ExternSpec]()

  /** a passable type (Num, Bytes, Float, Text, types defined with `type`) as a passing-format type */
  private def xtyOf(p: Pos, t0: Ty): XTy =
    val seen = mutable.HashMap[String, XSumT]()
    def go(depth: Int, t1: Ty): XTy =
      if depth > 200 then tErr(p, "E0431", "`extern`: the type is nested too deeply")
      prune(t1) match
        case TCon(d, Nil) if d eq dNum => XTy.XNum
        case TCon(d, Nil) if d eq dFloat => XTy.XFloat
        case TCon(d, Nil) if d eq dText => XTy.XText
        case TCon(d, Nil) if d eq dBytes => XTy.XBytes
        case t @ TCon(d, args) if d.isSum =>
          val key = show(t)
          seen.get(key) match
            case Some(s) => XTy.XSum(s)
            case None =>
              val s = new XSumT(key)
              seen(key) = s
              s.infos = ctorInfosOf(d).toArray
              s.ctors = d.ctors.map(_.map(f => go(depth + 1, substParams(f, args)))).toArray
              XTy.XSum(s)
        case t => tErr(p, "E0432", s"`extern`: only Num, Bytes, Float, Text and types defined with `type` can be passed (`${show(t)}` cannot)")
    go(0, t0)
