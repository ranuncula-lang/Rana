package rana

import java.io.ByteArrayOutputStream
import java.nio.file.{Files, Paths}
import java.util.IdentityHashMap
import rana.core.CtorInfo
import rana.eval.*
import rana.ir.*
import rana.platform.Platform
import scala.collection.mutable
import scala.collection.mutable.ArrayBuffer

/** Developer tool: writes the intermediate code of programs, prelude included, to files that the Rust prototype
  * (prototype-rust/) runs.
  * usage: DumpCode [--used] [--cases] OUTDIR FILE|FOLDER...
  *
  * Each program becomes OUTDIR/NAME.rir. `--used` leaves out the globals that the program cannot reach. `--cases`
  * reads the programs as tests/cases are read (the mode and the version markers, see CaseRunner). A program with an
  * error before evaluation has no file; its error is printed.
  *
  * The format: numbers are LEB128 varints, texts are their length in bytes and UTF-8.
  *   file    = "RIR\n" FORMAT version ctors prelude prims nodes globals entry inspect tests
  *   ctors   = n, n * (name type tag arity (0 | 1 names))         names = n, n * text
  *   prelude = n, n * (short name, constructor)
  *   prims   = n, n * (name, arity)                               built-in functions
  *   nodes   = n, n * node                                        a node comes after the nodes it uses
  *   globals = n, n * (name, node)
  *   entry, inspect = 0 | 1 global                                tests = n, n * (name, global)
  * The nodes are written below, in `node`. */
