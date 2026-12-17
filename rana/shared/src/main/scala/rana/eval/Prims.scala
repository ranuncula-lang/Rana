package rana.eval

import rana.Diag
import rana.core.CtorInfo
import rana.platform.Platform
import rana.text.Grapheme

/** Built-ins named `#name` in the prelude. */
object Prims:
  private def strict(ps: Int*): Int = ps.foldLeft(0)((m, i) => m | (1 << i))
  private val S0 = strict(0)
  private val S01 = strict(0, 1)

  private def num(m: Machine, t: Thunk, what: String): Num = t.value match
    case n: Num => n
    case v => Diag.runtime(s"$what expected a number but got ${Show.kind(v)}")
  private def text(t: Thunk, what: String): String = t.value match
    case s: Text => s.s
    case v => Diag.runtime(s"$what expected a text but got ${Show.kind(v)}")
  private def forcedText(m: Machine, t: Thunk, what: String): String = m.force(t) match
    case s: Text => s.s
    case v => Diag.runtime(s"$what expected a text but got ${Show.kind(v)}")

  def ctorFn(info: CtorInfo): PrimDef = new PrimDef(info.name, info.arity, 0, (_, a) => new Con(info, a))

  def table(rt: Runtime): Map[String, PrimDef] =
    def p(name: String, arity: Int, s: Int)(f: (Machine, Array[Thunk]) => Value) = name -> new PrimDef(name, arity, s, f)
    def arith(name: String, op: (Num, Num) => Num) = p(name, 2, S01)((m, a) => op(num(m, a(0), name), num(m, a(1), name)))
    def compare(name: String, ok: Int => Boolean) = p(name, 2, S01) { (m, a) =>
      (a(0).value, a(1).value) match
        case (x: Num, y: Num) => rt.bool(ok(Num.compare(x, y)))
        case (x: Text, y: Text) => rt.bool(ok(x.s.compareTo(y.s)))
        case (x: FloatV, y: FloatV) => rt.bool(ok(java.lang.Double.compare(x.v, y.v)))
        case (x, _) => Diag.runtime(s"`$name` cannot compare ${Show.kind(x)}")
    }
    def action(name: String, arity: Int, fails: Boolean = false)(run: (Machine, Array[Thunk]) => AnyRef) =
      val act = new Action(name, fails, run)
      p(name, arity, 0)((_, a) => new IoAct(act, a))

    Map(
      p("add", 2, S01) { (m, a) =>
        (a(0).value, a(1).value) match
          case (x: Num, y: Num) => Num.add(x, y)
          case (x: FloatV, y: FloatV) => new FloatV(x.v + y.v)
          case (x: Text, y: Text) => new Text(x.s + y.s)
          case (x, _) => Diag.runtime(s"`+` cannot add ${Show.kind(x)}")
      },
      arith("sub", Num.sub),
      arith("mul", Num.mul),
      arith("div", Num.div),
      p("neg", 1, S0)((m, a) => Num.neg(num(m, a(0), "~"))),
      p("Num.trunc", 1, S0)((m, a) => Num.trunc(num(m, a(0), "Num.trunc"))),
      compare("lt", _ < 0), compare("le", _ <= 0), compare("gt", _ > 0), compare("ge", _ >= 0),
      p("eq", 2, S01)((m, a) => rt.bool(equal(m, a(0).value, a(1).value))),
      p("Text.concat", 2, S01)((_, a) => new Text(text(a(0), "+") + text(a(1), "+"))),
      p("Text.length", 1, S0)((_, a) => Num.small(Grapheme.length(text(a(0), "length")))),
      p("Text.graphemes", 1, S0)((_, a) => rt.list(Grapheme.clusters(text(a(0), "Text.graphemes")).map(new Text(_)))),
      p("inspect", 1, S0)((m, a) => new Text(Show.inspect(m, a(0).value))),
      p("display", 1, S0)((m, a) => new Text(Show.display(m, a(0).value))),
      // for choosing per-type implementations at run time until the type checker does it
      p("kind", 1, S0) { (_, a) =>
        Num.small(a(0).value match
          case k: Con => k.info.typeName match
            case "List" => 0
            case "Maybe" => 1
            case "Result" => 2
            case _ => 9
          case _: Io => 3
          case _: Num => 4
          case _: Text => 5
          case _ => 9)
      },
      // until the type checker chooses implementations: the key of a value's type
      p("type-key", 1, S0) { (_, a) =>
        new Text(a(0).value match
          case k: Con => k.info.typeName
          case _: Num => "Num"
          case _: FloatV => "Float"
          case _: Text => "Text"
          case _: Io => "Eff"
          case _: Clo | _: PrimV => "->"
          case _ => "?")
      },
      // [front.. ..rest back..]: Some (Pair init last-k) when the list has at least k elements
      p("List.back-split", 2, S0) { (m, a) =>
        val k = num(m, a(0), "List.back-split") match
          case s: Small => s.v.toInt
          case _ => 0
        val xs = scala.collection.mutable.ArrayBuffer[Thunk]()
        var cur = m.force(a(1))
        while cur.asInstanceOf[Con].info.name == "Cons" do
          val c = cur.asInstanceOf[Con]
          xs += c.fields(0)
          cur = m.force(c.fields(1))
        if xs.length < k then rt.none
        else
          def lst(ts: Iterable[Thunk]): Value = ts.toSeq.reverseIterator.foldLeft(rt.nil: Value)((t, h) => rt.cons(h, Thunk.done(t)))
          rt.some(Thunk.done(rt.pair(Thunk.done(lst(xs.take(xs.length - k))), Thunk.done(lst(xs.drop(xs.length - k))))))
      },
      p("extern", 3, 0)((_, a) => Diag.runtime("`extern` is not supported by this prototype yet")),
      p("seq", 2, S0)((m, a) => m.tailForce(a(1))),
      p("error", 1, S0)((_, a) => Diag.runtime(text(a(0), "error"))),
      p("Eff.then", 2, 0)((_, a) => new IoThen(a(0), a(1))),
      p("Eff.pure", 1, 0)((_, a) => new IoPure(a(0))),
      p("Eff.run", 1, 0)((m, a) => m.tailRunPure(a(0))),
      action("Io.println", 1) { (m, a) => rt.output.out(forcedText(m, a(0), "Io.println") + "\n"); rt.unit },
      action("Io.print", 1) { (m, a) => rt.output.out(forcedText(m, a(0), "Io.print")); rt.unit },
      action("Io.eprintln", 1) { (m, a) => rt.output.err(forcedText(m, a(0), "Io.eprintln") + "\n"); rt.unit },
      // experimental (not in the 0.10 spec): HTTP GET, and waiting, for trying operations that finish later
      action("Io.fetch", 1, fails = true) { (m, a) =>
        rt.fromAsync(Platform.httpGet(forcedText(m, a(0), "Io.fetch"))) {
          case Right(body) => rt.ok(new Text(body))
          case Left(msg) => rt.errV(rt.ioError(msg))
        }
      },
      action("Io.sleep", 1) { (m, a) =>
        val ms = m.force(a(0)) match
          case n: Small => n.v
          case v => Diag.runtime(s"Io.sleep expected an integer but got ${Show.kind(v)}")
        rt.fromAsync(Platform.sleep(ms))(_ => rt.unit)
      },
    )

  /** structural equality; walks lists without the host stack */
  def equal(m: Machine, x0: Value, y0: Value): Boolean =
    val work = new java.util.ArrayDeque[(Value, Value)]()
    work.push((x0, y0))
    while !work.isEmpty do
      val (x, y) = work.pop()
      (x, y) match
        case (a: Num, b: Num) => if !Num.equal(a, b) then return false
        case (a: Text, b: Text) => if a.s != b.s then return false
        case (a: FloatV, b: FloatV) => if a.v != b.v then return false
        case (a: Con, b: Con) =>
          if a.info ne b.info then
            if a.info.typeName != b.info.typeName then Diag.runtime(s"`=` compared values of different types")
            return false
          var i = a.fields.length - 1
          while i >= 0 do
            work.push((m.force(a.fields(i)), m.force(b.fields(i))))
            i -= 1
        case _ => Diag.runtime(s"`=` cannot compare ${Show.kind(x)} with ${Show.kind(y)}")
    true
