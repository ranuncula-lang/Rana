package rana.check

import rana.{Diag, Pos, Source}
import rana.core.{Core, HoleRef}
import rana.front.E
import rana.check.Types.*
import scala.collection.mutable

/** a type scheme: generalized variables are at level `generic`; cons are the implementations it requires */
final class Scheme(val sty: Ty, var cons: List[(Group, Ty)] = Nil)

/** a name with per-type implementations */
final class Group(val gname: String, val gscheme: Scheme, val gparent: Group, val gns: Option[List[String]]):
  var insts: List[Instance] = Nil

enum IState:
  case Pending, Solving, Done

final class Instance(val igroup: Group, val iderived: Boolean, val islot: String, var ischeme: Scheme):
  var skolems: List[TRigid] = Nil
  var gens: List[TVar] = Nil
  var ipending: List[Ph] = Nil
  var ibody: Core = null
  var state: IState = IState.Done
  var selfRefs: List[Ph] = Nil
  var frame: DictFrame = null

/** the dictionary arguments of one top-level definition or implementation (local ids made on demand) */
final class DictFrame(fresh: () => Int):
  private[rana] val ids = mutable.ArrayBuffer[Int]()
  def id(i: Int): Int =
    while ids.length <= i do ids += fresh()
    ids(i)
  def first(k: Int): List[Int] = (0 until k).map(id).toList

/** a use of a name with implementations (or of a definition being checked), resolved later */
final class Ph(val hole: HoleRef, val pgroup: Group, val pty: Ty, val frame: DictFrame, val ppos: Pos, val depth: Int):
  var isSelf = false
  var packing: (String, Ty) = null

final class BindFrame(val bname: String, val bpos: Pos, var mono: Ty, val id: Int):
  var bscheme: Scheme = null

enum Frame:
  case FDicts(df: DictFrame)
  case FLam(ts: List[Ty], ids: List[Int])
  case FSLam(ts: List[Ty], ids: List[Int])
  case FBind(b: BindFrame)
  case FGroup(frs: Array[BindFrame])

final class GDef(val name: String, val slot: String, val gsch: Scheme, val isLambda: Boolean)
final class SelfMono(val stype: Ty):
  var refs: List[Ph] = Nil
final class Tent(val tgroup: Group):
  var occ: List[Ph] = Nil

enum Entry:
  case EDef(g: GDef)
  case ESelf(s: SelfMono)
  case EGroup(g: Group)
  case ETent(t: Tent)
  case EAnn(s: Scheme)
  case EPending

enum TEntry:
  case TDone(d: TDef)
  case TAlias(a: AliasDef)

final class AliasDef(val an: Int, val abody: E, val ans: Ns):
  var astate: Int = 0 // 0 todo, 1 doing, 2 done
  var done: TDef = null

final class Ns(val npath: List[String], val nparent: Ns):
  val ndefs = mutable.HashMap[String, Entry]()
  val ntypes = mutable.HashMap[String, TEntry]()
  val nchildren = mutable.LinkedHashMap[String, Ns]()

final class VarMap(val vlevel: Int):
  var vars: List[(String, Ty)] = Nil
  var order: List[Ty] = Nil