object DumpCode:
  final val Format = 1

  /** stands for a built-in without parameters (a constant), whose value is not made here */
  private final class PrimName(val name: String)

  def main(args: Array[String]): Unit =
    val (flags, rest) = args.toList.partition(_.startsWith("--"))
    val out = rest.head
    Files.createDirectories(Paths.get(out))
    // the code is walked recursively
    val t = new Thread(null, () => rest.tail.foreach(p => one(out, p, flags.contains("--used"), flags.contains("--cases"))), "dump", 1L << 30)
    t.start()
    t.join()

  private def one(out: String, path: String, used: Boolean, cases: Boolean): Unit =
    val isDir = Platform.isDir(path)
    val name = Paths.get(path).getFileName.toString.stripSuffix(".rana")
    try
      val sources = (if isDir then Platform.sourceFiles(path) else List(path)).map { f =>
        val text = Driver.decode(f, Platform.readBytes(f))
        (Paths.get(f).getFileName.toString, if cases then CaseRunner.fillVersion(text) else text)
      }
      val lines = if cases then sources.flatMap(_._2.split("\n")).map(l => if l.startsWith(";;; ") then l.substring(1) else l) else Nil
      if lines.contains(";; mode: check") then println(s"$name: check")
      else
        val mode = if lines.contains(";; mode: test") then Driver.Mode.Test else Driver.Mode.Run
        val l = Driver.load(sources, if isDir then path else Platform.dirOf(path), mode)
        val bytes = new Writer(l, used).run()
        Files.write(Paths.get(out, name + ".rir"), bytes)
        println(s"$name: ${bytes.length} bytes")
    catch
      case e: Diag.Error => println(s"$name: error ${e.code}")
      case _: StackOverflowError => println(s"$name: error E0601")

  private[rana] final class Buf:
    val b = new ByteArrayOutputStream
    def num(v: Long): Unit =
      var x = v
      while (x & ~0x7fL) != 0 do { b.write(((x & 0x7f) | 0x80).toInt); x >>>= 7 }
      b.write(x.toInt)
    def text(s: String): Unit =
      val u = s.getBytes("UTF-8")
      num(u.length)
      b.write(u, 0, u.length)
    def opt(x: Option[Int]): Unit = x match
      case None => num(0)
      case Some(v) => num(1); num(v)
    def add(o: Buf): Unit = o.b.writeTo(b)

  private final class Writer(l: Driver.Loaded, used: Boolean):
    private val prog = Opt.run(l.program)
    private val table = new Prims.Table(new rana.eval.Runtime(prog.preludeCtors, StdOutput))
    private val primNames = new IdentityHashMap[PrimDef, String]()

    private def lookup(name: String): Option[PrimDef] =
      val arity = if prog.externs.contains(name) then Some(0) else table.get(name).orElse(Prims.dynamic(name)).map(_.arity)
      arity.map { n =>
        val p = new PrimDef(name, n, 0, (_, _) => new HostV(new PrimName(name)))
        primNames.put(p, name)
        p
      }

    private val thunks = new Compile(prog, lookup).run()
    private val names = prog.defs.map(_._1).distinct
    private val slots = mutable.LinkedHashMap[String, Int]()
    private val order = ArrayBuffer[String]()

    private val ctors = mutable.LinkedHashMap[(String, String, Int), Int]()
    private val ctorBuf = new Buf
    private val prims = mutable.LinkedHashMap[String, Int]()
    private val primBuf = new Buf
    private val nodes = new Buf
    private var count = 0
    private val done = new IdentityHashMap[Code, Integer]()

    private def ctor(c: CtorInfo): Int = ctors.getOrElseUpdate((c.name, c.typeName, c.tag), {
      ctorBuf.text(c.name); ctorBuf.text(c.typeName); ctorBuf.num(c.tag); ctorBuf.num(c.arity)
      c.fields match
        case None => ctorBuf.num(0)
        case Some(fs) => ctorBuf.num(1); ctorBuf.num(fs.length); fs.foreach(ctorBuf.text)
      ctors.size
    })
    private def prim(name: String, arity: Int): Int = prims.getOrElseUpdate(name, { primBuf.text(name); primBuf.num(arity); prims.size })
    private def global(name: String): Int = slots.getOrElseUpdate(name, { order += name; slots.size })

    def run(): Array[Byte] =
      val prelude = prog.preludeCtors.toList.sortBy(_._1).map((k, c) => (k, ctor(c)))
      if !used then names.foreach(global)
      val roots = (prog.entry.map(_._1).toList ++ prog.inspect ++ l.tests.map(_._2)).map(global)
      val globals = new Buf
      var i = 0
      while i < order.length do // `order` grows
        val t = thunks(order(i))
        globals.text(order(i))
        globals.num(if t.value != null then value(t.value) else node(t.code))
        i += 1
      val b = new Buf
      b.b.writeBytes("RIR\n".getBytes)
      b.num(Format)
      b.text(Driver.version)
      b.num(ctors.size); b.add(ctorBuf)
      b.num(prelude.length); prelude.foreach((k, c) => { b.text(k); b.num(c) })
      b.num(prims.size); b.add(primBuf)
      b.num(count); b.add(nodes)
      b.num(order.length); b.add(globals)
      b.opt(prog.entry.map(e => slots(e._1)))
      b.opt(prog.inspect.map(slots))
      b.num(l.tests.length); l.tests.foreach((n, k) => { b.text(n); b.num(slots(k)) })
      b.b.toByteArray

    private def write(tag: Int)(f: => Unit): Int =
      nodes.num(tag)
      f
      count += 1
      count - 1

    private def value(v: Value): Int = v match
      case n: Num if Num.isInt(n) => write(0)(nodes.text(Num.show(n)))
      case n: Num => write(1) { nodes.text(Num.num(n).toString); nodes.text(Num.den(n).toString) }
      case f: FloatV => write(2) {
        val bits = java.lang.Double.doubleToRawLongBits(f.v)
        for i <- 0 until 8 do nodes.b.write((bits >>> (8 * i)).toInt & 0xff)
      }
      case t: Text => write(3)(nodes.text(t.s))
      case k: Con => { val c = ctor(k.info); write(4)(nodes.num(c)) }
      case h: HostV => h.obj match
        case p: PrimName => { val i = prim(p.name, 0); write(5)(nodes.num(i)) }
      case p: PrimV if primNames.containsKey(p.prim) => { val i = prim(p.prim.name, p.prim.arity); write(5)(nodes.num(i)) }
      // the function of a constructor or of an operation: what it returns tells which
      case p: PrimV => p.prim.fn(null, new Array[Thunk](p.prim.arity)) match
        case k: Con => { val c = ctor(k.info); write(4)(nodes.num(c)) }
        case o: IoOp => write(6) { nodes.text(o.key); nodes.num(p.prim.arity) }
      case o: IoOp => write(6) { nodes.text(o.key); nodes.num(0) }
      case _ => sys.error(s"DumpCode: a literal of the class ${v.getClass.getName}")

    private def all(cs: Array[Code]): Array[Int] = cs.map(node)
    private def list(ns: Array[Int]): Unit = { nodes.num(ns.length); ns.foreach(n => nodes.num(n)) }

    /** the number of the node of c; code that is shared stays shared */
    private def node(c: Code): Int =
      val old = done.get(c)
      if old != null then old
      else
        val n = c match
          case d: Deferred => node(d.get)
          case x: Lit => value(x.v)
          case x: Ref => write(7) { nodes.num(x.depth); nodes.num(x.idx) }
          case x: Glob => { val g = global(x.name); write(8)(nodes.num(g)) }
          case x: Lam => { val b = node(x.body); write(9) { nodes.num(x.arity); nodes.num(b) } }
          case x: Let => { val rs = all(x.rhss); val b = node(x.body); write(10) { list(rs); nodes.num(b) } }
          case x: App => { val f = node(x.f); val as = all(x.args); write(11) { nodes.num(f); list(as) } }
          case x: MkCon => { val k = ctor(x.info); val as = all(x.args); write(12) { nodes.num(k); list(as) } }
          case x: Switch =>
            val (s, m, f) = (node(x.scrut), node(x.onMatch), node(x.onFail))
            write(13) { List(s, x.tag, x.nfields, m, f).foreach(n => nodes.num(n)) }
          case x: IfLit =>
            val (s, v, m, f) = (node(x.scrut), value(x.lit), node(x.onMatch), node(x.onFail))
            write(14)(List(s, v, m, f).foreach(n => nodes.num(n)))
          case x: NoMatch => write(15)(nodes.text(x.where))
          case x: Select => { val s = node(x.scrut); val as = all(x.arms); write(16) { nodes.num(s); list(as) } }
          case x: MkHandle =>
            val comp = node(x.comp)
            val fns = all(x.fns)
            val pure = Option(x.pure).map(node)
            write(17) {
              nodes.num(comp)
              nodes.num(fns.length)
              fns.indices.foreach { i => nodes.text(x.keys(i)); nodes.num(if x.wraps(i) then 1 else 0); nodes.num(fns(i)) }
              nodes.opt(pure)
              nodes.num(if x.pureWrap then 1 else 0)
            }
        done.put(c, n)
        n
