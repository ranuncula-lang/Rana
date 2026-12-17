package rana.core

import rana.{Diag, Pos}
import rana.front.*
import rana.front.XItem.*
import rana.syntax.NumV
import rana.eval.{FloatV, Num, Text}
import scala.collection.mutable

/** Name resolution of the desugared items into the resolved core (reference "Name lookup", "Namespaces").
  *
  * This stage stands where the type checker will be: it follows the checker's lookup rules (bindings in expressions,
  * then the namespaces from the current one outward, then dotted names through child namespaces, then the initial
  * environment), expands `#record(` / `#copy(`, destructuring and the patterns. Until the checker exists, a name with
  * per-type implementations chooses the implementation at run time from the value at the hole's position. */
final class Resolve(ds: Desugar):
  private def tErr(p: Pos, code: String, msg: String): Nothing = Diag.typeErr(p, code, msg)

  // ---- globals ----
  private val defs = mutable.LinkedHashMap[String, GlobalDef]()
  private val bodies = mutable.ArrayBuffer[() => Unit]()
  private val ctorOf = mutable.HashMap[String, CtorInfo]()          // key -> constructor
  private val strictCtorFn = mutable.HashMap[String, String]()      // key of a constructor with strict fields -> key of its function
  private val preludeCtors = mutable.HashMap[String, CtorInfo]()
  val warnings = mutable.ListBuffer[Diag.Warn]()

  private final class Group(val key: String, val ty: E, val pos: Pos):
    val impls = mutable.LinkedHashMap[String, String]()            // type key -> key of the implementation
  private val groups = mutable.HashMap[String, Group]()

  // ---- namespaces ----
  private final class Ns(val path: List[String], val parent: Ns):
    val defs = mutable.HashMap[String, String]()                    // value name -> key
    val types = mutable.HashMap[String, String]()                   // type name -> type key
    val children = mutable.HashMap[String, Ns]()
    val deprecated = mutable.HashMap[String, String]()
    def key(n: String) = (path :+ n).mkString(".")
  private val root = new Ns(Nil, null)
  private val prelude = mutable.HashMap[String, String]()             // name (possibly dotted) -> key
  private val preludeTypes = mutable.HashSet[String]("Num", "Float", "Text", "Bytes", "Array", "Io", "Regex", "Seed", "Map", "Set", "Type", "Eff")
  private val preludeDeprecated = mutable.HashMap[String, String]()

  private def pkey(n: String) = "prelude:" + n

  private def define(key: String, d: GlobalDef, p: Pos, what: => String): Unit =
    if defs.contains(key) then tErr(p, "E0453", what)
    defs(key) = d

  // ================= declaring =================

  def addPrelude(items: List[XItem]): Unit =
    var tag = 0
    items.foreach {
      case XType(n, rhs, p) =>
        preludeTypes += n
        declareCtors(n, n, None, rhs, p, (c, info) => { prelude(c) = pkey(c); preludeCtors(c) = info })
      case XDef(n, e, p) =>
        val k = pkey(n)
        if !ctorOf.contains(k) then
          prelude(n) = k
          e match
            case E.Var(perf, _) if perf.startsWith("#perform:") => defineOp(k, perf, p)
            case _ =>
              defs(k) = null
              bodies += (() => defs(k) = GlobalDef.Value(expr(e, Scope(None, Map.empty, inPrelude = true)), p))
      case XDecl(n, ty, p) =>
        val k = pkey(n)
        prelude(n) = k
        groups(k) = new Group(k, ty, p)
        defs(k) = null
      case XImpl(n, ty, e, p, derived) => impl(None, n, ty, e, p, derived, inPrelude = true)
      case XDeprecated(n, _, desc) => preludeDeprecated(n) = desc
      case XEffect(n, _, _) => preludeTypes += n
      case XAnn(_, _, _, _) | XSub(_) => ()
    }

  private def defineOp(k: String, perf: String, p: Pos): Unit =
    val Array(_, arity, opKey) = perf.split(":", 3)
    defs(k) = GlobalDef.EffOp(opKey, arity.toInt)

  /** the constructors of a type: rhs is Sum (Fields ...) or Lam (Type ...) (Sum ...) */
  private def declareCtors(name: String, typeKey: String, path: Option[List[String]], rhs: E, p: Pos, reg: (String, CtorInfo) => Unit): Unit =
    val sum = rhs match
      case E.Lam(_, s, _) => s
      case s => s
    sum match
      case E.App(E.Var("Sum", _), _, _) =>
        val info = ds.sumTable(typeKey)
        info.ctors.zipWithIndex.foreach { case ((full, fs, names), i) =>
          val short = rana.syntax.Syntax.lastSegment(full)
          val ci = CtorInfo(full, typeKey, i, fs.length, names, info.strict(i))
          val key = if path.isEmpty then pkey(short) else full
          ctorOf(key) = ci
          if !defs.contains(key) then defs(key) = GlobalDef.Ctor(ci)
          if ci.anyStrict then
            val fk = key + "#strict"
            strictCtorFn(key) = fk
            val ids = (1 to ci.arity).map(_ => fresh()).toList
            val made: Core = Core.App(Core.Con(ci, p), ids.map(Core.Local(_, p)), p)
            val body = ids.zip(ci.strict).foldRight(made) { case ((id, s), acc) =>
              if s then Core.App(Core.Prim("seq", p), List(Core.Local(id, p), acc), p) else acc
            }
            defs(fk) = GlobalDef.Value(Core.Lam(ids, body), p)
          reg(short, ci)
        }
      case _ => () // an alias

  def addProgram(nss: List[XNs]): Unit =
    nss.foreach(ns => declareNs(root, ns))

  private def childNs(parent: Ns, name: String): Ns =
    parent.children.getOrElseUpdate(name, new Ns(parent.path :+ name, parent))

  private def declareNs(parent: Ns, x: XNs): Unit =
    val ns = childNs(parent, x.name)
    val path = Some(ns.path)
    x.items.foreach {
      case XType(n, rhs, p) =>
        if ns.types.contains(n) then tErr(p, "E0419", s"the type `$n` is defined twice in the same namespace")
        val tk = ns.key(n)
        ns.types(n) = tk
        declareCtors(n, tk, path, rhs, p, (c, _) => ns.defs(c) = ns.key(c))
      case XEffect(n, _, _) => ns.types(n) = ns.key(n)
      case XDef(n, e, p) =>
        val k = ns.key(n)
        if !ctorOf.contains(k) then
          if ns.defs.contains(n) then tErr(p, "E0453", s"in the namespace `${ns.path.mkString(".")}`, `$n` is defined twice")
          ns.defs(n) = k
          e match
            case E.Var(perf, _) if perf.startsWith("#perform:") => defineOp(k, perf, p)
            case _ =>
              defs(k) = null
              bodies += (() => defs(k) = GlobalDef.Value(expr(e, Scope(Some(ns), Map.empty, inPrelude = false)), p))
      case XDecl(n, ty, p) =>
        if ns.defs.contains(n) then tErr(p, "E0507", s"in the namespace `${ns.path.mkString(".")}`, `$n` is declared twice")
        val k = ns.key(n)
        ns.defs(n) = k
        groups(k) = new Group(k, ty, p)
        defs(k) = null
      case XImpl(n, ty, e, p, derived) => bodies += (() => impl(Some(ns), n, ty, e, p, derived, inPrelude = false))
      case XDeprecated(n, p, desc) =>
        if ns.deprecated.contains(n) then tErr(p, "E0456", s"`$n` is marked `deprecated` twice")
        ns.deprecated(n) = desc
      case XSub(sub) => declareNs(ns, sub)
      case XAnn(_, _, _, _) => ()
    }

  /** `name @Type: rhs`: an implementation of the group `name` for the type */
  private def impl(ns: Option[Ns], n: String, ty: E, e: E, p: Pos, derived: Option[SumInfo], inPrelude: Boolean): Unit =
    val sc = Scope(ns, Map.empty, inPrelude)
    // derived implementations of the structural built-ins (inspect, =, <, display) are not needed at run time
    if derived.isDefined then return
    val gk = lookupValue(sc, n, p) match
      case Some(Core.Global(k, _)) if groups.contains(k) => k
      case _ =>
        if inPrelude then return
        else tErr(p, "E0532", s"`$n` has no declaration with a hole (such as `$n: _a -> Text`), so it cannot have implementations")
    val tk = typeKey(sc, ty, p)
    val g = groups(gk)
    if g.impls.contains(tk) then tErr(p, "E0533", s"`$n` has two implementations for the type `$tk`")
    val k = s"$gk@$tk"
    g.impls(tk) = k
    defs(k) = null
    val run = () => defs(k) = GlobalDef.Value(expr(e, sc), p)
    if inPrelude then bodies += run else run()

  /** the key of the type at the head of an implementation's type */
  private def typeKey(sc: Scope, ty: E, p: Pos): String = ty match
    case E.Var(n, tp) => resolveType(sc, n, tp)
    case E.App(E.Var("#ats", _), first :: _, _) => typeKey(sc, first, p)
    case E.App(h, _, _) => typeKey(sc, h, p)
    case _ => tErr(p, "E0406", "an implementation is written for a type name, such as `@Num` or `@(List a)`")

  private def resolveType(sc: Scope, n0: String, p: Pos): String =
    if n0 == "->" then return "->"
    val n = n0.stripPrefix("#prelude.")
    if n0.startsWith("#root.") then
      val segs = n0.stripPrefix("#root.").split('.').toList
      return descendType(root, segs).getOrElse(tErr(p, "E0406", s"the type `${n0.stripPrefix("#root.")}` is not defined"))
    sc.ns match
      case Some(cur) if !n0.startsWith("#prelude.") =>
        val segs = n.split('.').toList
        val found =
          if segs.length > 1 then nsOwner(cur, segs.head).flatMap(o => descendType(o, segs))
          else
            var c = cur
            var r: Option[String] = None
            while r.isEmpty && (c ne root) do { r = c.types.get(n); c = c.parent }
            r
        found.orElse(Option.when(preludeTypes(n))(n)).getOrElse(tErr(p, "E0406", s"the type `$n` is not defined"))
      case _ => if preludeTypes(n) then n else tErr(p, "E0406", s"the type `$n` is not defined")

  private def descendType(start: Ns, segs: List[String]): Option[String] = segs match
    case s :: (rest @ (_ :: _)) if start.children.contains(s) => descendType(start.children(s), rest)
    case List(n) if start ne root => start.types.get(n)
    case _ => None

  // ================= finishing =================

  def result(entry: Option[(String, Pos)]): Program =
    var i = 0
    while i < bodies.length do { bodies(i)(); i += 1 }
    groups.values.foreach(g => defs(g.key) = GlobalDef.Value(dispatcher(g), g.pos))
    val e = entry.map { (name, p) =>
      val segs = name.split('.').toList
      val k = descendValue(root, segs).map(_._2)
        .getOrElse(tErr(p, "E0458", s"the entry `$name` is not defined (write the full name, like `Main.main`)"))
      (k, p)
    }
    Program(defs.toVector, e, preludeCtors.toMap)

  /** a name with per-type implementations, until the checker chooses them: the value at the first parameter whose
    * type has a hole picks the implementation */
  private def dispatcher(g: Group): Core =
    val p = g.pos
    def params(t: E): List[E] = t match
      case E.App(E.Var("->", _), List(a, b), _) => a :: params(b)
      case _ => Nil
    def hasHole(t: E): Boolean = t match
      case E.Var(v, _) => v.length > 1 && v(0) == '_'
      case E.App(f, args, _) => hasHole(f) || args.exists(hasHole)
      case _ => false
    val ps = params(g.ty)
    val idx = ps.indexWhere(hasHole)
    if g.impls.isEmpty then Core.App(Core.Prim("error", p), List(Core.Lit(new Text(s"`${g.key}` has no implementations"))), p)
    else if idx < 0 || g.impls.size == 1 && idx < 0 then
      if g.impls.size == 1 then Core.Global(g.impls.head._2, p)
      else Core.App(Core.Prim("error", p), List(Core.Lit(new Text(s"the implementation of `${g.key}` can only be chosen by the type checker"))), p)
    else
      val ids = ps.indices.map(_ => fresh()).toList
      val args = ids.map(Core.Local(_, p))
      val arms = g.impls.toList.map { (tk, ik) => CArm(CPat.Lit(new Text(tk)), None, Core.App(Core.Global(ik, p), args, p)) } :+
        CArm(CPat.Wild, None, Core.App(Core.Prim("error", p), List(Core.Lit(new Text(s"`${g.key}` has no implementation for this type"))), p))
      Core.Lam(ids, Core.Case(Core.App(Core.Prim("type-key", p), List(args(idx)), p), arms, p))

  // ================= expressions =================

  private var nextId = 0
  private def fresh(): Int = { nextId += 1; nextId }

  private final case class Scope(ns: Option[Ns], locals: Map[String, Int], inPrelude: Boolean):
    def bind(n: String, id: Int) = copy(locals = locals.updated(n, id))

  private def nsOwner(cur: Ns, first: String): Option[Ns] =
    var c = cur
    while c != null do
      if c.children.contains(first) then return Some(c)
      c = c.parent
    None

  private def descendValue(start: Ns, segs: List[String]): Option[(Ns, String)] = segs match
    case s :: (rest @ (_ :: _)) if start.children.contains(s) => descendValue(start.children(s), rest)
    case List(n) if start ne root => start.defs.get(n).map(k => (start, k))
    case _ => None

  private def isPrefix(a: List[String], b: List[String]) = b.startsWith(a)

  /** a global name, following the lookup rules; None if not found */
  private def lookupValue(sc: Scope, n: String, p: Pos): Option[Core] =
    def ref(k: String): Core = Core.Global(k, p)
    if n.startsWith("#prelude.") then prelude.get(n.stripPrefix("#prelude.")).map(ref)
    else if n.startsWith("#root.") then descendValue(root, n.stripPrefix("#root.").split('.').toList).map((f, k) => checked(sc, f, n, k, p, dotted = true))
    else sc.ns match
      case None => prelude.get(n).map(ref)
      case Some(cur) =>
        val found: Option[(Ns, String, Boolean)] =
          if n.contains('.') then
            val segs = n.split('.').toList
            nsOwner(cur, segs.head).flatMap(o => descendValue(o, segs)).map((f, k) => (f, k, true))
          else
            var c = cur
            var r: Option[(Ns, String, Boolean)] = None
            while r.isEmpty && (c ne root) do
              r = c.defs.get(n).map(k => (c, k, false))
              c = c.parent
            r
        found match
          case Some((f, k, q)) => Some(checked(sc, f, n, k, p, q))
          case None =>
            val hidden = n.contains('.') && nsOwner(cur, n.substring(0, n.indexOf('.'))).isDefined
            if hidden then None
            else
              prelude.get(n).map { k =>
                preludeDeprecated.get(n).foreach(desc => warnings += Diag.Warn(p, "W0001", s"$n is deprecated. $desc"))
                ref(k)
              }

  private def checked(sc: Scope, f: Ns, n: String, k: String, p: Pos, dotted: Boolean): Core =
    val last = rana.syntax.Syntax.lastSegment(n)
    val curPath = sc.ns.map(_.path).getOrElse(Nil)
    f.deprecated.get(last).foreach { desc =>
      if !isPrefix(f.path, curPath) then warnings += Diag.Warn(p, "W0001", s"${f.key(last)} is deprecated. $desc")
    }
    if dotted && last.nonEmpty && last(0) == '_' && !isPrefix(f.path, curPath) then
      tErr(p, "E0445", s"`${n.stripPrefix("#root.")}` is a private name (it starts with `_`) and cannot be referenced from outside the namespace `${f.path.mkString(".")}`")
    Core.Global(k, p)

  private def shown(n: String) = n.stripPrefix("#root.").stripPrefix("#prelude.")

  private def variable(n0: String, p: Pos, sc: Scope): Core =
    val n = if n0.startsWith("#prelude.#") then n0.stripPrefix("#prelude.") else n0
    sc.locals.get(n) match
      case Some(id) => Core.Local(id, p)
      case None =>
        if n.startsWith("#perform:") then Diag.internal("perform outside a definition")
        else if n.startsWith("#extern:") then
          val (_, file, fn, full, _) = ds.externs(n.stripPrefix("#extern:").toInt)
          Core.App(Core.Prim("extern", p), List(Core.Lit(new Text(file)), Core.Lit(new Text(fn)), Core.Lit(new Text(full))), p)
        else if n.startsWith("#") && !n.startsWith("#prelude.") && !n.startsWith("#root.") then
          prelude.get(n).map(Core.Global(_, p)).getOrElse(Core.Prim(n.substring(1), p))
        else
          lookupValue(sc, n, p) match
            case Some(Core.Global(k, gp)) =>
              ctorOf.get(k) match
                case Some(ci) => strictCtorFn.get(k).map(Core.Global(_, gp)).getOrElse(Core.Con(ci, gp))
                case None => Core.Global(k, gp)
            case Some(c) => c
            case None => tErr(p, "E0447", s"the name `${shown(n)}` is not defined")

  private def lookupCtor(sc: Scope, n: String, p: Pos): Option[CtorInfo] =
    if sc.locals.contains(n) then None
    else lookupValue(sc, n, p).collect { case Core.Global(k, _) if ctorOf.contains(k) => ctorOf(k) }

  private def lit(v: NumV): rana.eval.Value = v match
    case NumV.NNum(q) => q
    case NumV.NFloat(f) => new FloatV(f)

  private def expr(e: E, sc: Scope): Core = e match
    case E.Var(n, p) => variable(n, p, sc)
    case E.Num(v, _) => Core.Lit(lit(v))
    case E.Str(s, _) => Core.Lit(new Text(s))
    case E.App(E.Var("#dobind", _), List(x), _) => expr(x, sc)
    case E.App(E.Lam(List(_), E.Var("%1", _), _), List(x), _) => expr(x, sc) // an annotation in `do`
    case E.App(f, args, p) => Core.App(expr(f, sc), args.map(expr(_, sc)), p)
    case E.Lam(types, body, _) =>
      val ids = types.map(_ => fresh())
      var s = sc
      ids.zipWithIndex.foreach((id, i) => s = s.bind("%" + (i + 1), id))
      Core.Lam(ids, expr(body, s))
    case E.Bind(n, E.Var(v, _), body, _) if v.startsWith("%") && sc.locals.contains(v) =>
      expr(body, sc.bind(n, sc.locals(v)))
    case E.Bind(n, rhs, body, _) =>
      val id = fresh()
      val s = sc.bind(n, id)
      Core.Let(List((id, expr(rhs, s))), expr(body, s))
    case E.LetRec(entries, body, _) =>
      val ids = entries.map(_ => fresh())
      var s = sc
      entries.zip(ids).foreach((en, id) => s = s.bind(en._1, id))
      Core.Let(ids.zip(entries.map(en => expr(en._4, s))), expr(body, s))
    case E.At(x, _, _) => expr(x, sc)
    case E.Case(v, arms, p) =>
      val scrut = expr(v, sc)
      val carms = arms.flatMap { a =>
        val alts = a.pats.map(pt => pat(pt, sc))
        alts.foreach(x => checkDup(x._3))
        val names = alts.map(_._3.map(_._1).sorted)
        names.tail.foreach { q =>
          if q != names.head then
            tErr(a.pos, "E0502", s"both sides of `|` in a pattern must bind the same names (${names.head.mkString(" ")} and ${q.mkString(" ")})")
        }
        alts.map { (cp, s2, _) => CArm(cp, a.guard.map(expr(_, s2)), expr(a.body, s2)) }
      }
      Core.Case(scrut, carms, p)
    case E.Destr(pt, rhs, body, p) =>
      val (cp, _, vars) = pat(pt, sc)
      checkDup(vars)
      irrefutable(cp, pt, p)
      val tmp = fresh()
      // each variable is taken out when it is used (as the checker does)
      val ids = vars.map(_ => fresh())
      var s = sc
      vars.zip(ids).foreach((v, id) => s = s.bind(v._1, id))
      val extracts = vars.zip(ids).map { case ((name, vp), id) =>
        val (cp1, s1, vs1) = pat(pt, sc)
        val vid = s1.locals(name)
        (id, Core.Case(Core.Local(tmp, p), List(CArm(cp1, None, Core.Local(vid, vp))), p))
      }
      Core.Let(List((tmp, expr(rhs, sc))), Core.Let(extracts, expr(body, s)))
    case E.Handle(c, arms, p) =>
      val ops = arms.filter(_.op != "pure").map { a =>
        val key = lookupValue(sc, a.op, a.opPos) match
          case Some(Core.Global(k, _)) => defs.get(k) match
            case Some(GlobalDef.EffOp(opKey, _)) => opKey
            case _ => tErr(a.opPos, "E0539", s"`${shown(a.op)}` is not an operation of an effect")
          case _ => tErr(a.opPos, "E0539", s"`${shown(a.op)}` is not an operation of an effect")
        (key, expr(a.fn, sc))
      }
      Core.Handle(expr(c, sc), ops, arms.find(_.op == "pure").map(a => expr(a.fn, sc)), p)
    case E.Sugar("record", items, p) => record(items, sc, p)
    case E.Sugar("copy", items, p) => copy(items, sc, p)
    case E.Sugar(_, _, p) => Diag.internal(s"unknown sugar at $p")

  private def checkDup(vars: List[(String, Pos)]): Unit =
    val seen = mutable.HashSet[String]()
    vars.foreach { (n, p) =>
      if seen(n) then tErr(p, "E0494", s"the variable `$n` is used twice in one pattern")
      seen += n
    }

  private def irrefutable(cp: CPat, pt: FPat, p: Pos): Unit = cp match
    case CPat.Lit(_) => tErr(p, "E0500", "a destructuring pattern cannot contain literals (use `case` when the value might not match)")
    case CPat.View(_, _) => tErr(p, "E0504", "a list pattern can fail to match, so it cannot destructure (use `case`)")
    case CPat.Con(c, ps) =>
      val n = ctorsOf(c).length
      if n != 1 then tErr(p, "E0501", s"the type of the constructor `${short(c)}` has $n constructors, so the pattern can fail to match (use `case`)")
      ps.foreach(irrefutable(_, pt, p))
    case _ => ()

  private def namedCtor(what: String, sc: Scope, first: (E, Boolean)): (CtorInfo, List[String], Pos) = first match
    case (E.Var(n, np), _) =>
      lookupCtor(sc, n, np) match
        case Some(c) => c.fields match
          case Some(names) => (c, names, np)
          case None => tErr(np, "E0512", s"`#$what(` can only be used with constructors that have named fields (the fields of `${short(c)}` have no names)")
        case None => tErr(np, "E0513", s"`#$what(`: `${shown(n)}` is not a constructor")
    case (e, _) => tErr(e.pos, "E0514", s"`#$what(` must start with a constructor name")

  private def short(c: CtorInfo) = rana.syntax.Syntax.lastSegment(c.name)

  private def fieldItems(what: String, sc: Scope, items: List[(E, Boolean)]): List[(String, Pos, Core)] = items.map {
    case (E.App(E.Var(f, fp), List(x), _), true) => (f, fp, expr(x, sc))
    case (x, _) => tErr(x.pos, "E0511", s"write the fields of `#$what(` as `(field expression)`")
  }

  private def checkFields(what: String, c: CtorInfo, names: List[String], fields: List[(String, Pos, Core)]): Unit =
    val seen = mutable.HashSet[String]()
    fields.foreach { (f, fp, _) =>
      if !names.contains(f) then tErr(fp, "E0487", s"the constructor `${short(c)}` has no field `$f`")
      if seen(f) then tErr(fp, "E0515", s"`#$what(`: the field `$f` is given twice")
      seen += f
    }

  private def ctorRef(c: CtorInfo, p: Pos): Core = Core.Con(c, p)

  private def applyCtor(c: CtorInfo, args: List[Core], p: Pos): Core =
    if args.isEmpty then ctorRef(c, p)
    else if c.anyStrict then
      val ids = args.map(_ => fresh())
      val made: Core = Core.App(Core.Con(c, p), ids.map(Core.Local(_, p)), p)
      Core.Let(ids.zip(args), ids.zip(c.strict).foldRight(made) { case ((id, s), acc) =>
        if s then Core.App(Core.Prim("seq", p), List(Core.Local(id, p), acc), p) else acc
      })
    else Core.App(Core.Con(c, p), args, p)

  private def record(items: List[(E, Boolean)], sc: Scope, p: Pos): Core = items match
    case Nil => tErr(p, "E0516", "`#record(` needs a constructor name")
    case first :: rest =>
      val (c, names, _) = namedCtor("record", sc, first)
      val fields = fieldItems("record", sc, rest)
      checkFields("record", c, names, fields)
      val args = names.map(f => fields.find(_._1 == f).map(_._3)
        .getOrElse(tErr(p, "E0517", s"`#record(`: the constructor `${short(c)}` is missing the field `$f`")))
      applyCtor(c, args, p)

  private def copy(items: List[(E, Boolean)], sc: Scope, p: Pos): Core = items match
    case first :: (v, _) :: rest =>
      val (c, names, _) = namedCtor("copy", sc, first)
      val fields = fieldItems("copy", sc, rest)
      checkFields("copy", c, names, fields)
      fields.foreach { (f, fp, _) =>
        if ds.uncommonFields.contains(c.typeName + "." + f) then
          tErr(fp, "E0518", s"the field `$f` is not shared by all constructors of the type (there is no accessor `${rana.syntax.Syntax.lastSegment(c.typeName)}.$f`), so `#copy(` cannot change it")
      }
      val all = ctorsOf(c)
      val x = fresh()
      val arms = all.map { a =>
        val ids = (1 to a.arity).map(_ => fresh()).toList
        val anames = a.fields.getOrElse(Nil)
        val args = anames.zipWithIndex.map((f, i) => fields.find(_._1 == f).map(_._3).getOrElse(Core.Local(ids(i), p)))
        CArm(CPat.Con(a, ids.map(CPat.Var(_))), None, applyCtor(a, args, p))
      }
      Core.Let(List((x, expr(v, sc))), Core.Case(Core.Local(x, p), arms, p))
    case _ => tErr(p, "E0519", "write `#copy(` as `#copy(Constructor value (field expression)...)`")

  private def ctorsOf(c: CtorInfo): List[CtorInfo] =
    ctorOf.values.filter(_.typeName == c.typeName).toList.distinct.sortBy(_.tag)

  // ================= patterns =================

  private def preludeCtor(n: String): CtorInfo = preludeCtors(n)

  /** the core pattern, the scope with its variables, and the variables */
  private def pat(p: FPat, sc: Scope): (CPat, Scope, List[(String, Pos)]) = p match
    case FPat.PWild(_) => (CPat.Wild, sc, Nil)
    case FPat.PVar(n, vp) => val id = fresh(); (CPat.Var(id), sc.bind(n, id), List((n, vp)))
    case FPat.PLit(E.Num(v, _)) => (CPat.Lit(lit(v)), sc, Nil)
    case FPat.PLit(E.Str(s, _)) => (CPat.Lit(new Text(s)), sc, Nil)
    case FPat.PLit(e) => Diag.internal(s"literal pattern at ${e.pos}")
    case FPat.PCon(n, cp, args) =>
      val c = lookupCtor(sc, n, cp).getOrElse(tErr(cp, "E0491", s"`${shown(n)}` in the pattern is not a constructor"))
      val named = args.exists { case FPArg.AField(_, _, Some(_)) => true; case _ => false }
      val subs: List[FPat] = c.fields match
        case Some(fs) if args.nonEmpty && args.forall(_.isInstanceOf[FPArg.AField]) =>
          val seen = mutable.HashSet[String]()
          val gv = args.map {
            case FPArg.AField(f, fp, sub) =>
              if !fs.contains(f) then tErr(fp, "E0487", s"the constructor `${short(c)}` has no field `$f`")
              if seen(f) then tErr(fp, "E0489", s"the field `$f` appears twice in the pattern")
              seen += f
              (f, sub.getOrElse(FPat.PVar(f, fp)))
            case _ => Diag.internal("field pattern")
          }
          fs.map(f => gv.find(_._1 == f).map(_._2).getOrElse(FPat.PWild(cp)))
        case Some(_) if named || args.exists(_.isInstanceOf[FPArg.AField]) =>
          tErr(cp, "E0488", s"named and positional fields cannot be mixed in a pattern for the constructor `${short(c)}`")
        case _ =>
          if named then tErr(cp, "E0503", s"the constructor `${short(c)}` has no named fields")
          val ps = args.map {
            case FPArg.APat(q) => q
            case FPArg.AField(f, fp, _) => FPat.PVar(f, fp)
          }
          if ps.length != c.arity then
            tErr(cp, "E0492", s"the constructor `${short(c)}` takes ${c.arity} fields, but the pattern has ${ps.length}")
          ps
      var s = sc
      val vars = mutable.ListBuffer[(String, Pos)]()
      val cps = subs.map { q => val (x, s2, vs) = pat(q, s); s = s2; vars ++= vs; x }
      (CPat.Con(c, cps), s, vars.toList)
    case FPat.PList(front, rest, Nil, lp) =>
      var s = sc
      val vars = mutable.ListBuffer[(String, Pos)]()
      val fs = front.map { q => val (x, s2, vs) = pat(q, s); s = s2; vars ++= vs; x }
      val tail = rest match
        case None => CPat.Con(preludeCtor("Nil"), Nil)
        case Some(("_", _)) => CPat.Wild
        case Some((r, rp)) => val id = fresh(); s = s.bind(r, id); vars += ((r, rp)); CPat.Var(id)
      (fs.foldRight(tail)((h, t) => CPat.Con(preludeCtor("Cons"), List(h, t))), s, vars.toList)
    case FPat.PList(front, rest, back, lp) =>
      val (fp, s1, v1) = pat(FPat.PList(front, rest.orElse(Some(("_", lp))), Nil, lp), sc)
      val (bp, s2, v2) = pat(FPat.PList(back, None, Nil, lp), s1)
      val view = Core.App(Core.Prim("List.back-split", lp), List(Core.Lit(Num.small(back.length))), lp)
      (CPat.View(view, CPat.Con(preludeCtor("Some"), List(CPat.Con(preludeCtor("Pair"), List(fp, bp))))), s2, v1 ++ v2)