/** The state of the checker and what every part uses: name lookup, type expressions, messages. */
trait CheckBase:
  self: Checker =>

  // ---- built-in types ----
  val dNum = new Decl("Num", 0, false)
  val dFloat = new Decl("Float", 0, false)
  val dText = new Decl("Text", 0, false)
  val dType = new Decl("Type", 0, false)
  val dArray = new Decl("Array", 1, false)
  val dEff = new Decl("Eff", 2, false)
  val dIoEff = new Decl("Io", 0, false)
  val dRegex = new Decl("Regex", 0, false)
  val dBytes = new Decl("Bytes", 0, false)
  val dSeed = new Decl("Seed", 0, false)
  val dMap = new Decl("Map", 2, false)
  val dSet = new Decl("Set", 1, false)
  val maxDepth = 64

  var effectDecls: List[Decl] = List(dIoEff)
  def isEffect(d: Decl): Boolean = effectDecls.exists(_ eq d)
  def ioRow(): Ty = new TExt(new TCon(dIoEff, Nil), TEmpty)
  def isEffType(t: Ty): Boolean = prune(t) match
    case c: TCon => c.d eq dEff
    case _ => false

  val baseTenv: Map[String, TDef] =
    List(dNum, dFloat, dText, dBytes, dType, dArray, dEff, dRegex, dSeed, dMap, dSet).map(d => d.dname -> TDef.D(d)).toMap +
      ("Io" -> TDef.Alias(1, new TCon(dEff, List(ioRow(), new TParam(0)))))

  // ---- state ----
  var level = 0
  var scope: List[Frame] = Nil
  val localCount = mutable.HashMap[String, Int]()
  var pending: List[Ph] = Nil
  val globals = mutable.HashMap[String, Entry]()          // prelude names
  var root = new Ns(Nil, null)
  var curNs: Ns = null                                     // namespace being checked (null for the prelude)
  var localTypes: Map[String, TDef] = Map.empty
  var tenv: Map[String, TDef] = baseTenv
  val codes = mutable.LinkedHashMap[String, Core]()       // the code of each global slot
  var inPrelude = true
  val warnings = mutable.ListBuffer[Diag.Warn]()
  var defVm = new VarMap(1)
  var preludeGlobals: mutable.HashMap[String, Entry] = null
  val preludePrefix = "#prelude."
  val rootPrefix = "#root."
  var preludeTenv: Map[String, TDef] = null
  var curDicts: DictFrame = null

  private[rana] var idCounter = 0
  def freshId(): Int = { idCounter += 1; idCounter }

  private[rana] var slotCounter = 0
  /** a new global slot; the key is unique */
  def newSlot(name: String): String =
    if !codes.contains(name) then { codes(name) = null; name }
    else
      slotCounter += 1
      val k = s"$name#$slotCounter"
      codes(k) = null
      k

  def warn(p: Pos, code: String, msg: String): Unit = if !inPrelude then warnings += Diag.Warn(p, code, msg)
  def tErr(p: Pos, code: String, msg: String): Nothing = Diag.typeErr(p, code, msg)

  // ---- frames ----
  def pushFrame(f: Frame): Unit = scope = f :: scope
  def popFrame(): Unit = scope = scope.tail
  private def frameNames(f: Frame): List[String] = f match
    case Frame.FBind(b) => List(b.bname)
    case Frame.FGroup(frs) => frs.toList.map(_.bname)
    case _ => Nil
  def pushBindFrame(f: Frame): Unit =
    frameNames(f).foreach(n => localCount(n) = localCount.getOrElse(n, 0) + 1)
    pushFrame(f)
  def popBindFrame(): Unit =
    val f = scope.head
    frameNames(f).foreach { n =>
      localCount.get(n) match
        case Some(c) if c > 1 => localCount(n) = c - 1
        case _ => localCount.remove(n)
    }
    scope = scope.tail
  def resetScope(l: List[Frame]): Unit =
    scope = l
    localCount.clear()
    l.foreach(f => frameNames(f).foreach(n => localCount(n) = localCount.getOrElse(n, 0) + 1))
  def locallyBound(name: String): Boolean = localCount.contains(name)

  def setLevel(l: Int): Unit = level = l

  // ---- names ----
  def hasPrefix(pre: String, s: String): Boolean = s.length > pre.length && s.startsWith(pre)
  def dropPrefix(pre: String, s: String): String = s.substring(pre.length)
  def fullName(path: List[String], n: String): String = (path :+ n).mkString(".")
  def isPrefix(pre: List[String], l: List[String]): Boolean = l.startsWith(pre)
  def lastPart(n: String): String = n.lastIndexOf('.') match
    case -1 => n
    case k => n.substring(k + 1)
  def shownName(n: String): String =
    if hasPrefix(rootPrefix, n) then dropPrefix(rootPrefix, n)
    else if hasPrefix(preludePrefix, n) then dropPrefix(preludePrefix, n)
    else n

  def lookupChainNs[A](get: (Ns, String) => Option[A], ns: Ns, name: String): Option[(Ns, A)] =
    get(ns, name) match
      case Some(e) => Some((ns, e))
      case None => if ns.nparent != null then lookupChainNs(get, ns.nparent, name) else None

  def descend[A](get: (Ns, String) => Option[A], start: Ns, segs: List[String]): Option[(Ns, A)] =
    def go(ns: Ns, l: List[String]): Option[(Ns, A)] = l match
      case s :: (rest @ (_ :: _)) if ns.nchildren.contains(s) => go(ns.nchildren(s), rest)
      case List(n) if ns ne start => get(ns, n).map(e => (ns, e))
      case _ => None
    go(start, segs)

  def nsOwner(cur: Ns, first: String): Ns =
    if cur.nchildren.contains(first) then cur
    else if cur.nparent != null then nsOwner(cur.nparent, first)
    else null

  val deprecated = mutable.HashMap[(List[String], String), String]()

  private def warnDeprecated(p: Pos, cur: Ns, found: Ns, name: String): Unit =
    val last = lastPart(name)
    deprecated.get((found.npath, last)) match
      case Some(desc) if !isPrefix(found.npath, cur.npath) =>
        warnings += Diag.Warn(p, "W0001", s"${fullName(found.npath, last)} is deprecated. $desc")
      case _ => ()

  def lookupName[A](get: (Ns, String) => Option[A], cur: Ns, name: String, pos: Pos = null): Option[(Ns, A, Boolean)] =
    val r = lookupNameRaw(get, cur, name)
    (r, pos) match
      case (Some((f, _, q)), p) if p != null =>
        warnDeprecated(p, cur, f, name)
        val last = lastPart(name)
        if q && last.nonEmpty && last(0) == '_' && !isPrefix(f.npath, cur.npath) then
          tErr(p, "E0445", s"`${if hasPrefix(rootPrefix, name) then dropPrefix(rootPrefix, name) else name}` is a private name (it starts with `_`) and cannot be referenced from outside the namespace `${f.npath.mkString(".")}`")
      case _ => ()
    r

  private def lookupNameRaw[A](get: (Ns, String) => Option[A], cur: Ns, name: String): Option[(Ns, A, Boolean)] =
    if hasPrefix(rootPrefix, name) then
      descend(get, root, dropPrefix(rootPrefix, name).split("\\.", -1).toList).map((ns, e) => (ns, e, true))
    else if name.contains('.') then
      val segs = name.split("\\.", -1).toList
      nsOwner(cur, segs.head) match
        case null => None
        case owner => descend(get, owner, segs).map((f, e) => (f, e, true))
    else
      lookupChainNs(get, cur, name) match
        case Some((ns, e)) if ns ne root => Some((ns, e, false))
        case _ => None

  def privateViolation(found: Ns, qualified: Boolean, name: String): Boolean =
    val last = lastPart(name)
    qualified && last.nonEmpty && last(0) == '_' && curNs != null && !isPrefix(found.npath, curNs.npath)

  def preludeValue(name: String): Option[Entry] =
    if preludeGlobals != null then preludeGlobals.get(name) else globals.get(name)

  /** a user namespace hides an initial-environment namespace of the same name */
  def hiddenInitial(name: String): Boolean =
    (name.indexOf('.'), curNs) match
      case (k, cur) if k >= 0 && cur != null => nsOwner(cur, name.substring(0, k)) != null
      case _ => false

  /** value names: namespaces from inside out, dotted names, then the initial environment */
  def resolveValueFull(name: String, pos: Pos = null): Option[(Entry, Option[(Ns, Boolean)])] =
    if curNs == null then globals.get(name).map(e => (e, None))
    else
      lookupName((ns, n) => ns.ndefs.get(n), curNs, name, pos) match
        case Some((f, e, q)) => Some((e, Some((f, q))))
        case None =>
          if hasPrefix(rootPrefix, name) || hiddenInitial(name) then None
          else preludeValue(name).map(e => (e, None))

  def resolveValue(name: String): Option[Entry] = resolveValueFull(name).map(_._1)

  def allInsts(g: Group): List[Instance] =
    if g.gparent == null then g.insts
    else g.insts ++ allInsts(g.gparent).filter(i => !g.insts.exists(o => alphaEq(o.ischeme.sty, i.ischeme.sty)))

  def warnHidesEntry(name: String, p: Pos, e: Option[Entry]): Unit = e match
    case Some(Entry.EGroup(g)) if allInsts(g).nonEmpty =>
      warn(p, "W0002", s"the new binding of `$name` hides `$name`, a name with implementations (the implementations of the original name are unchanged)")
    case _ => ()

  def warnHides(name: String, p: Pos): Unit = warnHidesEntry(name, p, resolveValue(name))

  def isTypeName(n: String): Boolean =
    def upper(c: Char) = c >= 'A' && c <= 'Z'
    def upperAt(k: Int) = k < n.length && (upper(n(k)) || (n(k) == '_' && k + 1 < n.length && upper(n(k + 1))))
    n == "->" || upperAt(0) || (n.contains('.') && upperAt(n.lastIndexOf('.') + 1))

  def isHoleVar(v: TVar): Boolean = v.hint != null && v.hint.length > 1 && v.hint(0) == '_'

  def pctInvalid(n: String): Boolean =
    n.length > 1 && n(0) == '%' && n.substring(1).forall(_.isDigit) && n(1) == '0'

  def pctIndex(n: String): Option[Int] =
    if n.length > 1 && n(0) == '%' && n.substring(1).forall(_.isDigit) then
      if n(1) == '0' then None
      else Some(if n.length > 10 then Int.MaxValue else math.min(n.substring(1).toLong, Int.MaxValue.toLong).toInt)
    else None

  def checkPct(name: String, p: Pos): Unit =
    if pctInvalid(name) then tErr(p, "E0401", s"`$name`: `%` must be followed by a decimal number without a leading 0")

  // ---- messages ----
  def editDistance(a: String, b: String, swaps: Boolean = true): Int =
    val la = a.length
    val lb = b.length
    val d = Array.ofDim[Int](la + 1, lb + 1)
    for i <- 0 to la do d(i)(0) = i
    for j <- 0 to lb do d(0)(j) = j
    for i <- 1 to la; j <- 1 to lb do
      val c = if a(i - 1) == b(j - 1) then 0 else 1
      d(i)(j) = math.min(math.min(d(i - 1)(j) + 1, d(i)(j - 1) + 1), d(i - 1)(j - 1) + c)
      if swaps && i > 1 && j > 1 && a(i - 1) == b(j - 2) && a(i - 2) == b(j - 1) then d(i)(j) = math.min(d(i)(j), d(i - 2)(j - 2) + 1)
    d(la)(lb)

  def similarName(n: String): Option[String] =
    val cands = mutable.LinkedHashSet[String]()
    def add(c: String) = if c.nonEmpty && c(0) != '#' && !c.contains('#') && c != n then cands += c
    globals.keys.foreach(add)
    PrimSigs.table.keys.foreach(add)
    def walk(ns: Ns): Unit =
      ns.ndefs.keys.foreach(k => if k.nonEmpty && k(0) != '_' then add(fullName(ns.npath, k)))
      ns.nchildren.values.foreach(walk)
    walk(root)
    var up = curNs
    while up != null do { up.ndefs.keys.foreach(add); up = up.nparent }
    val last = lastPart(n)
    val limit = if last.length <= 4 then 1 else 2
    def word(c: String) = c.nonEmpty && (c(0).isLetter && c(0) < 128 || c(0) == '_')
    def nsOf(c: String) = c.lastIndexOf('.') match
      case -1 => ""
      case k => c.substring(0, k)
    val sameNs = cands.exists(c => nsOf(n) != "" && nsOf(c) == nsOf(n))
    def starts(c: String) = c.length > n.length && c.startsWith(n)
    if n.length < 3 || !word(n) then None
    else
      var best: Option[((Int, Boolean, String), String)] = None
      cands.foreach { c =>
        if !(math.abs(c.length - n.length) > limit || !word(c) || hiddenInitial(c) || (sameNs && nsOf(c) != nsOf(n))) then
          val d = editDistance(n, c)
          val key = (d, !starts(c), c)
          if d <= limit then
            best match
              case Some((bk, _)) if Ordering[(Int, Boolean, String)].lteq(bk, key) => ()
              case _ => best = Some((key, c))
      }
      best.map(_._2)

  def removedName(n: String): Option[String] =
    def use(x: String) = Some(s"use `$x`")
    val ops = List("add" -> "+", "sub" -> "-", "mul" -> "*", "div" -> "/", "mod" -> "mod", "pow" -> "^", "neg" -> "~",
      "eq?" -> "=", "lt?" -> "<", "gt?" -> ">", "le?" -> "<=", "ge?" -> ">=")
    val (ns, base) = n.lastIndexOf('.') match
      case -1 => ("", n)
      case i => (n.substring(0, i), n.substring(i + 1))
    n match
      case "List.filter" | "Array.filter" | "Set.filter" => use("filter")
      case "Map.filter" => Some("use `filter`, which keeps the pairs whose values satisfy the predicate, or `Map.filter-with-key`")
      case "List.length" | "Array.length" | "Text.length" | "Set.size" | "Map.size" | "Bytes.length" => use("length")
      case "Array.to-list" | "Set.to-list" => use("to-list")
      case "Map.values" => Some("use `to-list`, which gives the values in the order of the keys")
      case "Text.chars" => use("Text.graphemes")
      case "List.concat-map" => Some("use `then`, or `flatten (map f xs)`")
      case "Array.concat-map" => Some("use `flatten (map f xs)`")
      case "List.concat" | "Array.concat" | "Maybe.flatten" | "Result.flatten" => use("flatten")
      case "List.append" | "Array.append" | "Text.concat" | "Bytes.concat" => use("cat")
      case "List.empty?" | "Array.empty?" | "Text.empty?" => use("empty?")
      case "List.reverse" | "Array.reverse" | "Text.reverse" => use("reverse")
      case "List.of" => Some("a list is already a list: use it as it is")
      case "Maybe.get-or" | "Result.get-or" => use("get-or")
      case "Io.all" => use("collect")
      case "Io.seed" => Some("random numbers are the effect `Random`: use `Random.with-io` or `Random.with-seed`")
      case "Num.to-text" | "Float.to-text" => use("display")
      case "inf" => use("Float.inf")
      case "-inf" => use("~ Float.inf")
      case "nan" => use("Float.nan")
      case "List.has?" | "Array.has?" | "Set.has?" => use(ns + ".contains?")
      case "Map.has?" => use("Map.contains-key?")
      case "List.map-index" | "Array.map-index" => use(ns + ".map-with-index")
      case "Map.to-list" => use("Map.to-pairs")
      case "Pair.fst" => use("Pair.first")
      case "Pair.snd" => use("Pair.second")
      case "Bytes.to-list" => use("Bytes.to-nums")
      case _ if (ns == "Num" || ns == "Float") && ops.exists(_._1 == base) => use(ops.find(_._1 == base).get._2)
      case _ if (ns == "Num" || ns == "Float" || ns == "Text") && List("eq?", "lt?", "gt?", "le?", "ge?", "eq", "lt", "gt", "le", "ge").contains(base) =>
        use(ops.find(_._1 == (if base.last == '?' then base else base + "?")).get._2)
      case _ => None

  def foreignHint(n: String): Option[String] = n match
    case "let" | "var" | "val" | "const" => Some("to bind a name, use a block: `{ x: 1, + x x, }`")
    case "fn" | "fun" | "func" | "function" | "lambda" | "def" => Some("write a function as `\\x. body`")
    case "return" => Some("the value of a function is its body; there is no `return`")
    case "then" | "else" => Some("to choose between two values, write `case condition | True -> a | False -> b`")
    case "true" | "false" => Some("the values of Bool are `True` and `False`")
    case "null" | "nil" | "none" | "undefined" => Some("an optional value is a `Maybe`: `Some x` or `None`")
    case "print" | "println" | "puts" | "printf" => Some("print with `Io.print`, in an entry of type `Eff {Io} a`")
    case _ => None

  def unifyAt(a: Ty, b: Ty, p: Pos, what: String): Unit =
    try unify(a, b)
    catch
      case _: UnifyFail =>
        val names = new Names
        val sa = show(a, names)
        val sb = show(b, names)
        tErr(p, "E0402", s"$what: `$sa` and `$sb` do not match")

  def flowAt(expected: Ty, actual: Ty, p: Pos, what: String): Unit =
    try unifyFlow(expected, actual)
    catch
      case _: UnifyFail =>
        val names = new Names
        val se = show(expected, names)
        val sa = show(actual, names)
        val hint = (prune(expected), prune(actual)) match
          case (c: TCon, _: TFun) if c.d.isSum => " (a function value becomes a sum type value only when checked against a sum type annotation)"
          case (_: TFun, c: TCon) if c.d.isSum => " (sum types and function types are different; a sum type value can be matched only at the head of a function application)"
          case _ => ""
        tErr(p, "E0403", s"$what: where `$se` is expected, a value of type `$sa` cannot be used$hint")

  def checkAt(expected: Ty, actual: Ty, p: Pos, what: String): Unit =
    try unifyCheck(expected, actual)
    catch
      case _: UnifyFail =>
        val names = new Names
        val se = show(expected, names)
        val sa = show(actual, names)
        def returnsSum(t: Ty): Boolean = prune(t) match
          case TFun(_, b) => returnsSum(b)
          case c: TCon => c.d.isSum
          case _ => false
        val hint = if returnsSum(expected) then " (a sum type value definition must return the result type r of the arm call as is)" else ""
        tErr(p, "E0404", s"$what: the annotation `$se` and the definition `$sa` do not match$hint")

  def newPh(group: Group, t: Ty, p: Pos, frame: DictFrame, depth: Int = 0): Ph = new Ph(new HoleRef, group, t, frame, p, depth)

  def addPh(group: Group, t: Ty, p: Pos): Ph =
    val ph = newPh(group, t, p, curDicts)
    pending = ph :: pending
    ph

  def beginDef(): Unit =
    curDicts = new DictFrame(() => freshId())
    resetScope(List(Frame.FDicts(curDicts)))
    setLevel(1)
    pending = Nil
    pendingApps = Nil
    defVm = new VarMap(1)

  def endDef(): Unit =
    clearTrail()
    resetScope(Nil)
    setLevel(0)
    pending = Nil

  def instantiate(lvl: Int, sch: Scheme): (Ty, List[(Group, Ty)], List[(TVar, Ty)]) =
    val mapping = mutable.ListBuffer[(TVar, Ty)]()
    val f: Ty => Ty = {
      case v: TVar if v.level == generic =>
        mapping.find(_._1 eq v) match
          case Some((_, n)) => n
          case None =>
            val n = freshVar(lvl, v.hint)
            mapping += ((v, n))
            n
      case _ => null
    }
    val ty = copyType(sch.sty)(f)
    val cons = sch.cons.map((g, ct) => (g, copyType(ct)(f)))
    (ty, cons, mapping.toList)

  /** a computation with fewer effects can be used where more are allowed: closed rows at positive positions get a tail */
  def openRows(t: Ty): Ty =
    def go(pos: Boolean, t1: Ty): Ty = prune(t1) match
      case TFun(a, b) => new TFun(go(!pos, a), go(pos, b))
      case TCon(d, List(row, a)) if d eq dEff => new TCon(d, List(if pos then openRow(row) else row, go(pos, a)))
      case t => t
    def openRow(r: Ty): Ty = prune(r) match
      case TExt(l, rest) => new TExt(l, openRow(rest))
      case TEmpty => freshVar(level, "r")
      case t => t
    go(true, t)

  /** the inverse of openRows at generalization: a row tail that occurs once, where openRows opens it, is closed */
  def closeRows(ts: List[Ty]): Unit =
    val count = mutable.HashMap[Int, Int]()
    val seen = new IdSet[Ty]
    val manySeen = new IdSet[Ty]
    def many(t1: Ty): Unit = prune(t1) match
      case v: TVar => count(v.vid) = 2
      case t if composite(t) && manySeen.contains(t) => ()
      case t =>
        if composite(t) then manySeen.add(t)
        t match
          case TCon(_, args) => args.foreach(many)
          case TFun(a, b) => many(a); many(b)
          case TApp(a, b) => many(a); many(b)
          case TExt(a, b) => many(a); many(b)
          case _ => ()
    def cnt(t1: Ty): Unit = prune(t1) match
      case v: TVar => count(v.vid) = count.getOrElse(v.vid, 0) + 1
      case t if composite(t) && seen.contains(t) => many(t)
      case t =>
        if composite(t) then seen.add(t)
        t match
          case TCon(_, args) => args.foreach(cnt)
          case TFun(a, b) => cnt(a); cnt(b)
          case TApp(a, b) => cnt(a); cnt(b)
          case TExt(a, b) => cnt(a); cnt(b)
          case _ => ()
    ts.foreach(cnt)
    def go(pos: Boolean, t1: Ty): Unit = prune(t1) match
      case TFun(a, b) => go(!pos, a); go(pos, b)
      case TCon(d, List(row, a)) if d eq dEff =>
        if pos then
          rowTail(row) match
            case v: TVar if v.level > 0 && v.level != generic && count.get(v.vid).contains(1) => v.link = TEmpty
            case _ => ()
        go(pos, a)
      case _ => ()
    ts.foreach(go(true, _))

  def replaceRigids(pairs: List[(TRigid, TVar)], t: Ty): Ty =
    copyType(t) {
      case r: TRigid => pairs.find(_._1 eq r).map(_._2).orNull
      case _ => null
    }

  // ---- type expressions ----
  def vmGet(vm: VarMap, name: String): Ty =
    if name == "_" then
      val v = freshVar(vm.vlevel)
      vm.order = v :: vm.order
      v
    else
      vm.vars.find(_._1 == name) match
        case Some((_, v)) => v
        case None =>
          val v = freshVar(vm.vlevel, name)
          vm.vars = (name, v) :: vm.vars
          vm.order = v :: vm.order
          v

  def resolveType(name: String, p: Pos): Option[TDef] =
    def preludeTypes = if preludeTenv != null then preludeTenv else tenv
    if hasPrefix(preludePrefix, name) then preludeTypes.get(dropPrefix(preludePrefix, name))
    else
      localTypes.get(name) match
        case Some(d) => Some(d)
        case None =>
          if curNs == null then tenv.get(name)
          else
            lookupName((ns, n) => ns.ntypes.get(n), curNs, name, p) match
              case Some((_, TEntry.TDone(d), _)) => Some(d)
              case Some((_, TEntry.TAlias(a), _)) => Some(forceAlias(name, a, p))
              case None => if hasPrefix(rootPrefix, name) then None else tenv.get(name)

  def forceAlias(name: String, a: AliasDef, p: Pos): TDef = a.astate match
    case 2 => a.done
    case 1 => tErr(p, "E0405", s"the alias `$name` contains itself; define recursive types with `Sum`")
    case _ =>
      a.astate = 1
      val saved = curNs
      curNs = a.ans
      val t = try convType(None, a.abody, nparams = Some(a.an)) finally curNs = saved
      val d = TDef.Alias(a.an, t)
      a.astate = 2
      a.done = d
      d

  def visibleTypeNames(): List[String] =
    val acc = mutable.ListBuffer[String]()
    acc ++= (if preludeTenv != null then preludeTenv else tenv).keys
    var ns = curNs
    while ns != null do { acc ++= ns.ntypes.keys; ns = ns.nparent }
    acc.toList.filter(n => n.nonEmpty && n(0) != '#')

  def closestType(name: String): String =
    val short = lastPart(name)
    var best: Option[(String, Int)] = None
    visibleTypeNames().foreach { n =>
      val d = editDistance(short.toLowerCase, n.toLowerCase, swaps = false)
      best match
        case Some((_, bd)) if bd <= d => ()
        case _ => best = Some((n, d))
    }
    best match
      case Some((n, d)) if d <= math.max(1, short.length / 3) && n != short => s" (did you mean `$n`?)"
      case _ => ""

  def typeApp(name: String, args: List[Ty], p: Pos, partial: Boolean = false): Ty =
    resolveType(name, p) match
      case None =>
        val shown = if hasPrefix(rootPrefix, name) then dropPrefix(rootPrefix, name) else name
        tErr(p, "E0406", s"the type `$shown` is not defined${closestType(name)}")
      case Some(TDef.D(d)) =>
        val n = args.length
        if isEffect(d) then
          tErr(p, "E0532", s"`${d.dname}` is an effect, not a type (write it in the effect row of `Eff`, like `Eff {${d.dname}} a`)")
        if d.arity != n && !(partial && n < d.arity) then
          tErr(p, "E0407", s"the type `${d.dname}` takes ${d.arity} arguments ($n given)")
        if d eq dEff then
          args match
            case r :: _ =>
              prune(r) match
                case _: TExt | TEmpty | _: TVar | _: TRigid => ()
                case _ => tErr(p, "E0533", "the first argument of `Eff` is an effect row, like `{Io}` or `{(Fail e) ..r}`")
            case Nil => ()
        new TCon(d, args)
      case Some(TDef.Alias(n, tmpl)) =>
        if n != args.length then tErr(p, "E0407", s"the type `$name` takes $n arguments (${args.length} given)")
        substParams(tmpl, args)

  def genVarsOf(t0: Ty): List[TVar] =
    val seen = mutable.ListBuffer[TVar]()
    def go(t1: Ty): Unit = prune(t1) match
      case v: TVar if v.level == generic => if !seen.exists(_ eq v) then seen += v
      case TFun(a, b) => go(a); go(b)
      case TCon(_, args) => args.foreach(go)
      case TApp(f, x) => go(f); go(x)
      case _ => ()
    go(t0)
    seen.toList

  // ---- (has name...) (A61) ----
  val hasInfo = mutable.ListBuffer[(Decl, List[Group])]()
  val hasAdded = mutable.ListBuffer[(Group, Instance)]()
  def isHasDecl(d: Decl): Boolean = hasInfo.exists(_._1 eq d)
  def hasGroups(d: Decl): List[Group] = hasInfo.find(_._1 eq d).get._2

  def hasInside(t0: Ty): Boolean =
    hasInfo.nonEmpty && {
      val seen = new IdSet[Ty]
      def go(t1: Ty): Boolean = prune(t1) match
        case TCon(d, Nil) => isHasDecl(d)
        case t if composite(t) && seen.contains(t) => false
        case t =>
          if composite(t) then seen.add(t)
          t match
            case TFun(a, b) => go(a) || go(b)
            case TApp(a, b) => go(a) || go(b)
            case TExt(a, b) => go(a) || go(b)
            case TCon(_, args) => args.exists(go)
            case _ => false
      go(t0)
    }

  def resetHas(): Unit =
    hasAdded.foreach((g, i) => g.insts = g.insts.filter(_ ne i))
    hasAdded.clear()
    hasInfo.clear()

  /** the argument position k (of n) where the hole of g's declaration is the whole argument and nowhere else */
  def hasPosition(g: Group): Option[(TVar, Int, Int)] =
    genVarsOf(g.gscheme.sty).filter(isHoleVar) match
      case List(h) =>
        def params(t: Ty): (List[Ty], Ty) = prune(t) match
          case TFun(a, b) => val (ps, r) = params(b); (a :: ps, r)
          case r => (Nil, r)
        val (ps, r) = params(g.gscheme.sty)
        def occurs(t: Ty) = freeVars(t).exists(_ eq h)
        val direct = ps.zipWithIndex.collect { case (p, i) if (prune(p) match { case v: TVar => v eq h; case _ => false }) => i }
        direct match
          case List(k) if !occurs(r) && ps.zipWithIndex.forall((p, i) => i == k || !occurs(p)) => Some((h, k, ps.length))
          case _ => None
      case _ => None

  def hasType(named: List[(Group, String, Pos)], p: Pos): Ty =
    val gs = named.map(_._1).distinctBy(_.gname).sortBy(_.gname)
    hasInfo.find((_, gs1) => gs1.length == gs.length && gs1.lazyZip(gs).forall(_ eq _)) match
      case Some((d, _)) => new TCon(d, Nil)
      case None =>
        val d = new Decl("(has " + gs.map(_.gname).mkString(" ") + ")", 0, false)
        hasInfo += ((d, gs))
        val self = new TCon(d, Nil)
        gs.zipWithIndex.foreach { (g, i) =>
          hasPosition(g) match
            case None => ()
            case Some((h, k, n)) =>
              val itype = copyType(g.gscheme.sty) {
                case v: TVar if v eq h => self
                case _ => null
              }
              val slot = newSlot(g.gname + " @" + d.dname)
              val ids = (0 until n).map(_ => freshId()).toList
              val args = ids.zipWithIndex.map((id, j) =>
                if j == k then Core.App(Core.Prim("#has-get:0", p), List(Core.Local(id, p)), p) else Core.Local(id, p))
              codes(slot) = Core.Lam(ids, Core.App(Core.App(Core.Prim(s"#has-get:${i + 1}", p), List(Core.Local(ids(k), p)), p), args, p))
              val inst = new Instance(g, false, slot, new Scheme(itype))
              inst.gens = genVarsOf(itype)
              g.insts = g.insts :+ inst
              hasAdded += ((g, inst))
        }
        self

  def hasNames(items: List[E]): List[(Group, String, Pos)] =
    val seen = mutable.HashSet[String]()
    items.map { it =>
      val (n, np) = it match
        case E.Var(n, np) => (n, np)
        case e => tErr(e.pos, "E0555", "write names after `has`, such as `(has inspect display)`")
      val shown = shownName(n)
      val g = (if curNs == null then globals.get(n) else resolveValue(n)) match
        case Some(Entry.EGroup(g)) => if g.gparent != null then g.gparent else g
        case _ => tErr(np, "E0556", s"`(has $shown)`: `$shown` is not a name with per-type implementations")
      if seen(g.gname) then tErr(np, "E0557", s"`$shown` is written twice in `(has ...)`")
      seen += g.gname
      if genVarsOf(g.gscheme.sty).count(isHoleVar) > 1 then
        tErr(np, "E0567", s"`$shown` cannot be listed in `(has ...)`: its declaration `${show(g.gscheme.sty)}` has two or more kinds of holes (A58)")
      if hasPosition(g).isEmpty then
        tErr(np, "E0558", s"`$shown` cannot be listed in `(has ...)`: the hole of its declaration `${show(g.gscheme.sty)}` must be one whole argument, and must not be in the result or another argument")
      (g, shown, np)
    }

  def convType(vm: Option[VarMap], e: E, nparams: Option[Int] = None, partial: Boolean = false): Ty = e match
    case E.App(E.Var("#ann", _), List(t), _) => convType(vm, t, nparams, partial)
    case E.Var(name, p) =>
      pctIndex(name) match
        case Some(k) =>
          nparams match
            case None => tErr(p, "E0430", "a type parameter cannot be used here")
            case Some(n) =>
              if k < 1 || k > n then tErr(p, "E0409", s"there is no argument for `$name`")
              new TParam(k - 1)
        case None =>
          if name == "Sum" || name == "Fields" then tErr(p, "E0438", s"`$name` is not a type that can be written")
          if name == "->" then tErr(p, "E0411", "`->` needs an argument type and a return type")
          if isTypeName(name) then typeApp(name, Nil, p, partial)
          else vm match
            case None => tErr(p, "E0412", s"the type variable `$name` cannot be used here")
            case Some(vm) => vmGet(vm, name)
    case E.App(E.Var("#has", _), items, p) => hasType(hasNames(items), p)
    case E.App(E.Var("#row", _), items, p) =>
      val rev = items.reverse
      val tail = rev.head match
        case E.Var("#closed", _) => TEmpty
        case t => convType(vm, t, nparams)
      val labels = rev.tail.reverse.map { item =>
        val (name, args, ip) = item match
          case E.Var(n, p1) => (n, Nil, p1)
          case E.App(E.Var(n, p1), a, _) => (n, a, p1)
          case e => tErr(e.pos, "E0534", "write an effect name in an effect row")
        val d = resolveType(name, ip) match
          case Some(TDef.D(d)) if isEffect(d) => d
          case Some(TDef.Alias(_, _)) if name == "Io" || name == "#prelude.Io" => dIoEff
          case Some(_) => tErr(ip, "E0535", s"`$name` is a type, not an effect (an effect row holds effects such as `Io` and `Fail e`)")
          case None => tErr(ip, "E0536", s"the effect `$name` is not defined")
        if args.length != d.arity then tErr(ip, "E0537", s"the effect `$name` takes ${d.arity} arguments (${args.length} given)")
        new TCon(d, args.map(convType(vm, _, nparams)))
      }
      def dup(l: List[TCon]): Option[Decl] = l match
        case c :: rest => if rest.exists(_.d eq c.d) then Some(c.d) else dup(rest)
        case Nil => None
      dup(labels).foreach(d => tErr(p, "E0538", s"the effect `${d.dname}` appears twice in an effect row"))
      labels.foldRight(tail)((l, acc) => new TExt(l, acc))
    case E.App(E.Var("->", _), args, p) =>
      if args.length < 2 then tErr(p, "E0411", "`->` needs an argument type and a return type")
      val ts = args.map(convType(vm, _, nparams))
      funChain(ts.init, ts.last)
    case E.App(E.Var(name, _), _, p) if name == "Sum" || name == "Fields" =>
      tErr(p, "E0438", s"`$name` is not a type that can be written")
    case E.App(E.Var(name, _), args, p) if isTypeName(name) =>
      typeApp(name, args.map(convType(vm, _, nparams)), p, partial)
    case E.App(E.Var(name, vp), args, _) if pctIndex(name).isEmpty =>
      vm match
        case None => tErr(vp, "E0412", s"the type variable `$name` cannot be used here")
        case Some(vm1) => args.foldLeft(vmGet(vm1, name))((f, a) => new TApp(f, convType(vm, a, nparams)))
    case e => tErr(e.pos, "E0413", "invalid type expression")

  def annotationScheme(e: E): Scheme =
    val vm = new VarMap(generic)
    new Scheme(convType(Some(vm), e))

  val reservedTypes = List("Type", "Num", "Float", "Text", "Bytes", "Array", "Io", "->", "Sum", "Fields")

  def hidesPreludeValue(n: String): Boolean =
    n.nonEmpty && n(0) != '#' && preludeGlobals != null && (preludeGlobals.get(n) match
      case Some(Entry.EGroup(_)) | None => false
      case Some(_) => true)

  def hidesPreludeType(n: String): Boolean = preludeTenv != null && preludeTenv.contains(n) && !reservedTypes.contains(n)

  def defineType(name: String, rhs: E): Unit =
    def add(n: String, d: TDef): Unit =
      if curNs != null then curNs.ntypes(n) = TEntry.TDone(d) else tenv = tenv.updated(n, d)
    if reservedTypes.contains(name) then tErr(rhs.pos, "E0415", s"`$name` is a core type of the language and cannot be defined")
    val (n, body) = rhs match
      case E.Lam(params, body, _) =>
        params.foreach {
          case E.Var("Type", _) => ()
          case p => tErr(p.pos, "E0416", "only `Type` is supported as a parameter of a type definition")
        }
        (params.length, body)
      case _ => (0, rhs)
    val head = body match
      case E.App(f, _, _) => f
      case b => b
    head match
      case E.Var("Sum", _) =>
        val d = new Decl(name, n, true)
        add(name, TDef.D(d))
        val ctors = body match
          case E.App(_, args, _) => args
          case _ => Nil
        if ctors.isEmpty then tErr(body.pos, "E0417", "`Sum` needs at least one `(Fields ...)`")
        d.cnames = ds.sumTable.get(name).map(_.ctors.map(c => lastPart(c._1))).getOrElse(Nil)
        d.ctors = ctors.map {
          case E.Var("Fields", _) => Nil
          case E.App(E.Var("Fields", _), fs, _) => fs.map(convType(None, _, nparams = Some(n)))
          case c => tErr(c.pos, "E0418", "write the arguments of `Sum` as `(Fields ...)`")
        }
      case _ =>
        def mentions(e: E): Boolean = e match
          case E.Var(v, _) => v == name
          case E.App(f, args, _) => mentions(f) || args.exists(mentions)
          case _ => false
        if mentions(body) then tErr(body.pos, "E0405", s"the alias `$name` contains itself; define recursive types with `Sum`")
        add(name, TDef.Alias(n, convType(None, body, nparams = Some(n))))

  def defineEffect(name: String, k: Int, p: Pos): Unit =
    if reservedTypes.contains(name) then tErr(p, "E0415", s"`$name` is a core type of the language and cannot be defined")
    val d = new Decl(name, k, false)
    effectDecls = d :: effectDecls
    if curNs != null then curNs.ntypes(name) = TEntry.TDone(TDef.D(d)) else tenv = tenv.updated(name, TDef.D(d))

  private val primTypeCache = mutable.HashMap[String, Scheme]()

  def primType(name: String, sig: String): Ty =
    val sch = primTypeCache.getOrElseUpdate(name, {
      val src = new Source(s"<builtin $name>", sig)
      val savedNs = curNs
      val savedLocal = localTypes
      curNs = null
      localTypes = Map.empty
      try
        val toks = rana.syntax.Lexer.tokenize(src, internal = true)
        val ty = new rana.syntax.Parser(toks, new rana.syntax.TypeNames, true).parseType()
        annotationScheme(ds.lowerTy(Nil, Nil, ty))
      finally
        curNs = savedNs
        localTypes = savedLocal
    })
    instantiate(level, sch)._1

/** what a reference refers to (records for rana lsp) */
enum RefTarget:
  case TLocal(p: Pos)          // a binding inside an expression, at its definition
  case TGlobal(full: String)   // a namespace name
  case TPrelude(name: String)  // a name of the initial environment

/** records for tools (rana lsp), collected for user sources while `on` is true */
object Record:
  var on = false
  val refs = mutable.ListBuffer[(Pos, String, RefTarget, Ty)]()
  val locals = mutable.ListBuffer[(Pos, String, Ty)]()
  val defs = mutable.ListBuffer[(String, Pos)]()
  /** the checker of the last check (its report, even after an error) */
  var last: Checker = null
  def clear(): Unit = { refs.clear(); locals.clear(); defs.clear(); last = null }
