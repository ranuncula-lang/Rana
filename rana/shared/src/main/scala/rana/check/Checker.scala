package rana.check

import rana.{Diag, Pos, Source}
import rana.core.{Core, CtorInfo, GlobalDef, Program}
import rana.front.{Desugar, E, XItem, XNs}
import rana.front.XItem.*
import rana.check.Types.*
import scala.collection.mutable

/** The type checker (a port of Rana's checker.ml): Hindley-Milner inference with levels, per-type implementations
  * chosen by type (dictionary passing where type variables remain), effect rows, and the translation into the core
  * language. The prelude is checked first, then the namespaces of the program. */
final class Checker(val ds: Desugar) extends CheckBase with Infer with Solve with Expand:

  // ---- constructors: their run-time form ----
  private val ctorInfos = mutable.HashMap[String, CtorInfo]()     // constructor key (as in ctorTbl) -> info
  val preludeCtors = mutable.HashMap[String, CtorInfo]()
  private[rana] def ctorInfosList: List[(String, CtorInfo)] = ctorInfos.toList
  private[rana] def ctorInfosList_=(l: List[(String, CtorInfo)]): Unit = ctorInfos ++= l

  private def ctorInfo(c: CtorEntry): CtorInfo =
    ctorInfos.getOrElseUpdate(c.full, {
      val strict = c.tinfo.strict.lift(c.index).getOrElse(Nil)
      CtorInfo(c.full, c.tinfo.full, c.index, c.arity, c.fields, strict)
    })

  /** the code of a constructor: a constant or a function; strict fields are evaluated first */
  private def ctorCode(c: CtorEntry, p: Pos): Core =
    val ci = ctorInfo(c)
    if !ci.anyStrict then Core.Con(ci, p)
    else
      val ids = (1 to ci.arity).map(_ => freshId()).toList
      val made: Core = Core.App(Core.Con(ci, p), ids.map(Core.Local(_, p)), p)
      Core.Lam(ids, ids.zip(ci.strict).foldRight(made) { case ((id, s), acc) =>
        if s then Core.App(Core.Prim("#strict", p), List(Core.Local(id, p), acc), p) else acc
      })

  def ctorInfosOf(d: Decl): List[CtorInfo] =
    ds.sumTable.get(d.dname).toList.flatMap(_.ctors.map(c => ctorInfo(ctorTbl(c._1))))

  private def registerPreludeCtors(): Unit =
    ctorTbl.values.foreach(c => if c.tinfo.path.isEmpty then preludeCtors(c.short) = ctorInfo(c))

  // ==== the prelude: the binding sequence in order ====
  def checkPrelude(items: List[XItem]): Unit =
    effectDecls = List(dIoEff)
    buildCtorTbl()
    registerPreludeCtors()
    val anns = mutable.HashMap[String, (Scheme, List[rana.syntax.Where])]()
    val waiting = mutable.LinkedHashMap[String, List[XItem]]()
    def item(x: XItem): Unit = x match
      case XType(n, rhs, _) => defineType(n, rhs)
      case XDecl(n, ty, p) =>
        val a = declarationScheme(ty, p)
        globals(n) = Entry.EGroup(new Group(n, a, null, None))
        waiting.remove(n).foreach(_.reverse.foreach(item))
      case XAnn(n, ty, _, cons) => anns(n) = (annotationScheme(ty), cons)
      case XDef(n, rhs0, p) =>
        val rhs = nexp(Nil, rhs0)
        anns.get(n) match
          case Some((a, cons)) =>
            val slot = newSlot("prelude:" + n)
            val cc = ctorTbl.get(n).filter(_.tinfo.path.isEmpty).map(ctorCode(_, p)).orNull
            inferPoly(n, n, a, rhs, slot, e => globals(n) = e, declared = cons, ctorCode = cc)
          case None => processPlain(n, rhs)
      case XImpl(n, ty, rhs, p, derived) =>
        globals.get(n) match
          case Some(Entry.EGroup(g)) => preludeInstances(g, List((nexp(Nil, rhs), p, implType(g, ty, p), derived.isDefined)))
          case None if derived.isDefined => waiting(n) = x :: waiting.getOrElse(n, Nil)
          case _ => tErr(p, "E0477", s"`$n` is not a name with per-type implementations (declare it with a hole, like `$n: _a -> Text`)")
      case XEffect(n, k, p) => defineEffect(n, k, p)
      case XSub(_) | XDeprecated(_, _, _) => ()
    items.foreach(item)
    if waiting.nonEmpty then Diag.internal("a derived implementation has no declaration in the prelude: " + waiting.keys.mkString(" "))
    inPrelude = false
    preludeGlobals = globals.clone()
    preludeTenv = tenv

  private def preludeInstances(group: Group, defs: List[(E, Pos, Ty, Boolean)]): Unit =
    val insts = defs.map { (rhs, p, itype, derived) =>
      val inst = newInstance(group, itype, newSlot(group.gname + " @" + show(itype)), derived)
      overlapCheck(group.gname, group.insts, itype, p)
      group.insts = group.insts :+ inst
      (inst, rhs)
    }
    globals(group.gname) = Entry.EGroup(group)
    insts.foreach((inst, rhs) => inferInstance(inst, rhs, s"the type of the implementation of `${group.gname}` does not match"))
    setLevel(1)
    insts.foreach((inst, _) => finalizeInstance(inst))
    setLevel(0)

  // ==== user programs ====
  private final class Plain(val name: String, val rhs: E, val pos: Pos, val ns: Ns, val slot: String, val id: Int, val ctor: Core):
    var gdef: GDef = null
    var gen = false
  private final class Poly(val name: String, val ann: Scheme, val cons: List[rana.syntax.Where], val rhs: E, val ns: Ns, val slot: String, val ctor: Core):
    var gdef: GDef = null
    var gen = false
  private final class InstItem(val rhs: E, val ns: Ns, val inst: Instance, val name: String)

  private enum Item:
    case IPlain(p: Plain)
    case IPoly(p: Poly)
    case IInst(i: InstItem)
    case IDecl(g: Group)

  private def headNs(t: Ty): Option[List[String]] = prune(t) match
    case c: TCon => c.d.dns
    case _ => None

  private def consText(s: Scheme): String =
    val names = new Names
    show(s.sty, names)
    s.cons.map((g, ct) => g.gname + ": " + show(ct, names)).mkString(", ")

  /** the result: the entry's slot and type, and the code that prints a non-Io entry with inspect */
  final case class Result(entry: Option[(String, Pos)], inspectSlot: Option[String], server: Boolean = false)

  /** for the check command: names and their types, in written order */
  val report = mutable.ListBuffer[(String, String)]()
  /** for the test command: the slots of user definitions of type Test, in written order */
  val tests = mutable.ListBuffer[(String, String)]()

  /** the type of a name of the prelude, as `rana check` shows types */
  def preludeType(name: String): Option[String] =
    if preludeGlobals == null then None
    else preludeGlobals.get(name) match
      case Some(Entry.EDef(g)) => Some(schemeText(g.gsch))
      case Some(Entry.EGroup(g)) => Some(schemeText(g.gscheme))
      case Some(Entry.EAnn(s)) => Some(schemeText(s))
      case _ => None

  def schemeText(s: Scheme): String =
    val names = new Names
    val t = show(s.sty, names)
    if s.cons.isEmpty then t
    else t + "   ;; required implementations: " + s.cons.map((g, ct) => g.gname + ": " + show(ct, names)).mkString(", ")

  def checkSources(nss: List[XNs], entry: Option[(String, Pos)], needMain: Boolean = true): Result =
    inPrelude = false
    resetHas()
    val condRhs = mutable.ListBuffer[E]()
    val conditional = mutable.ListBuffer[(Instance, Group)]()
    buildCtorTbl()
    nsNames.clear()
    // ---- the tree of namespaces ----
    val nsList = mutable.ListBuffer[(Ns, XNs)]()
    def build(parent: Ns, x: XNs): Unit =
      if ds.coreTypeNames.contains(x.name) then
        tErr(x.pos, "E0508", s"`${x.name}` is a core type of the language and cannot be the name of a namespace")
      if parent.nchildren.contains(x.name) then tErr(x.pos, "E0454", s"there are two namespaces named `${x.path.mkString(".")}`")
      val ns = new Ns(x.path, parent)
      parent.nchildren(x.name) = ns
      nsList += ((ns, x))
      x.items.foreach {
        case XSub(c) => build(ns, c)
        case _ => ()
      }
    nss.foreach(build(root, _))
    nss.foreach { x =>
      if Desugar.initialNamespaces.contains(x.name) then
        warn(x.pos, "W0005", s"the namespace `${x.name}` hides the namespace `${x.name}` of the initial environment (`${x.name}.x` refers to names in this namespace)")
    }
    def valueNames(x: XNs): List[(String, Pos)] = x.items.collect {
      case XDef(n, _, p) => (n, p)
      case XDecl(n, _, p) => (n, p)
    }
    if Record.on then
      nsList.foreach((ns, x) => valueNames(x).foreach((n, p) => if n(0) != '#' then Record.defs += ((fullName(ns.npath, n), p))))
    // ---- type definitions: all registered first so they can refer to each other ----
    val sums = mutable.ListBuffer[(Ns, Decl, Int, E)]()
    nsList.foreach { (ns, x) =>
      x.items.foreach {
        case XType(n, rhs, p) =>
          if reservedTypes.contains(n) then tErr(p, "E0415", s"`$n` is a core type of the language and cannot be defined")
          if hidesPreludeType(n) then warn(p, "W0003", s"the type `$n` hides the type `$n` of the initial environment (the name refers to this definition)")
          if ns.ntypes.contains(n) then tErr(p, "E0419", s"the type `$n` is defined twice in the same namespace")
          if Record.on then Record.defs += ((fullName(ns.npath, n), p))
          val (k, body) = rhs match
            case E.Lam(ps, b, _) => (ps.length, b)
            case _ => (0, rhs)
          (body match { case E.App(f, _, _) => f; case b => b }) match
            case E.Var("Sum", _) =>
              val d = new Decl(fullName(ns.npath, n), k, true, Some(ns.npath))
              d.cnames = ds.sumTable.get(fullName(ns.npath, n)).map(_.ctors.map(c => lastPart(c._1))).getOrElse(Nil)
              ns.ntypes(n) = TEntry.TDone(TDef.D(d))
              sums += ((ns, d, k, body))
            case _ => ns.ntypes(n) = TEntry.TAlias(new AliasDef(k, body, ns))
        case XEffect(n, k, p) =>
          if reservedTypes.contains(n) then tErr(p, "E0415", s"`$n` is a core type of the language and cannot be defined")
          if ns.ntypes.contains(n) then tErr(p, "E0419", s"the type `$n` is defined twice in the same namespace")
          if Record.on then Record.defs += ((fullName(ns.npath, n), p))
          val d = new Decl(fullName(ns.npath, n), k, false, Some(ns.npath))
          effectDecls = d :: effectDecls
          ns.ntypes(n) = TEntry.TDone(TDef.D(d))
        case _ => ()
      }
      valueNames(x).foreach { (n, p) =>
        if hidesPreludeValue(n) && !nsNames((ns.npath, n)) then
          warn(p, "W0004", s"the name `$n` hides the name `$n` of the initial environment (the name refers to this definition)")
        nsNames += ((ns.npath, n))
      }
    }
    // ---- deprecated lines ----
    nsList.foreach { (ns, x) =>
      x.items.foreach {
        case XDeprecated(n, p, desc) =>
          if deprecated.contains((ns.npath, n)) then tErr(p, "E0456", s"`$n` is marked `deprecated` twice")
          deprecated((ns.npath, n)) = desc
        case _ => ()
      }
    }
    def outerEntry(ns: Ns, name: String): Option[Entry] =
      if ns.nparent != null && (ns.nparent ne root) then
        ns.nparent.ndefs.get(name).orElse(outerEntry(ns.nparent, name))
      else preludeValue(name)
    def baseGroup(g: Group) = if g.gparent != null then g.gparent else g
    // ---- declarations first, in every namespace ----
    nsList.foreach { (ns, x) =>
      curNs = ns
      x.items.foreach {
        case XDecl(n, ty, p) =>
          if ns.ndefs.contains(n) then tErr(p, "E0507", s"in the namespace `${ns.npath.mkString(".")}`, `$n` is declared twice")
          val a = declarationScheme(ty, p)
          outerEntry(ns, n) match
            case Some(Entry.EGroup(g)) if alphaEq(baseGroup(g).gscheme.sty, a.sty) =>
              tErr(p, "E0476", s"`$n`, a name with implementations, is already declared with the same type")
            case e => warnHidesEntry(n, p, e)
          ns.ndefs(n) = Entry.EGroup(new Group(fullName(ns.npath, n), a, null, Some(ns.npath)))
        case _ => ()
      }
    }
    sums.foreach { (ns, d, k, body) =>
      curNs = ns
      val ctors = body match
        case E.App(_, args, _) => args
        case _ => Nil
      d.ctors = ctors.map {
        case E.Var("Fields", _) => Nil
        case E.App(E.Var("Fields", _), fs, _) => fs.map(convType(None, _, nparams = Some(k)))
        case c => tErr(c.pos, "E0439", "invalid constructor")
      }
    }
    nsList.foreach { (ns, _) =>
      curNs = ns
      ns.ntypes.foreach {
        case (n, TEntry.TAlias(a)) => forceAlias(n, a, a.abody.pos)
        case _ => ()
      }
    }
    // ---- stage A: declarations, implementations, annotated and plain definitions ----
    var nextId = 0
    val userInsts = mutable.ListBuffer[Instance]()
    val nsItems = nsList.toList.map { (ns, x) =>
      curNs = ns
      val out = mutable.ListBuffer[Item]()
      val anns = mutable.HashMap[String, (Scheme, Pos, List[rana.syntax.Where])]()
      val defs = mutable.LinkedHashMap[String, (E, Pos)]()
      x.items.foreach {
        case XAnn(n, ty, p, cons) =>
          if anns.contains(n) then tErr(p, "E0440", s"`$n` has two type annotations")
          anns(n) = (annotationScheme(ty), p, cons)
        case XDef(n, rhs, p) =>
          ns.ndefs.get(n) match
            case Some(Entry.EGroup(_)) => tErr(p, "E0505", s"`$n` is declared with a hole, so write its implementations as `$n @Type: ...`")
            case _ => ()
          if defs.contains(n) then tErr(p, "E0453", s"in the namespace `${ns.npath.mkString(".")}`, `$n` is defined twice")
          defs(n) = (rhs, p)
        case _ => ()
      }
      anns.foreach { case (n, (_, p, _)) =>
        if !defs.contains(n) then
          tErr(p, "E0451", s"`$n` has a type annotation but no binding of its value (write the value as another binding `$n: ...`; a hole like `_a` in the type declares per-type implementations)")
      }
      def addInstance(n: String, g: Group, rhs: E, p: Pos, itype: Ty, derived: Boolean, isCond: Boolean): Unit =
        val ts =
          val m = mark()
          val (a, _, mapping) = instantiate(1, g.gscheme)
          val (b, _, _) = instantiate(1, new Scheme(itype))
          try unify(a, b) catch case _: UnifyFail => ()
          val hs = genVarsOf(g.gscheme.sty).filter(isHoleVar)
          val r = hs.flatMap(h => mapping.find(_._1 eq h).map(x => copyType(x._2)(_ => null)))
          rollback(m)
          r
        val orphan = !(g.gns.exists(dn => isPrefix(dn, ns.npath)) || ts.exists(t => headNs(t).exists(tn => isPrefix(tn, ns.npath))))
        if orphan then
          def paren(s: String) = if s.contains(' ') && s(0) != '(' && s(0) != '[' then "(" + s + ")" else s
          tErr(p, "E0506", s"orphan implementation: `$n @${ts.map(t => paren(show(t))).mkString(" @")}` must be written in the namespace that defines `${ts.map(show(_)).mkString("` or `")}`, or in the one that declares `$n` (or inside them)")
        overlapCheck(n, allInsts(g), itype, p)
        val inst = newInstance(g, itype, newSlot(n + " @" + show(itype)), derived)
        if isCond then conditional += ((inst, g))
        g.insts = g.insts :+ inst
        userInsts.prepend(inst)
        out += Item.IInst(new InstItem(rhs, ns, inst, n))
      x.items.foreach {
        case XDecl(n, _, _) =>
          ns.ndefs.get(n) match
            case Some(Entry.EGroup(g)) => out += Item.IDecl(g)
            case _ => ()
        case XImpl(n, ty, rhs0, p, derived) if n.contains('.') && !hasPrefix(preludePrefix, n) =>
          val shown = if hasPrefix(rootPrefix, n) then dropPrefix(rootPrefix, n) else n
          val g = resolveValueFull(n, p) match
            case Some((_, Some((f, q)))) if privateViolation(f, q, n) =>
              tErr(p, "E0445", s"`$shown` is a private name (it starts with `_`) and cannot be referenced from outside the namespace `${f.npath.mkString(".")}`")
            case Some((Entry.EGroup(g), _)) => baseGroup(g)
            case Some(_) => tErr(p, "E0477", s"`$shown` is not a name with per-type implementations (declare it with a hole, like `${lastPart(shown)}: _a -> Text`)")
            case None => tErr(p, "E0447", s"the name `$shown` is not defined")
          val isCond = ds.derivedCompare.contains(rhs0)
          addInstance(shown, g, nexp(Nil, rhs0), p, implType(g, ty, p), derived.isDefined, isCond)
        case XImpl(n, ty, rhs0, p, derived) =>
          val g = ns.ndefs.get(n) match
            case Some(Entry.EGroup(g)) => baseGroup(g)
            case _ => outerEntry(ns, n) match
              case Some(Entry.EGroup(g)) => baseGroup(g)
              case _ => tErr(p, "E0477", s"`$n` is not a name with per-type implementations (declare it with a hole, like `$n: _a -> Text`)")
          val isCond = ds.derivedCompare.contains(rhs0)
          addInstance(n, g, nexp(Nil, rhs0), p, implType(g, ty, p), derived.isDefined, isCond)
        case XDef(n, rhs, p) =>
          val rhs1 = anns.get(n) match
            case Some((a, _, _)) if hasInside(a.sty) => nexp(Nil, coerceSites(rhs))
            case _ => nexp(Nil, rhs)
          outerEntry(ns, n) match
            case Some(e) if n(0) != '#' => warnHidesEntry(n, p, Some(e))
            case _ => ()
          val cc = ctorTbl.get(fullName(ns.npath, n)).filter(c => c.tinfo.path.contains(ns.npath)).map(ctorCode(_, p)).orNull
          anns.get(n) match
            case Some((a, _, cons)) =>
              ns.ndefs(n) = Entry.EAnn(a)
              val po = new Poly(n, a, cons, rhs1, ns, newSlot(fullName(ns.npath, n)), cc)
              po.gen = ds.generated.exists(_ eq rhs)
              out += Item.IPoly(po)
            case None =>
              ns.ndefs(n) = Entry.EPending
              nextId += 1
              val pl = new Plain(n, rhs1, p, ns, newSlot(fullName(ns.npath, n)), nextId, cc)
              pl.gen = ds.generated.exists(_ eq rhs)
              out += Item.IPlain(pl)
        case _ => ()
      }
      (ns, out.toList)
    }
    // compare of `derive <`: kept only if every concrete field type has a compare implementation
    preludeValue("compare") match
      case Some(Entry.EGroup(cg)) =>
        def fieldOk(ft: Ty): Boolean = prune(ft) match
          case _: TVar => true
          case _ =>
            val m = mark()
            val (a, _, _) = instantiate(1, cg.gscheme)
            val ok = prune(a) match
              case TFun(p, _) => try { unify(p, ft); matching(cg, a).nonEmpty } catch case _: UnifyFail => false
              case _ => false
            rollback(m)
            ok
        var changed = true
        while changed do
          changed = false
          conditional.foreach { (inst, target) =>
            if target.insts.exists(_ eq inst) then
              val fields = prune(inst.ischeme.sty) match
                case TFun(t, _) => prune(t) match
                  case TCon(d, args) => d.ctors.flatMap(_.map(substParams(_, args)))
                  case _ => Nil
                case _ => Nil
              if !fields.forall(fieldOk) then
                target.insts = target.insts.filter(_ ne inst)
                userInsts.filterInPlace(_ ne inst)
                changed = true
          }
      case _ => ()
    def kept(i: Item) = i match
      case Item.IInst(ii) => ii.inst.igroup.insts.exists(_ eq ii.inst)
      case _ => true
    val nsItems1 = nsItems.map((ns, items) => (ns, items.filter(kept)))
    val allItems = nsItems1.flatMap(_._2)
    val plains = allItems.collect { case Item.IPlain(p) => p }
    val polys = allItems.collect { case Item.IPoly(p) => p }
    val insts = allItems.collect { case Item.IInst(i) => i }
    // strongly connected components of definitions without annotation (dependencies first)
    val plainTbl = plains.map(p => (p.ns.npath, p.name) -> p).toMap
    val byId = plains.map(p => p.id -> p).toMap
    def succ(id: Int): List[Int] =
      val p = byId(id)
      def get(ns: Ns, n: String): Option[Option[Plain]] = if nsNames((ns.npath, n)) then Some(plainTbl.get((ns.npath, n))) else None
      freeNames(Nil, p.rhs, Nil).flatMap(n => lookupName(get, p.ns, n) match
        case Some((_, Some(q), _)) => Some(q.id)
        case _ => None)
    val plainSccs = sccs(plains.map(_.id), succ).map(_.map(byId))
    def processPlains(group: List[Plain]): Unit =
      beginDef()
      val ents = group.map(p => (p, new SelfMono(freshVar(1))))
      ents.foreach((p, e) => p.ns.ndefs(p.name) = Entry.ESelf(e))
      val results = ents.map { (p, e) =>
        curNs = p.ns
        val (t, code) = infer(p.rhs)
        (p, e, t, code)
      }
      resolveApps()
      results.foreach((p, e, t, _) => unifyAt(e.stype, t, p.rhs.pos,
        s"the types of the recursive uses of `${p.name}` do not match (a recursive function that takes a sum type value needs a type annotation)"))
      val deferred = solve(pending, t => freeVars(t).exists(_.level > 0), null)
      closeRows(results.map(_._3) ++ deferred.map(_._2))
      results.foreach((_, _, t, _) => generalize(t, 0))
      deferred.foreach { (g, ct) =>
        if freeVars(ct).exists(_.level != generic) then
          tErr(group.head.pos, "E0468", s"`${g.gname}`: the type `${show(ct)}` is ambiguous, so no implementation can be selected (write `${shortGroupName(g.gname)} @Type` to choose one)")
      }
      val k = deferred.length
      val frame = curDicts
      results.foreach { (p, e, t, code) =>
        e.refs.foreach(ph => ph.hole.target = selfCode(p.slot, k, ph.frame, ph.ppos))
        codes(p.slot) = if p.ctor != null && k == 0 then p.ctor else wrapBody(k, code, frame)
        val g = new GDef(fullName(p.ns.npath, p.name), p.slot, new Scheme(t, deferred), p.rhs.isInstanceOf[E.Lam])
        p.gdef = g
        p.ns.ndefs(p.name) = Entry.EDef(g)
      }
      endDef()
    // ---- stage C: checking with instance selection, until the dictionary arguments stop changing ----
    def signature(): List[String] =
      def one(s: Scheme): String =
        val st = new SigState
        val r = typeSig(st, s.sty)
        val cs = s.cons.map((g, ct) => g.gname + ":" + typeSig(st, ct)).mkString(",")
        st.sbuf.toString + "|" + r + "|" + cs
      plains.map(p => if p.gdef != null then one(p.gdef.gsch) else "") ++
        polys.map(p => if p.gdef != null then one(p.gdef.gsch) else "") ++
        userInsts.toList.map(i => one(i.ischeme))
    var round = 0
    var prev = List.empty[String]
    var again = true
    while again do
      plainSccs.foreach(processPlains)
      polys.foreach { p =>
        curNs = p.ns
        p.gdef = inferPoly(p.name, fullName(p.ns.npath, p.name), p.ann, p.rhs, p.slot, e => p.ns.ndefs(p.name) = e,
          polyRec = true, declared = p.cons, ctorCode = p.ctor)
      }
      insts.foreach { i =>
        curNs = i.ns
        inferInstance(i.inst, i.rhs, s"the type of the implementation of `${i.name}` does not match")
      }
      setLevel(1)
      userInsts.toList.reverse.foreach(finalizeInstance)
      setLevel(0)
      val sg = signature()
      again = sg != prev && round < 30
      prev = sg
      round += 1
    // ---- non-function values on a cycle of references ----
    val nodes = mutable.LinkedHashMap[(List[String], String), (Ns, E, Pos)]()
    allItems.foreach {
      case Item.IPlain(p) if p.gdef != null => nodes((p.ns.npath, p.name)) = (p.ns, p.rhs, p.pos)
      case Item.IPoly(p) if p.gdef != null => nodes((p.ns.npath, p.name)) = (p.ns, p.rhs, p.rhs.pos)
      case _ => ()
    }
    val keys = nodes.keys.toArray
    val index = keys.zipWithIndex.toMap
    def succ2(i: Int): List[Int] =
      val (ns, rhs, _) = nodes(keys(i))
      def get(ns1: Ns, n: String) = if nodes.contains((ns1.npath, n)) then Some(()) else None
      freeNames(Nil, rhs, Nil).flatMap(n => lookupName(get, ns, n) match
        case Some((f, _, _)) => index.get((f.npath, lastPart(n)))
        case None => None)
    sccs(keys.indices.toList, succ2).foreach { comp =>
      val cyclic = comp match
        case List(j) => succ2(j).contains(j)
        case _ => true
      if cyclic then comp.foreach { j =>
        val (_, rhs, p) = nodes(keys(j))
        if !selfRefOk(rhs) then selfRefError(p, keys(j)._2)
      }
    }
    // ---- records: the check output and the tests ----
    val testDecl = preludeTenv.get("Test") match
      case Some(TDef.D(d)) => d
      case _ => null
    def isTest(s: Scheme) = s.cons.isEmpty && (prune(s.sty) match
      case TCon(d, Nil) => d eq testDecl
      case _ => false)
    report.clear()
    tests.clear()
    nsItems1.zip(nsList).foreach { case ((ns, items), (_, x)) =>
      x.items.foreach {
        case XType(n, _, _) => report += ((fullName(ns.npath, n), "Type"))
        case _ =>
      }
      items.foreach {
        case Item.IPlain(p) if p.gdef != null && !p.gdef.name.contains('#') =>
          if !p.gen && isTest(p.gdef.gsch) then tests += ((p.gdef.name, p.gdef.slot))
          report += ((p.gdef.name, schemeText(p.gdef.gsch)))
        case Item.IPoly(p) if p.gdef != null && !p.gdef.name.contains('#') =>
          if !p.gen && isTest(p.gdef.gsch) then tests += ((p.gdef.name, p.gdef.slot))
          report += ((p.gdef.name, schemeText(p.gdef.gsch)))
        case Item.IInst(i) => report += ((i.inst.igroup.gname, schemeText(i.inst.ischeme) + "   ;; implementation"))
        case Item.IDecl(g) => report += ((g.gname, schemeText(g.gscheme) + "   ;; declaration"))
        case _ =>
      }
    }
    // ---- the entry: `Io a` is run; otherwise a type with `inspect` is printed ----
    val main = entry.map { (name, epos) =>
      def go(ns: Ns, parts: List[String]): Option[GDef] = parts match
        case List(x) => ns.ndefs.get(x) match
          case Some(Entry.EDef(g)) => Some(g)
          case _ => None
        case x :: r => ns.nchildren.get(x).flatMap(go(_, r))
        case Nil => None
      go(root, name.split('.').toList) match
        case Some(g) => (name, epos, g)
        case None => tErr(epos, "E0458", s"the entry `$name` is not defined (write the full name, like `Main.main`)")
    }
    val res = main match
      case None =>
        if needMain then throw new Diag.Error(Diag.Kind.Type, "E0457", "there is no entry to run (write `project { entry: Main.main, },`)", None)
        Result(None, None)
      case Some((name, epos, g)) =>
        val dpos = plains.find(p => p.gdef eq g).map(_.pos).orElse(polys.find(p => p.gdef eq g).map(_.rhs.pos)).getOrElse(epos)
        def preludeDecl(n: String): Decl = (if preludeTenv != null then preludeTenv else tenv).get(n) match
          case Some(TDef.D(d)) => d
          case _ => Diag.internal(s"the prelude type $n is not known")
        lazy val dHttp = preludeDecl("Http")
        lazy val dFail = preludeDecl("Fail")
        lazy val dError = preludeDecl("Error")
        lazy val dRandom = preludeDecl("Random")
        /** the effects an entry may leave to the host (A78): Io, Http, Fail e (e with inspect) and Random. Gives the
          * failure types and whether Random is there */
        def hostEffects(row: Ty, server: Boolean): (List[Ty], Boolean) =
          val (labels, tail) = rowItems(row)
          prune(tail) match
            case _: TVar => try unify(tail, TEmpty) catch case _: UnifyFail => ()
            case _ => ()
          val fails = scala.collection.mutable.ListBuffer[Ty]()
          var random = false
          labels.foreach { l =>
            prune(l) match
              case c: TCon if (c.d eq dIoEff) || (c.d eq dHttp) => ()
              case c: TCon if c.d eq dRandom => random = true
              case TCon(d, List(e)) if d eq dFail => fails += e
              case _ =>
                if server then
                  tErr(dpos, "E0572", s"the entry `$name` of a server can raise the effect `${show(l)}`; an entry may leave only `Io`, `Http`, `Fail e` and `Random` (handle the others with `handle`)")
                else
                  tErr(dpos, "E0540", s"the entry `$name` can raise the effect `${show(l)}`, which is not handled; an entry may leave only `Io`, `Http`, `Fail e` and `Random` (handle the others with `handle`)")
          }
          if !(prune(tail) eq TEmpty) then
            tErr(dpos, "E0541", s"the effects of the entry `$name` are not known (write its type, like `$name: Io Unit`)")
          (fails.toList, random)
        /** A78: the code of the entry with what is left of Fail and Random handled: Random with a seed from the
          * system (Random.with-io), Fail by ending the run with `failed: ` and the inspect form (#entry-fail) */
        def leftHandled(comp: E => E, fails: List[Ty], random: Boolean, wrapLam: Boolean, slotName: String): String =
          val p = epos
          def wrap(e: E): E =
            val r = if random then E.App(E.Var("#prelude.Random.with-io", p), List(e), p) else e
            if fails.nonEmpty then E.App(E.Var("#prelude.#entry-fail", p), List(r), p) else r
          val expr = if wrapLam then E.Lam(List(E.Var("_", p)), wrap(comp(E.Var("%1", p))), p) else wrap(comp(E.Var("_", p)))
          beginDef()
          curNs = root
          try
            val (_, code) = infer(expr)
            resolveApps()
            solve(pending, _ => false, null)
            endDef()
            val slot = newSlot(slotName)
            codes(slot) = code
            slot
          catch case e: Diag.Error if e.code.startsWith("E046") && fails.nonEmpty =>
            tErr(dpos, "E0575", s"the entry `$name` can leave the effect `Fail ${fails.map(f => show(f)).mkString(" ")}`, but `${fails.map(f => show(f)).mkString(" ")}` has no `inspect`, which shows the failure (derive it with `derive inspect`, or handle the failure with `handle`, such as `Fail.catch`)")
        val (t0, _, _) = instantiate(0, g.gsch)
        // a function entry is taken as a server's when it looks like one: it takes a Request, or it gives a
        // computation of Response; other functions keep the errors of other entries (E0459, E0545)
        def isNamed(t: Ty, n: String): Boolean = prune(t) match
          case TCon(d, Nil) => d eq preludeDecl(n)
          case _ => false
        def givesResponse(t: Ty): Boolean = prune(t) match
          case TCon(_, args) if args.nonEmpty => isNamed(args.last, "Response")
          case TApp(_, x) => isNamed(x, "Response")
          case _ => false
        prune(t0) match
          case TFun(a, b) if isNamed(a, "Request") || givesResponse(b) =>
            // A72-6: a function entry is the handler of a server, used at `Request -> Eff {..} Response` (which also
            // selects the implementations it needs, such as `pure` of Eff); the host runs it for each request
            val row = Types.freshVar(1)
            val want = new TFun(new TCon(preludeDecl("Request"), Nil),
              new TCon(dEff, List(row, new TCon(preludeDecl("Response"), Nil))))
            beginDef()
            curNs = root
            val (ty, code) = infer(E.Var("#root." + name, epos))
            try unify(ty, want)
            catch case _: UnifyFail =>
              tErr(epos, "E0571", s"the entry `$name` has the type `${show(ty)}`; the handler of a server has the type `Request -> Eff {..} Response`")
            resolveApps()
            solve(pending, _ => false, null)
            val (fails, random) = hostEffects(row, true)
            endDef()
            val slot =
              if fails.isEmpty && !random then
                val sl = newSlot("#server-entry")
                codes(sl) = code
                sl
              else leftHandled(req => E.App(E.Var("#root." + name, epos), List(req), epos), fails, random, true, "#server-entry")
            Result(Some((slot, epos)), None, server = true)
          case _ =>
            if g.gsch.cons.nonEmpty then
              tErr(epos, "E0459", s"type variables remain in the entry `$name`, so implementations cannot be selected (required: ${consText(g.gsch)})")
            val t = t0
            var left: (List[Ty], Boolean) = (Nil, false)
            val isIo = prune(t) match
              case TCon(d, List(row, _)) if d eq dEff =>
                left = hostEffects(row, false)
                true
              case _ => false
            val inspectSlot =
              if isIo then None
              else
                val saved = warnings.toList
                try
                  beginDef()
                  curNs = root
                  val p = Pos(new Source("<main>", ""), 0)
                  val (_, code) = infer(E.App(E.Var("#prelude.inspect", p), List(E.Var("#root." + name, p)), p))
                  resolveApps()
                  solve(pending, _ => false, null)
                  endDef()
                  val slot = newSlot("#main-inspect")
                  codes(slot) = code
                  Some(slot)
                catch
                  case _: Diag.Error =>
                    endDef()
                    warnings.clear()
                    warnings ++= saved
                    None
            def undecided(t1: Ty): Boolean = prune(t1) match
              case _: TVar => true
              case TCon(_, args) => args.exists(undecided)
              case TApp(a, b) => undecided(a) || undecided(b)
              case TFun(a, b) => undecided(a) || undecided(b)
              case TExt(a, b) => undecided(a) || undecided(b)
              case _ => false
            if !isIo && inspectSlot.isEmpty then
              prune(t) match
                case _: TFun => tErr(epos, "E0545", s"the entry `$name` has the type `${show(t)}`, which is neither `Eff {Io} a` nor a type with `inspect`")
                case _ if undecided(t) =>
                  tErr(epos, "E0460", s"the type `${show(t)}` of the entry `$name` is not decided, so it cannot be printed (write a type annotation or `@`)")
                case _ => tErr(epos, "E0545", s"the entry `$name` has the type `${show(t)}`, which is neither `Eff {Io} a` nor a type with `inspect`")
            if left._1.nonEmpty || left._2 then
              Result(Some((leftHandled(_ => E.Var("#root." + name, epos), left._1, left._2, false, "#main-entry"), epos)), None)
            else Result(Some((g.slot, epos)), inspectSlot)
    curNs = null
    val ws = warnings.toList.distinct.sortBy(w => (w.pos.src.name, w.pos.off, w.code, w.msg))
    warnings.clear()
    warnings ++= ws
    res

  /** the program for the IR compiler */
  def program(res: Result): Program =
    val defs = codes.toVector.map { (k, c) =>
      k -> GlobalDef.Value(if c == null then Core.Lit(rana.eval.Num.zero) else c, Pos.none)
    }
    Program(defs, res.entry, preludeCtors.toMap, res.inspectSlot, externSpecs.toMap, server = res.server)

object Checker:
  /** check the prelude items and the program's namespaces */
  def check(ds: Desugar, prelude: List[XItem], nss: List[XNs], entry: Option[(String, Pos)], needMain: Boolean = true): (Program, Checker, List[Diag.Warn]) =
    val c = new Checker(ds)
    c.checkPrelude(prelude)
    rana.Driver.phase("check prelude")
    checkAfterPrelude(c, nss, entry, needMain)

  /** check the program's namespaces with a checker that has checked the prelude (or was restored from a Snapshot) */
  def checkAfterPrelude(c: Checker, nss: List[XNs], entry: Option[(String, Pos)], needMain: Boolean): (Program, Checker, List[Diag.Warn]) =
    if Record.on then Record.last = c
    try
      val r = c.checkSources(nss, entry, needMain)
      rana.Driver.phase("check program")
      (c.program(r), c, c.warnings.toList)
    catch case e: Diag.Error =>
      e.warnings = c.warnings.toList
      throw e
