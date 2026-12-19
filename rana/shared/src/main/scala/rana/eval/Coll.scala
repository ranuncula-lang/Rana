package rana.eval

import rana.Diag
import rana.ir.{App, Code, Ref}

/** The content of Map and Set: a weight-balanced tree (Adams; delta 3, ratio 2). Keys are evaluated to weak head
  * normal form when put in; values stay lazy. A Set uses the same tree with unit values. null is the empty tree. */
final class Tree(val size: Int, val k: Thunk, val v: Thunk, val l: Tree, val r: Tree)
final class TreeV(val t: Tree) extends Value
final class ArrayV(val a: Array[Thunk]) extends Value
final class BytesV(val b: Array[Byte]) extends Value
final class SeedV(val s: Array[Long]) extends Value

/** Built-ins of Map, Set and List (reference "Map", "Set", "List"); a port of the OCaml version's coll.ml. */
object Coll:
  inline def size(t: Tree): Int = if t == null then 0 else t.size
  def node(k: Thunk, v: Thunk, l: Tree, r: Tree): Tree = new Tree(1 + size(l) + size(r), k, v, l, r)
  private val delta = 3
  private val ratio = 2

  private def singleL(k: Thunk, v: Thunk, l: Tree, r: Tree): Tree =
    if r == null then node(k, v, l, r) else node(r.k, r.v, node(k, v, l, r.l), r.r)
  private def doubleL(k: Thunk, v: Thunk, l: Tree, r: Tree): Tree =
    if r != null && r.l != null then node(r.l.k, r.l.v, node(k, v, l, r.l.l), node(r.k, r.v, r.l.r, r.r))
    else singleL(k, v, l, r)
  private def singleR(k: Thunk, v: Thunk, r: Tree, l: Tree): Tree =
    if l == null then node(k, v, l, r) else node(l.k, l.v, l.l, node(k, v, l.r, r))
  private def doubleR(k: Thunk, v: Thunk, r: Tree, l: Tree): Tree =
    if l != null && l.r != null then node(l.r.k, l.r.v, node(l.k, l.v, l.l, l.r.l), node(k, v, l.r.r, r))
    else singleR(k, v, r, l)

  def balance(k: Thunk, v: Thunk, l: Tree, r: Tree): Tree =
    val sl = size(l)
    val sr = size(r)
    if sl + sr <= 1 then node(k, v, l, r)
    else if sr > delta * sl then
      if size(r.l) < ratio * size(r.r) then singleL(k, v, l, r) else doubleL(k, v, l, r)
    else if sl > delta * sr then
      if size(l.r) < ratio * size(l.l) then singleR(k, v, r, l) else doubleR(k, v, r, l)
    else node(k, v, l, r)

  /** call compare and turn the Order into -1, 0, 1 */
  def ord(m: Machine, c: Thunk, a: Thunk, b: Thunk): Int =
    m.apply(m.force(c), Array(a, b)) match
      case k: Con => k.info.tag - 1
      case _ => Diag.internal("compare did not return an Order")

  def insert(m: Machine, c: Thunk, combine: (Thunk, Thunk) => Thunk, k: Thunk, v: Thunk, t: Tree): Tree =
    if t == null then new Tree(1, k, v, null, null)
    else
      val o = ord(m, c, k, t.k)
      if o < 0 then balance(t.k, t.v, insert(m, c, combine, k, v, t.l), t.r)
      else if o > 0 then balance(t.k, t.v, t.l, insert(m, c, combine, k, v, t.r))
      else new Tree(t.size, k, combine(v, t.v), t.l, t.r)

  private def minKv(t: Tree): Tree = if t.l == null then t else minKv(t.l)
  private def maxKv(t: Tree): Tree = if t.r == null then t else maxKv(t.r)
  private def deleteMin(t: Tree): Tree = if t.l == null then t.r else balance(t.k, t.v, deleteMin(t.l), t.r)
  private def deleteMax(t: Tree): Tree = if t.r == null then t.l else balance(t.k, t.v, t.l, deleteMax(t.r))
  private def glue(l: Tree, r: Tree): Tree =
    if l == null then r
    else if r == null then l
    else if l.size > r.size then { val x = maxKv(l); balance(x.k, x.v, deleteMax(l), r) }
    else { val x = minKv(r); balance(x.k, x.v, l, deleteMin(r)) }

  def remove(m: Machine, c: Thunk, k: Thunk, t: Tree): Tree =
    if t == null then null
    else
      val o = ord(m, c, k, t.k)
      if o < 0 then balance(t.k, t.v, remove(m, c, k, t.l), t.r)
      else if o > 0 then balance(t.k, t.v, t.l, remove(m, c, k, t.r))
      else glue(t.l, t.r)

  def find(m: Machine, c: Thunk, k: Thunk, t0: Tree): Thunk =
    var t = t0
    while t != null do
      val o = ord(m, c, k, t.k)
      if o == 0 then return t.v
      t = if o < 0 then t.l else t.r
    null

  def toList(t: Tree): Vector[(Thunk, Thunk)] =
    val b = Vector.newBuilder[(Thunk, Thunk)]
    def go(t: Tree): Unit = if t != null then { go(t.l); b += ((t.k, t.v)); go(t.r) }
    go(t)
    b.result()

  def ofSorted(a: IndexedSeq[(Thunk, Thunk)]): Tree =
    def build(lo: Int, hi: Int): Tree =
      if lo >= hi then null
      else
        val mid = (lo + hi) / 2
        node(a(mid)._1, a(mid)._2, build(lo, mid), build(mid + 1, hi))
    build(0, a.length)

  def tree(m: Machine, t: Thunk): Tree = m.force(t) match
    case x: TreeV => x.t
    case _ => Diag.internal("not a Map / Set")

  /** an unevaluated thunk applying f to the arguments */
  private val appCodes: Array[Code] = Array.tabulate(8)(n => new App(new Ref(0, 0), Array.tabulate[Code](n)(i => new Ref(0, i + 1))))
  def lazyApp(f: Thunk, args: Thunk*): Thunk =
    new Thunk(appCodes(args.length), new Env((f +: args).toArray, null), null)
  def lazyApp(f: Thunk, a: Thunk): Thunk = new Thunk(appCodes(1), new Env(Array(f, a), null), null)
  def lazyApp(f: Thunk, a: Thunk, b: Thunk): Thunk = new Thunk(appCodes(2), new Env(Array(f, a, b), null), null)

  /** an argument of a built-in, cleared in the argument array (a fresh array for each call) so that the head of a
    * long list being consumed is not kept alive by it */
  def take(a: Array[Thunk], i: Int): Thunk = { val t = a(i); a(i) = null; t }

  def whnf(m: Machine, k: Thunk): Thunk = { m.force(k); k }

  def toBool(v: Value): Boolean = v.asInstanceOf[Con].info.tag == 0
  def toMaybe(v: Value): Thunk = v match
    case k: Con if k.fields.length == 1 => k.fields(0)
    case _ => null
  def toPair(m: Machine, t: Thunk): (Thunk, Thunk) = m.force(t) match
    case k: Con if k.fields.length == 2 => (k.fields(0), k.fields(1))
    case _ => Diag.internal("not a Pair")

  /** the elements of a list */
  def items(m: Machine, t: Thunk): scala.collection.mutable.ArrayBuffer[Thunk] =
    val b = scala.collection.mutable.ArrayBuffer[Thunk]()
    var cur = m.force(t)
    while cur.asInstanceOf[Con].fields.length == 2 do
      val k = cur.asInstanceOf[Con]
      b += k.fields(0)
      cur = m.force(k.fields(1))
    b

  /** Some (head, rest) or null for the empty list */
  def uncons(m: Machine, t: Thunk): Con =
    val k = m.force(t).asInstanceOf[Con]
    if k.fields.length == 2 then k else null

  def merge(m: Machine, c: Thunk, keepA: Boolean, keepB: Boolean, keepBoth: Boolean,
            a: Vector[(Thunk, Thunk)], b: Vector[(Thunk, Thunk)]): Tree =
    val out = Vector.newBuilder[(Thunk, Thunk)]
    var i = 0
    var j = 0
    while i < a.length || j < b.length do
      if j >= b.length then { if keepA then out += a(i); i += 1 }
      else if i >= a.length then { if keepB then out += b(j); j += 1 }
      else
        val o = ord(m, c, a(i)._1, b(j)._1)
        if o < 0 then { if keepA then out += a(i); i += 1 }
        else if o > 0 then { if keepB then out += b(j); j += 1 }
        else { if keepBoth then out += a(i); i += 1; j += 1 }
    ofSorted(out.result())

  /** the built-ins on collections: name -> (name, arity, lazy argument positions, implementation), made when a
    * program first uses one (the functions of all of them cost time to set up when the JVM starts) */
  final class Table(rt: Runtime, prims: String => Option[PrimDef]):
    def self(n: String): Thunk = Thunk.done(new PrimV(prims(n).get, Machine.NoArgs))
    def tv(t: Tree): Value = new TreeV(t)
    val unitTh = Thunk.done(rt.unit)
    def maybe(t: Thunk): Value = if t == null then rt.none else rt.some(t)
    val keep: (Thunk, Thunk) => Thunk = (nv, _) => nv
    val old: (Thunk, Thunk) => Thunk = (_, ov) => ov
    lazy val self_0 = self("#List.filter")
    lazy val self_1 = self("#List.map")
    lazy val self_2 = self("#List.range-until")
    lazy val self_3 = self("#List.unique")
    lazy val self_4 = self("List.range")
    def strictFold(m: Machine, f: Thunk, a: Thunk, xs: Iterable[Thunk]): Value =
      var acc = a
      xs.foreach(x => acc = whnf(m, lazyApp(f, acc, x)))
      m.tailForce(acc)
    def entry(name: String): (String, Int, List[Int], (Machine, Array[Thunk]) => Value) = name match
      case "List.range" =>
        ("List.range", 2, Nil, (m, a) =>
          val x = m.force(a(0)).asInstanceOf[Num]
          if Num.compare(x, m.force(a(1)).asInstanceOf[Num]) > 0 then rt.nil
          else rt.cons(a(0), lazyApp(self_4, Thunk.done(Num.add(x, Num.one)), a(1))))
      case "#List.range-until" =>
        ("#List.range-until", 2, Nil, (m, a) =>
          val x = m.force(a(0)).asInstanceOf[Num]
          if Num.compare(x, m.force(a(1)).asInstanceOf[Num]) >= 0 then rt.nil
          else rt.cons(a(0), lazyApp(self_2, Thunk.done(Num.add(x, Num.one)), a(1))))
      case "#List.map" =>
        ("#List.map", 2, List(0), (m, a) =>
          val k = uncons(m, a(1))
          if k == null then rt.nil else rt.cons(lazyApp(a(0), k.fields(0)), lazyApp(self_1, a(0), k.fields(1))))
      case "#List.filter" =>
        ("#List.filter", 2, Nil, (m, a) =>
          val p = m.force(a(0))
          var t = a(1)
          var r: Value = null
          while r == null do
            val k = uncons(m, t)
            if k == null then r = rt.nil
            else if toBool(m.apply(p, Array(k.fields(0)))) then r = rt.cons(k.fields(0), lazyApp(self_0, a(0), k.fields(1)))
            else t = k.fields(1)
          r)
      case "#List.unique" =>
        ("#List.unique", 3, Nil, (m, a) =>
          val c = a(0)
          var seen = tree(m, a(1))
          var t = a(2)
          var r: Value = null
          while r == null do
            val k = uncons(m, t)
            if k == null then r = rt.nil
            else if find(m, c, k.fields(0), seen) != null then t = k.fields(1)
            else
              seen = insert(m, c, old, k.fields(0), unitTh, seen)
              r = rt.cons(k.fields(0), lazyApp(self_3, c, Thunk.done(tv(seen)), k.fields(1)))
          r)
      case "#List.back-info" =>
        ("#List.back-info", 2, Nil, (m, a) =>
          val k = Num.truncB(m.force(a(0)).asInstanceOf[Num])
          val n = rana.platform.Platform.big.toLong(k).toInt
          val xs = items(m, a(1))
          rt.pair(Thunk.done(Num.small(xs.length)), Thunk.done(rt.listOf(xs.drop(math.max(0, xs.length - n))))))
      case "#List.length" =>
        ("#List.length", 1, Nil, (m, a) =>
          var n = 0L
          var k = uncons(m, a(0))
          while k != null do { n += 1; k = uncons(m, k.fields(1)) }
          Num.small(n))
      case "#List.reverse" =>
        ("#List.reverse", 1, Nil, (m, a) =>
          var acc: Value = rt.nil
          var k = uncons(m, a(0))
          while k != null do { acc = rt.cons(k.fields(0), Thunk.done(acc)); k = uncons(m, k.fields(1)) }
          acc)
      case "#List.fold" =>
        ("#List.fold", 3, List(0, 1), (m, a) =>
          var acc = a(1)
          val f = a(0)
          var k = uncons(m, take(a, 2))
          while k != null do { acc = whnf(m, lazyApp(f, acc, k.fields(0))); k = uncons(m, k.fields(1)) }
          m.tailForce(acc))
      case "List.sort-by" =>
        ("List.sort-by", 2, Nil, (m, a) =>
          val xs = items(m, a(1)).toArray
          val sorted = xs.sortWith((x, y) => ord(m, a(0), x, y) < 0) // stable (merge sort)
          rt.listOf(sorted))
      case "#List.best" =>
        ("#List.best", 3, Nil, (m, a) =>
          val o = rana.platform.Platform.big.toLong(Num.truncB(m.force(a(1)).asInstanceOf[Num])).toInt
          val xs = items(m, a(2))
          if xs.isEmpty then rt.none
          else rt.some(xs.tail.foldLeft(xs.head)((best, y) => if ord(m, a(0), y, best) == o then y else best)))
      case "Map.empty" =>
        ("Map.empty", 0, Nil, (_, _) => tv(null))
      case "Map.singleton" =>
        ("Map.singleton", 2, List(1), (_, a) => tv(new Tree(1, a(0), a(1), null, null)))
      case "#Map.insert-with" =>
        ("#Map.insert-with", 5, List(1, 3), (m, a) =>
          tv(insert(m, a(0), (nv, ov) => lazyApp(a(1), nv, ov), a(2), a(3), tree(m, a(4)))))
      case "#Map.insert" =>
        ("#Map.insert", 4, List(2), (m, a) => tv(insert(m, a(0), keep, a(1), a(2), tree(m, a(3)))))
      case "#Map.remove" =>
        ("#Map.remove", 3, Nil, (m, a) => tv(remove(m, a(0), a(1), tree(m, a(2)))))
      case "#Map.update" =>
        ("#Map.update", 4, List(1), (m, a) =>
          val t = tree(m, a(3))
          val cur = find(m, a(0), a(2), t)
          toMaybe(m.apply(m.force(a(1)), Array(Thunk.done(maybe(cur))))) match
            case null => tv(remove(m, a(0), a(2), t))
            case v => tv(insert(m, a(0), keep, a(2), v, t)))
      case "#Map.get" =>
        ("#Map.get", 3, Nil, (m, a) => maybe(find(m, a(0), a(1), tree(m, a(2)))))
      case "#Map.has?" =>
        ("#Map.has?", 3, Nil, (m, a) => rt.bool(find(m, a(0), a(1), tree(m, a(2))) != null))
      case "#Map.size" =>
        ("#Map.size", 1, Nil, (m, a) => Num.small(size(tree(m, a(0)))))
      case "Map.to-pairs" =>
        ("Map.to-pairs", 1, Nil, (m, a) => rt.listOf(toList(tree(m, a(0))).map((k, v) => Thunk.done(rt.pair(k, v)))))
      case "Map.keys" =>
        ("Map.keys", 1, Nil, (m, a) => rt.listOf(toList(tree(m, a(0))).map(_._1)))
      case "#Map.values" =>
        ("#Map.values", 1, Nil, (m, a) => rt.listOf(toList(tree(m, a(0))).map(_._2)))
      case "#Map.map" =>
        ("#Map.map", 2, List(0), (m, a) =>
          def go(t: Tree): Tree = if t == null then null else new Tree(t.size, t.k, lazyApp(a(0), t.v), go(t.l), go(t.r))
          tv(go(tree(m, a(1)))))
      case "#Map.map-with-key" =>
        ("#Map.map-with-key", 2, List(0), (m, a) =>
          def go(t: Tree): Tree = if t == null then null else new Tree(t.size, t.k, lazyApp(a(0), t.k, t.v), go(t.l), go(t.r))
          tv(go(tree(m, a(1)))))
      case "#Map.filter-with-key" =>
        ("#Map.filter-with-key", 2, Nil, (m, a) =>
          val p = m.force(a(0))
          tv(ofSorted(toList(tree(m, a(1))).filter((k, v) => toBool(m.apply(p, Array(k, v)))))))
      case "#Map.filter" =>
        ("#Map.filter", 2, Nil, (m, a) =>
          val p = m.force(a(0))
          tv(ofSorted(toList(tree(m, a(1))).filter((_, v) => toBool(m.apply(p, Array(v)))))))
      case "#Map.from-list-with" =>
        ("#Map.from-list-with", 3, List(1), (m, a) =>
          tv(items(m, a(2)).foldLeft(null: Tree) { (t, p) =>
            val (k, v) = toPair(m, p)
            insert(m, a(0), (nv, ov) => lazyApp(a(1), nv, ov), whnf(m, k), v, t)
          }))
      case "#Map.from-list" =>
        ("#Map.from-list", 2, Nil, (m, a) =>
          tv(items(m, a(1)).foldLeft(null: Tree) { (t, p) =>
            val (k, v) = toPair(m, p)
            insert(m, a(0), keep, whnf(m, k), v, t)
          }))
      case "#Map.union-with" =>
        ("#Map.union-with", 4, List(1), (m, a) =>
          tv(toList(tree(m, a(3))).foldLeft(tree(m, a(2))) { case (t, (k, v)) =>
            insert(m, a(0), (bv, av) => lazyApp(a(1), av, bv), k, v, t)
          }))
      case "Set.empty" =>
        ("Set.empty", 0, Nil, (_, _) => tv(null))
      case "Set.singleton" =>
        ("Set.singleton", 1, Nil, (_, a) => tv(new Tree(1, a(0), unitTh, null, null)))
      case "#Set.from-list" =>
        ("#Set.from-list", 2, Nil, (m, a) =>
          tv(items(m, a(1)).foldLeft(null: Tree)((t, x) => insert(m, a(0), old, whnf(m, x), unitTh, t))))
      case "#Set.insert" =>
        ("#Set.insert", 3, Nil, (m, a) => tv(insert(m, a(0), old, a(1), unitTh, tree(m, a(2)))))
      case "#Set.remove" =>
        ("#Set.remove", 3, Nil, (m, a) => tv(remove(m, a(0), a(1), tree(m, a(2)))))
      case "#Set.has?" =>
        ("#Set.has?", 3, Nil, (m, a) => rt.bool(find(m, a(0), a(1), tree(m, a(2))) != null))
      case "#Set.size" =>
        ("#Set.size", 1, Nil, (m, a) => Num.small(size(tree(m, a(0)))))
      case "#Set.to-list" =>
        ("#Set.to-list", 1, Nil, (m, a) => rt.listOf(toList(tree(m, a(0))).map(_._1)))
      case "#Set.union" =>
        ("#Set.union", 3, Nil, (m, a) => tv(merge(m, a(0), true, true, true, toList(tree(m, a(1))), toList(tree(m, a(2))))))
      case "#Set.intersection" =>
        ("#Set.intersection", 3, Nil, (m, a) => tv(merge(m, a(0), false, false, true, toList(tree(m, a(1))), toList(tree(m, a(2))))))
      case "#Set.difference" =>
        ("#Set.difference", 3, Nil, (m, a) => tv(merge(m, a(0), true, false, false, toList(tree(m, a(1))), toList(tree(m, a(2))))))
      case "#Set.subset?" =>
        ("#Set.subset?", 3, Nil, (m, a) =>
          val x = tree(m, a(1))
          val y = tree(m, a(2))
          rt.bool(size(x) <= size(y) && toList(x).forall((k, _) => find(m, a(0), k, y) != null)))
      case "#Set.filter" =>
        ("#Set.filter", 2, Nil, (m, a) =>
          val p = m.force(a(0))
          tv(ofSorted(toList(tree(m, a(1))).filter((k, _) => toBool(m.apply(p, Array(k)))))))
      case "#Set.fold" =>
        ("#Set.fold", 3, List(0, 1), (m, a) => strictFold(m, a(0), a(1), toList(tree(m, a(2))).map(_._1)))
      case _ => null
