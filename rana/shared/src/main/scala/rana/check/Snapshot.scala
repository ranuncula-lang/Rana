package rana.check

import rana.{Diag, Pos, Source}
import rana.core.*
import rana.eval.{BytesV, FloatV, Num, Ratio, Small, Text}
import rana.front.*
import rana.platform.Platform
import rana.syntax.{NumV, Where}
import scala.collection.mutable

/** The checked prelude as bytes: the state of the desugarer and of the checker after the prelude, and the prelude's
  * code already simplified (rana.ir.Opt). Made when Rana is built (rana.GenPrelude) and read at every start instead
  * of reading, lowering and checking the prelude again; the same bytes serve the JVM and the browser build.
  *
  * The format is a graph of objects in which sharing (and so identity: type variables, holes, groups) is kept: each
  * object is written once, later uses refer to it by number. An object with state that can point back to it (a
  * group and its implementations, a type variable and its link) is numbered before that state is written. */
object Snapshot:
  /** changed whenever the format or the state it holds changes */
  val formatVersion = 2

  /** GenPrelude RANA_SNAPSHOT_SIZES=1: the size of each field written */
  var sizes = false

  /** a hash of the prelude text and the format: a snapshot made from another prelude is not used */
  def stamp(preludeText: String): Long =
    var h = 1125899906842597L
    preludeText.foreach(c => h = 31 * h + c)
    h * 31 + formatVersion

  // ---------------- tags ----------------
  private final val TNull = 0
  private final val TRef = 1
  private final val TTrue = 2
  private final val TFalse = 3
  private final val TInt = 4
  private final val TLong = 5
  private final val TDouble = 6
  private final val TStr = 7
  private final val TStrRef = 8
  private final val TList = 9
  private final val TNone = 10
  private final val TSome = 11
  private final val TMap = 12
  private final val TSet = 13
  private final val TArray = 14
  private final val TSingleton = 15
  private final val TWellKnown = 16
  private final val TSource = 17
  private final val TProduct = 18 // followed by the product's number in `productClasses` and its arity
  private final val TCustom = 19  // followed by the custom kind

  // custom kinds
  private final val KTVar = 0
  private final val KTRigid = 1
  private final val KTCon = 2
  private final val KTFun = 3
  private final val KTParam = 4
  private final val KTApp = 5
  private final val KTExt = 6
  private final val KDecl = 7
  private final val KScheme = 8
  private final val KGroup = 9
  private final val KInstance = 10
  private final val KDictFrame = 11
  private final val KPh = 12
  private final val KBindFrame = 13
  private final val KGDef = 14
  private final val KSelfMono = 15
  private final val KTent = 16
  private final val KAliasDef = 17
  private final val KNs = 18
  private final val KVarMap = 19
  private final val KHoleRef = 20
  private final val KCtorEntry = 21
  private final val KSmall = 22
  private final val KRatio = 23
  private final val KText = 24
  private final val KFloat = 25
  private final val KBytes = 26
  private final val KXSum = 27

  /** the classes of the immutable products, rebuilt from their elements by `mk` (one match rather than a function
    * per class: functions cost time to set up when the JVM starts) */
  private lazy val productClasses: Array[Class[?]] = Array(
    classOf[Pos],
    classOf[Core.Local],
    classOf[Core.Global],
    classOf[Core.Prim],
    classOf[Core.Lit],
    classOf[Core.Con],
    classOf[Core.Lam],
    classOf[Core.App],
    classOf[Core.Let],
    classOf[Core.Case],
    classOf[Core.Handle],
    classOf[Core.Match],
    classOf[Core.Hole],
    classOf[Core.Perform],
    classOf[CArm],
    classOf[CPat.Var],
    classOf[CPat.Lit],
    classOf[CPat.Con],
    classOf[CPat.View],
    classOf[CtorInfo],
    classOf[TDef.D],
    classOf[TDef.Alias],
    classOf[Entry.EDef],
    classOf[Entry.ESelf],
    classOf[Entry.EGroup],
    classOf[Entry.ETent],
    classOf[Entry.EAnn],
    classOf[TEntry.TDone],
    classOf[TEntry.TAlias],
    classOf[Frame.FDicts],
    classOf[Frame.FLam],
    classOf[Frame.FSLam],
    classOf[Frame.FBind],
    classOf[Frame.FGroup],
    classOf[E.Var],
    classOf[E.Num],
    classOf[E.Str],
    classOf[E.App],
    classOf[E.Lam],
    classOf[E.SLam],
    classOf[E.Bind],
    classOf[E.Sugar],
    classOf[E.Case],
    classOf[E.Destr],
    classOf[E.LetRec],
    classOf[E.At],
    classOf[E.Handle],
    classOf[FPat.PWild],
    classOf[FPat.PVar],
    classOf[FPat.PLit],
    classOf[FPat.PCon],
    classOf[FPat.PList],
    classOf[FPArg.APat],
    classOf[FPArg.AField],
    classOf[FArm],
    classOf[FHArm],
    classOf[NumV.NNum],
    classOf[NumV.NFloat],
    classOf[SumInfo],
    classOf[Diag.Warn],
    classOf[Where],
    classOf[Tuple2[?, ?]],
    classOf[Tuple3[?, ?, ?]],
    classOf[Tuple4[?, ?, ?, ?]],
    classOf[Tuple5[?, ?, ?, ?, ?]],
    classOf[Tuple6[?, ?, ?, ?, ?, ?]],
    classOf[Tuple7[?, ?, ?, ?, ?, ?, ?]],
    classOf[XTy.XSum],
    classOf[Tuple8[?, ?, ?, ?, ?, ?, ?, ?]],
  )
  private def a[T](x: Any): T = x.asInstanceOf[T]
  private def mk(tag: Int, x: Array[Any]): Any = tag match
    case 0 => Pos(a(x(0)), a(x(1)))
    case 1 => Core.Local(a(x(0)), a(x(1)))
    case 2 => Core.Global(a(x(0)), a(x(1)))
    case 3 => Core.Prim(a(x(0)), a(x(1)))
    case 4 => Core.Lit(a(x(0)))
    case 5 => Core.Con(a(x(0)), a(x(1)))
    case 6 => Core.Lam(a(x(0)), a(x(1)))
    case 7 => Core.App(a(x(0)), a(x(1)), a(x(2)))
    case 8 => Core.Let(a(x(0)), a(x(1)))
    case 9 => Core.Case(a(x(0)), a(x(1)), a(x(2)))
    case 10 => Core.Handle(a(x(0)), a(x(1)), a(x(2)), a(x(3)))
    case 11 => Core.Match(a(x(0)), a(x(1)), a(x(2)))
    case 12 => Core.Hole(a(x(0)))
    case 13 => Core.Perform(a(x(0)), a(x(1)))
    case 14 => CArm(a(x(0)), a(x(1)), a(x(2)))
    case 15 => CPat.Var(a(x(0)))
    case 16 => CPat.Lit(a(x(0)))
    case 17 => CPat.Con(a(x(0)), a(x(1)))
    case 18 => CPat.View(a(x(0)), a(x(1)))
    case 19 => CtorInfo(a(x(0)), a(x(1)), a(x(2)), a(x(3)), a(x(4)), a(x(5)))
    case 20 => TDef.D(a(x(0)))
    case 21 => TDef.Alias(a(x(0)), a(x(1)))
    case 22 => Entry.EDef(a(x(0)))
    case 23 => Entry.ESelf(a(x(0)))
    case 24 => Entry.EGroup(a(x(0)))
    case 25 => Entry.ETent(a(x(0)))
    case 26 => Entry.EAnn(a(x(0)))
    case 27 => TEntry.TDone(a(x(0)))
    case 28 => TEntry.TAlias(a(x(0)))
    case 29 => Frame.FDicts(a(x(0)))
    case 30 => Frame.FLam(a(x(0)), a(x(1)))
    case 31 => Frame.FSLam(a(x(0)), a(x(1)))
    case 32 => Frame.FBind(a(x(0)))
    case 33 => Frame.FGroup(a(x(0)))
    case 34 => E.Var(a(x(0)), a(x(1)))
    case 35 => E.Num(a(x(0)), a(x(1)))
    case 36 => E.Str(a(x(0)), a(x(1)))
    case 37 => E.App(a(x(0)), a(x(1)), a(x(2)))
    case 38 => E.Lam(a(x(0)), a(x(1)), a(x(2)))
    case 39 => E.SLam(a(x(0)), a(x(1)), a(x(2)))
    case 40 => E.Bind(a(x(0)), a(x(1)), a(x(2)), a(x(3)))
    case 41 => E.Sugar(a(x(0)), a(x(1)), a(x(2)))
    case 42 => E.Case(a(x(0)), a(x(1)), a(x(2)))
    case 43 => E.Destr(a(x(0)), a(x(1)), a(x(2)), a(x(3)))
    case 44 => E.LetRec(a(x(0)), a(x(1)), a(x(2)))
    case 45 => E.At(a(x(0)), a(x(1)), a(x(2)))
    case 46 => E.Handle(a(x(0)), a(x(1)), a(x(2)))
    case 47 => FPat.PWild(a(x(0)))
    case 48 => FPat.PVar(a(x(0)), a(x(1)))
    case 49 => FPat.PLit(a(x(0)))
    case 50 => FPat.PCon(a(x(0)), a(x(1)), a(x(2)))
    case 51 => FPat.PList(a(x(0)), a(x(1)), a(x(2)), a(x(3)))
    case 52 => FPArg.APat(a(x(0)))
    case 53 => FPArg.AField(a(x(0)), a(x(1)), a(x(2)))
    case 54 => FArm(a(x(0)), a(x(1)), a(x(2)), a(x(3)))
    case 55 => FHArm(a(x(0)), a(x(1)), a(x(2)))
    case 56 => NumV.NNum(a(x(0)))
    case 57 => NumV.NFloat(a(x(0)))
    case 58 => SumInfo(a(x(0)), a(x(1)), a(x(2)), a(x(3)), a(x(4)))
    case 59 => Diag.Warn(a(x(0)), a(x(1)), a(x(2)))
    case 60 => Where(a(x(0)), a(x(1)), a(x(2)))
    case 61 => (x(0), x(1))
    case 62 => (x(0), x(1), x(2))
    case 63 => (x(0), x(1), x(2), x(3))
    case 64 => (x(0), x(1), x(2), x(3), x(4))
    case 65 => (x(0), x(1), x(2), x(3), x(4), x(5))
    case 66 => (x(0), x(1), x(2), x(3), x(4), x(5), x(6))
    case 67 => XTy.XSum(a(x(0)))
    case 68 => (x(0), x(1), x(2), x(3), x(4), x(5), x(6), x(7))
    case _ => Diag.internal(s"Snapshot: unknown product $tag")
  private lazy val productTag: Map[Class[?], Int] = productClasses.zipWithIndex.toMap

  /** objects without state that are written by name */
  private val singletons: Array[AnyRef] =
    Array(TEmpty, Entry.EPending, IState.Pending, IState.Solving, IState.Done, CPat.Wild, XTy.XNum, XTy.XFloat,
      XTy.XText, XTy.XBytes)

  // ---------------- bytes ----------------

  private final class Out:
    private var buf = new Array[Byte](1 << 16)
    private var n = 0
    def byte(b: Int): Unit =
      if n == buf.length then buf = java.util.Arrays.copyOf(buf, n * 2)
      buf(n) = b.toByte
      n += 1
    def varint(v0: Long): Unit =
      var v = (v0 << 1) ^ (v0 >> 63) // zigzag
      while (v & ~0x7fL) != 0 do { byte(((v & 0x7f) | 0x80).toInt); v >>>= 7 }
      byte(v.toInt)
    def bytes(): Array[Byte] = java.util.Arrays.copyOf(buf, n)
    def size: Int = n

  private final class In(b: Array[Byte]):
    private var i = 0
    def byte(): Int = { val x = b(i) & 0xff; i += 1; x }
    def varint(): Long =
      var v = 0L
      var shift = 0
      var c = byte()
      while (c & 0x80) != 0 do { v |= (c & 0x7fL) << shift; shift += 7; c = byte() }
      v |= c.toLong << shift
      (v >>> 1) ^ -(v & 1)
    def int(): Int = varint().toInt
    def atEnd: Boolean = i >= b.length

  // ---------------- writing ----------------

  private final class Writer(wellKnown: Array[AnyRef], prelude: Source):
    val out = new Out
    private val ids = new java.util.IdentityHashMap[AnyRef, Integer]()
    private val busy = new java.util.IdentityHashMap[AnyRef, Unit]()
    private var next = 0
    private val strs = mutable.HashMap[String, Int]()
    private def register(x: AnyRef): Unit = { ids.put(x, next); next += 1 }

    def str(s: String): Unit = strs.get(s) match
      case Some(k) => out.byte(TStrRef); out.varint(k)
      case None =>
        strs(s) = strs.size
        out.byte(TStr)
        out.varint(s.length)
        s.foreach(c => out.varint(c))

    def any(x: Any): Unit = x match
      case null => out.byte(TNull)
      case b: Boolean => out.byte(if b then TTrue else TFalse)
      case k: Int => out.byte(TInt); out.varint(k)
      case k: Long => out.byte(TLong); out.varint(k)
      case d: Double => out.byte(TDouble); out.varint(java.lang.Double.doubleToRawLongBits(d))
      case s: String => str(s)
      case Nil => out.byte(TList); out.varint(0)
      case None => out.byte(TNone)
      case o: AnyRef =>
        val wk = wellKnown.indexWhere(_ eq o)
        val sg = singletons.indexWhere(_ eq o)
        if wk >= 0 then { out.byte(TWellKnown); out.varint(wk) }
        else if sg >= 0 then { out.byte(TSingleton); out.varint(sg) }
        else
          val id = ids.get(o)
          if id != null then { out.byte(TRef); out.varint(id.intValue) }
          else
            if busy.containsKey(o) then Diag.internal(s"Snapshot: a cycle through the fields of ${o.getClass.getName}")
            busy.put(o, ())
            obj(o)
            busy.remove(o)

    private def obj(o: AnyRef): Unit = o match
      case l: List[?] =>
        out.byte(TList); out.varint(l.length); l.foreach(any); register(l)
      case s: Some[?] => out.byte(TSome); any(s.get); register(s)
      case m: Map[?, ?] => out.byte(TMap); out.varint(m.size); m.foreach((k, v) => { any(k); any(v) }); register(m)
      case s: Set[?] => out.byte(TSet); out.varint(s.size); s.foreach(any); register(s)
      case arr: Array[AnyRef] => out.byte(TArray); out.varint(arr.length); arr.foreach(any); register(arr)
      case s: Source =>
        out.byte(TSource)
        if s eq prelude then out.varint(0)
        else if s eq Pos.none.src then out.varint(1)
        else { out.varint(2); str(s.name); str(s.text) }
        register(s)
      case p: Product if productTag.contains(p.getClass) =>
        out.byte(TProduct); out.varint(productTag(p.getClass)); out.varint(p.productArity)
        p.productIterator.foreach(any)
        register(p)
      case _ => custom(o)

    private def kind(k: Int): Unit = { out.byte(TCustom); out.varint(k) }

    private def custom(o: AnyRef): Unit = o match
      case t: TVar => kind(KTVar); out.varint(t.vid); str0(t.hint); register(t); out.varint(t.level); any(t.link)
      case t: TRigid => kind(KTRigid); out.varint(t.rid); str0(t.rname); register(t)
      case t: TCon => kind(KTCon); any(t.d); any(t.args); register(t)
      case t: TFun => kind(KTFun); any(t.a); any(t.b); register(t)
      case t: TParam => kind(KTParam); out.varint(t.i); register(t)
      case t: TApp => kind(KTApp); any(t.f); any(t.x); register(t)
      case t: TExt => kind(KTExt); any(t.l); any(t.r); register(t)
      case d: Decl =>
        kind(KDecl); str(d.dname); out.varint(d.arity); any(d.isSum); register(d)
        any(d.dns); any(d.ctors); any(d.cnames)
      case s: Scheme => kind(KScheme); any(s.sty); register(s); any(s.cons)
      case g: Group => kind(KGroup); str(g.gname); any(g.gscheme); any(g.gparent); any(g.gns); register(g); any(g.insts)
      case i: Instance =>
        kind(KInstance); any(i.igroup); any(i.iderived); str(i.islot); register(i)
        // a finished implementation's body and pending uses are not needed again (its code is in the simplified code)
        val done = i.state == IState.Done
        any(i.ischeme); any(i.skolems); any(i.gens); any(if done then Nil else i.ipending); any(if done then null else i.ibody)
        any(i.state); any(if done then Nil else i.selfRefs); any(i.frame)
      case f: DictFrame => kind(KDictFrame); register(f); any(f.ids.toList)
      case p: Ph =>
        kind(KPh); any(p.hole); any(p.pgroup); any(p.pty); any(p.frame); any(p.ppos); out.varint(p.depth); register(p)
        any(p.isSelf); any(p.packing)
      case b: BindFrame => kind(KBindFrame); str(b.bname); any(b.bpos); out.varint(b.id); register(b); any(b.mono); any(b.bscheme)
      case g: GDef => kind(KGDef); str(g.name); str(g.slot); any(g.gsch); any(g.isLambda); register(g)
      case s: SelfMono => kind(KSelfMono); any(s.stype); register(s); any(s.refs)
      case t: Tent => kind(KTent); any(t.tgroup); register(t); any(t.occ)
      case d: AliasDef => kind(KAliasDef); out.varint(d.an); any(d.abody); any(d.ans); register(d); out.varint(d.astate); any(d.done)
      case n: Ns =>
        kind(KNs); any(n.npath); any(n.nparent); register(n)
        any(n.ndefs.toList); any(n.ntypes.toList); any(n.nchildren.toList)
      case v: VarMap => kind(KVarMap); out.varint(v.vlevel); register(v); any(v.vars); any(v.order)
      case h: HoleRef => kind(KHoleRef); register(h); any(h.target)
      case c: CtorEntry =>
        kind(KCtorEntry); str(c.full); str(c.short); any(c.tinfo); out.varint(c.index); out.varint(c.arity); any(c.fields)
        register(c)
      case n: Small => kind(KSmall); out.varint(n.v); register(n)
      case r: Ratio => kind(KRatio); str(Platform.big.show(r.n)); str(Platform.big.show(r.d)); register(r)
      case t: Text => kind(KText); str(t.s); register(t)
      case f: FloatV => kind(KFloat); out.varint(java.lang.Double.doubleToRawLongBits(f.v)); register(f)
      case b: BytesV => kind(KBytes); out.varint(b.b.length); b.b.foreach(x => out.byte(x)); register(b)
      case x: XSumT => kind(KXSum); str(x.name); register(x); any(x.ctors.toList); any(x.infos.toList)
      case _ => Diag.internal(s"Snapshot: cannot write ${o.getClass.getName}")

    private def str0(s: String): Unit = if s == null then out.byte(TNull) else str(s)

  // ---------------- reading ----------------

  private final class Reader(in: In, wellKnown: Array[AnyRef], prelude: () => Source, fresh: () => Int):
    private val objs = mutable.ArrayBuffer[AnyRef]()
    private val strs = mutable.ArrayBuffer[String]()
    private def reg[T <: AnyRef](x: T): T = { objs += x; x }

    def any(): Any = in.byte() match
      case TNull => null
      case TRef => objs(in.int())
      case TTrue => true
      case TFalse => false
      case TInt => in.int()
      case TLong => in.varint()
      case TDouble => java.lang.Double.longBitsToDouble(in.varint())
      case TStr => strBody()
      case TStrRef => strs(in.int())
      case TList =>
        val n = in.int()
        if n == 0 then Nil
        else
          val b = List.newBuilder[Any]
          var k = 0
          while k < n do { b += any(); k += 1 }
          reg(b.result())
      case TNone => None
      case TSome => reg(Some(any()))
      case TMap =>
        val n = in.int()
        val b = Map.newBuilder[Any, Any]
        var k = 0
        while k < n do { val key = any(); b += key -> any(); k += 1 }
        reg(b.result())
      case TSet =>
        val n = in.int()
        val b = Set.newBuilder[Any]
        var k = 0
        while k < n do { b += any(); k += 1 }
        reg(b.result())
      case TArray =>
        val n = in.int()
        val arr = new Array[AnyRef](n)
        var k = 0
        while k < n do { arr(k) = any().asInstanceOf[AnyRef]; k += 1 }
        // the only arrays in the state are Frame.FGroup's
        reg(arr.map(_.asInstanceOf[BindFrame]))
      case TSingleton => singletons(in.int())
      case TWellKnown => wellKnown(in.int())
      case TSource =>
        in.int() match
          case 0 => reg(prelude())
          case 1 => reg(Pos.none.src)
          case _ => val nm = str(); reg(new Source(nm, str()))
      case TProduct =>
        val tag = in.int()
        val n = in.int()
        val xs = new Array[Any](n)
        var k = 0
        while k < n do { xs(k) = any(); k += 1 }
        reg(mk(tag, xs).asInstanceOf[AnyRef])
      case TCustom => custom(in.int())
      case t => Diag.internal(s"Snapshot: unknown tag $t")

    private def strBody(): String =
      val n = in.int()
      val sb = new java.lang.StringBuilder(n)
      var k = 0
      while k < n do { sb.append(in.int().toChar); k += 1 }
      val s = sb.toString
      strs += s
      s
    def str(): String = any().asInstanceOf[String]
    private def str0(): String = any().asInstanceOf[String]
    private def int(): Int = in.int()
    private def bool(): Boolean = any().asInstanceOf[Boolean]
    private def as[T](): T = any().asInstanceOf[T]

    private def custom(k: Int): AnyRef = k match
      case KTVar =>
        val vid = int(); val hint = str0()
        val t = reg(new TVar(vid, 0, hint)); t.level = int(); t.link = as[Ty](); t
      case KTRigid => val rid = int(); reg(new TRigid(rid, str0()))
      case KTCon => val d = as[Decl](); reg(new TCon(d, as[List[Ty]]()))
      case KTFun => val x = as[Ty](); reg(new TFun(x, as[Ty]()))
      case KTParam => reg(new TParam(int()))
      case KTApp => val f = as[Ty](); reg(new TApp(f, as[Ty]()))
      case KTExt => val l = as[Ty](); reg(new TExt(l, as[Ty]()))
      case KDecl =>
        val n = str(); val ar = int(); val sum = bool()
        val d = reg(new Decl(n, ar, sum)); d.dns = as(); d.ctors = as(); d.cnames = as(); d
      case KScheme => val s = reg(new Scheme(as[Ty]())); s.cons = as(); s
      case KGroup =>
        val n = str(); val sc = as[Scheme](); val par = as[Group](); val ns = as[Option[List[String]]]()
        val g = reg(new Group(n, sc, par, ns)); g.insts = as(); g
      case KInstance =>
        val g = as[Group](); val der = bool(); val slot = str()
        val i = reg(new Instance(g, der, slot, null))
        i.ischeme = as(); i.skolems = as(); i.gens = as(); i.ipending = as(); i.ibody = as(); i.state = as()
        i.selfRefs = as(); i.frame = as(); i
      case KDictFrame => val f = reg(new DictFrame(fresh)); f.ids ++= as[List[Int]](); f
      case KPh =>
        val h = as[HoleRef](); val g = as[Group](); val t = as[Ty](); val fr = as[DictFrame](); val p = as[Pos](); val d = int()
        val ph = reg(new Ph(h, g, t, fr, p, d)); ph.isSelf = bool(); ph.packing = as(); ph
      case KBindFrame =>
        val n = str(); val p = as[Pos](); val id = int()
        val b = reg(new BindFrame(n, p, null, id)); b.mono = as(); b.bscheme = as(); b
      case KGDef => val n = str(); val sl = str(); val sc = as[Scheme](); reg(new GDef(n, sl, sc, bool()))
      case KSelfMono => val s = reg(new SelfMono(as[Ty]())); s.refs = as(); s
      case KTent => val t = reg(new Tent(as[Group]())); t.occ = as(); t
      case KAliasDef =>
        val n = int(); val body = as[E](); val ns = as[Ns]()
        val d = reg(new AliasDef(n, body, ns)); d.astate = int(); d.done = as(); d
      case KNs =>
        val path = as[List[String]](); val par = as[Ns]()
        val n = reg(new Ns(path, par))
        n.ndefs ++= as[List[(String, Entry)]](); n.ntypes ++= as[List[(String, TEntry)]](); n.nchildren ++= as[List[(String, Ns)]]()
        n
      case KVarMap => val v = reg(new VarMap(int())); v.vars = as(); v.order = as(); v
      case KHoleRef => val h = reg(new HoleRef); h.target = as(); h
      case KCtorEntry =>
        val f = str(); val s = str(); val ti = as[SumInfo](); val ix = int(); val ar = int()
        reg(new CtorEntry(f, s, ti, ix, ar, as()))
      case KSmall => reg(Num.small(in.varint()))
      case KRatio => val n = Platform.big.parse(str()); reg(new Ratio(n, Platform.big.parse(str())))
      case KText => reg(new Text(str()))
      case KFloat => reg(new FloatV(java.lang.Double.longBitsToDouble(in.varint())))
      case KBytes =>
        val n = int()
        val b = new Array[Byte](n)
        var j = 0
        while j < n do { b(j) = in.byte().toByte; j += 1 }
        reg(new BytesV(b))
      case KXSum =>
        val x = reg(new XSumT(str()))
        x.ctors = as[List[List[XTy]]]().toArray; x.infos = as[List[CtorInfo]]().toArray; x
      case _ => Diag.internal(s"Snapshot: unknown kind $k")

  // ---------------- the state ----------------

  private def wellKnown(c: Checker): Array[AnyRef] =
    Array(c.dNum, c.dFloat, c.dText, c.dType, c.dArray, c.dEff, c.dIoEff, c.dRegex, c.dBytes, c.dSeed, c.dMap, c.dSet)

  /** the bytes of the state of `ds` (after lowerPrelude) and `c` (after checkPrelude), and the simplified prelude code */
  def write(preludeText: String, prelude: Source, ds: Desugar, c: Checker, optimized: List[(String, Core)]): Array[Byte] =
    val w = new Writer(wellKnown(c), prelude)
    // the code of a global that is also in `optimized` is not written twice
    val optimizedKeys = optimized.map(_._1).toSet
    w.out.varint(stamp(preludeText))
    val wk = wellKnown(c).toList.map { case d: Decl => (d.dns, d.ctors, d.cnames); case _ => null }
    var fieldNo = 0
    def field(x: Any): Unit =
      val before = w.out.size
      w.any(x)
      if sizes then Platform.stderr(s"snapshot field $fieldNo: ${w.out.size - before} bytes\n")
      fieldNo += 1
    // the desugarer
    field(ds.warnings.toList); field(ds.sumTable.toList); field(ds.externs.toList); field(ds.opKeys.toList)
    field(ds.effectOps.toList); field(ds.userNamespaces.toList); field(ds.uncommonFields.toList)
    field(ds.derivedCompareDefs.toList); field(ds.generated.toList); field(ds.counter); field(ds.inArm)
    // the checker
    field(wk)
    field(c.effectDecls); field(c.level); field(c.scope); field(c.localCount.toList); field(c.pending)
    field(c.globals.toList); field(c.root); field(c.curNs); field(c.localTypes); field(c.tenv); field(c.codes.toList.map((k, v) => (k, if optimizedKeys(k) then null else v)))
    field(c.inPrelude); field(c.warnings.toList); field(c.defVm); field(if c.preludeGlobals == null then null else c.preludeGlobals.toList); field(c.preludeTenv)
    field(c.curDicts); field(c.idCounter); field(c.slotCounter); field(c.deprecated.toList); field(c.hasInfo.toList)
    field(c.hasAdded.toList); field(c.ctorInfosList); field(c.preludeCtors.toList); field(c.report.toList)
    field(c.tests.toList); field(c.ctorTbl.toList); field(c.nsNames.toList); field(c.freshCounter); field(c.backMax)
    field(c.backName); field(c.pendingApps.map(_ => Diag.internal("Snapshot: pending applications after the prelude")))
    field(c.selfChecks); field(c.dobinds); field(c.coercions); field(c.externCache.toList); field(c.externSpecs.toList)
    field(Types.counter)
    field(optimized)
    w.out.bytes()

  /** Restore the state into a new desugarer and checker; None if the bytes were made from another prelude. The
    * simplified prelude code is returned with them. */
  def read(bytes: Array[Byte], preludeText: String, prelude: () => Source): Option[(Desugar, Checker, List[(String, Core)])] =
    val in = new In(bytes)
    if in.varint() != stamp(preludeText) then None
    else
      val ds = new Desugar
      val c = new Checker(ds)
      val r = new Reader(in, wellKnown(c), prelude, () => c.freshId())
      def f[T](): T = r.any().asInstanceOf[T]
      ds.warnings ++= f[List[Diag.Warn]](); ds.sumTable ++= f[List[(String, SumInfo)]]()
      ds.externs ++= f[List[(E, String, String, String, Pos)]](); ds.opKeys ++= f[List[(String, Int)]]()
      ds.effectOps ++= f[List[(String, List[String])]](); ds.userNamespaces ++= f[List[String]]()
      ds.uncommonFields ++= f[List[String]](); ds.derivedCompareDefs ++= f[List[E]](); ds.generated ++= f[List[E]]()
      ds.counter = f(); ds.inArm = f()
      f[List[(Option[List[String]], List[List[Ty]], List[String])]]().zip(wellKnown(c)).foreach { case ((ns, cs, cn), d: Decl) =>
        d.dns = ns; d.ctors = cs; d.cnames = cn
      case _ => }
      c.effectDecls = f(); c.level = f(); c.scope = f(); c.localCount ++= f[List[(String, Int)]](); c.pending = f()
      c.globals ++= f[List[(String, Entry)]](); c.root = f(); c.curNs = f(); c.localTypes = f(); c.tenv = f()
      c.codes ++= f[List[(String, Core)]](); c.inPrelude = f(); c.warnings ++= f[List[Diag.Warn]](); c.defVm = f()
      c.preludeGlobals = f[List[(String, Entry)]]() match { case null => null; case l => mutable.HashMap.from(l) }; c.preludeTenv = f(); c.curDicts = f(); c.idCounter = f(); c.slotCounter = f()
      c.deprecated ++= f[List[((List[String], String), String)]](); c.hasInfo ++= f[List[(Decl, List[Group])]]()
      c.hasAdded ++= f[List[(Group, Instance)]](); c.ctorInfosList = f(); c.preludeCtors ++= f[List[(String, CtorInfo)]]()
      c.report ++= f[List[(String, String)]](); c.tests ++= f[List[(String, String)]](); c.ctorTbl ++= f[List[(String, CtorEntry)]]()
      c.nsNames ++= f[List[(List[String], String)]](); c.freshCounter = f(); c.backMax = f(); c.backName = f()
      c.pendingApps = f(); c.selfChecks = f(); c.dobinds = f(); c.coercions = f()
      c.externCache ++= f[List[(Int, (Ty, Core))]](); c.externSpecs ++= f[List[(String, ExternSpec)]]()
      Types.counter = math.max(Types.counter, f[Int]())
      val optimized = f[List[(String, Core)]]()
      if !in.atEnd then Diag.internal("Snapshot: bytes left over")
      Some((ds, c, optimized))

  // ---------------- a whole program (a server's bundle) ----------------

  /** the time of the last readProgram: the prelude's code, then the program's (nanoseconds) */
  var lastReadPreludeNs = 0L
  var lastReadProgramNs = 0L

  /** A checked and simplified program as bytes: the prelude's code it uses (`preludeKeys`) first, then the
    * program's own definitions, the entry, the prelude's constructors and the extern functions (with the name of
    * the module each uses, `moduleName`). Read by readProgram without the checker. */
  def writeProgram(preludeText: String, prelude: Source, prog: Program, preludeKeys: Set[String],
                   moduleName: ExternSpec => String): Array[Byte] =
    val w = new Writer(Array.empty, prelude)
    w.out.varint(stamp(preludeText))
    def row(k: String, d: GlobalDef): Any = d match
      case GlobalDef.Value(b, p) => (k, 0, b, p)
      case GlobalDef.Ctor(i) => (k, 1, i, null)
      case GlobalDef.EffOp(op, n) => (k, 2, op, n)
    val (pre, own) = prog.defs.partition((k, d) => preludeKeys(k) && d.isInstanceOf[GlobalDef.Value])
    w.any(pre.toList.map(row))
    val mark = w.out.size
    w.any(own.toList.map(row))
    w.any(prog.entry); w.any(prog.preludeCtors.toList); w.any(prog.inspect); w.any(prog.server)
    w.any(prog.externs.toList.map((k, x) => (k, x.shown, x.what, x.fname, x.args, x.ret, x.io, moduleName(x))))
    if sizes then Platform.stderr(s"program: prelude code ${mark} bytes, program ${w.out.size - mark} bytes\n")
    w.out.bytes()

  /** the program, and the extern functions with the name of their module (their `module` is null until loaded) */
  def readProgram(bytes: Array[Byte], preludeText: String, prelude: () => Source): Option[(Program, List[(String, String)])] =
    val in = new In(bytes)
    if in.varint() != stamp(preludeText) then None
    else
      val r = new Reader(in, Array.empty, prelude, () => 0)
      def defs(): Vector[(String, GlobalDef)] = r.any().asInstanceOf[List[(String, Int, Any, Any)]].toVector.map {
        case (k, 0, b, p) => k -> GlobalDef.Value(b.asInstanceOf[Core], p.asInstanceOf[Pos])
        case (k, 1, i, _) => k -> GlobalDef.Ctor(i.asInstanceOf[CtorInfo])
        case (k, _, op, n) => k -> GlobalDef.EffOp(op.asInstanceOf[String], n.asInstanceOf[Int])
      }
      val t0 = System.nanoTime()
      val pre = defs()
      val t1 = System.nanoTime()
      val own = defs()
      val entry = r.any().asInstanceOf[Option[(String, Pos)]]
      val ctors = r.any().asInstanceOf[List[(String, CtorInfo)]].toMap
      val inspect = r.any().asInstanceOf[Option[String]]
      val server = r.any().asInstanceOf[Boolean]
      val ext = r.any().asInstanceOf[List[(String, String, String, String, List[XTy], XTy, Boolean, String)]]
      lastReadPreludeNs = t1 - t0
      lastReadProgramNs = System.nanoTime() - t1
      if !in.atEnd then Diag.internal("Snapshot: bytes left over")
      val externs = ext.map((k, shown, what, fname, as, ret, io, _) => k -> ExternSpec(null, shown, what, fname, as, ret, io)).toMap
      Some((Program(pre ++ own, entry, ctors, inspect, externs, server = server), ext.map(e => (e._1, e._8))))
