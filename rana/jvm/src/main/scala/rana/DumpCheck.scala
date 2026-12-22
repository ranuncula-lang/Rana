package rana

import java.nio.file.{Files, Paths}
import java.util.IdentityHashMap
import rana.check.*
import rana.check.Types.prune
import rana.core.Core
import rana.eval.{FloatV, Num, Text}
import rana.front.{Desugar, E, FPArg, FPat, SumInfo, XItem, XNs}
import rana.platform.Platform
import rana.syntax.{Item, Lexer, NumV, Parser, TypeNames, Where}
import scala.collection.mutable
import scala.collection.mutable.ArrayBuffer

/** Developer tool: writes what the type checker reads and what it finds, to compare the checker of the Rust prototype
  * (prototype-rust/src/check) with this one.
  * usage: DumpCheck OUTDIR [--cases FILE|FOLDER...]     writes prelude.rct and prelude.txt, and NAME.rct and NAME.txt
  *                                                      of each program (read as tests/cases are, see CaseRunner)
  *        DumpCheck --time N                            the time to check the prelude, N times in one process
  *
  * NAME.rct is the tree after desugaring. Numbers are LEB128 varints, texts are their length in bytes and UTF-8.
  *   file     = "RCT\n" FORMAT texts sources nodes sums ops uncommon prims externs items namespaces entry needMain base
  *   texts    = n, n * text                      a `name` below is an index in this table
  *   sources  = n, n * name                      pos = source, offset
  *   nodes    = n, n * (tag, pos, fields)        a node comes after the nodes it uses; the fields are in `node`
  *   sums     = n, n * (name, (0 | 1 path), nparams, constructors)
  *              constructor = name, arity, (0 | 1 field names), strict fields
  *   ops      = n, n * (name, arity)             operations of effects
  *   uncommon = n, n * name                      fields without an accessor
  *   prims    = n, n * (name, isIo, node)        types of the built-ins (only in the prelude)
  *   externs  = n, n * (node, file, function, full name, pos)    the declarations with `extern`
  *   items    = n, n * item                      the prelude; `item` below
  *   namespaces = n, n * (name, path, pos, items)
  *   entry    = 0 | 1 name pos
  *   base     = name                             the folder of the program, where the paths of modules start
  * A file of a program has only what the program adds to the prelude.
  *
  * NAME.diag is what `rana` shows of a program before it runs: its warnings, then its error or `ok`. A program with an
  * error before the check has only this file.
  *
  * NAME.txt is the result, a line for each fact with fields separated by tabs. Type variables are numbered in the order
  * they appear in the line, and local variables in the order they appear in the code. In a message, `\`, a tab and an
  * end of line are written `\\`, `\t` and `\n`.
  *   rana-check-result FORMAT
  *   def   NAME SLOT TYPE (GROUP: TYPE)*         a definition and the implementations it requires
  *   group NAME TYPE                             a name with implementations
  *   impl  GROUP SLOT TYPE (GROUP: TYPE)*        an implementation
  *   code  SLOT CORE                             the core: which implementations were chosen. `@OFFSET` is the place of
  *                                               a node, `@SOURCE:OFFSET` if the node before it is in another source
  *   entry SLOT, inspect SLOT, server, test NAME SLOT
  *   report NAME TEXT                            what `rana check` shows, of a program
  *   error CODE KIND MESSAGE SOURCE OFFSET       instead of all others
  *   note MESSAGE SOURCE OFFSET                  after an error
  *   warning CODE MESSAGE SOURCE OFFSET          after the others or an error */
object DumpCheck:
  final val Format = 2

  def main(args: Array[String]): Unit =
    // trees are walked recursively
    val t = new Thread(null, () => run(args.toList), "dump", 1L << 30)
    t.start()
    t.join()

  private def run(args: List[String]): Unit = args match
    case List("--time", n) =>
      for _ <- 1 to n.toInt do
        val (ds, items) = prelude()
        val c = new Checker(ds)
        val t0 = System.nanoTime()
        c.checkPrelude(items)
        println(f"${(System.nanoTime() - t0) / 1e6}%.1f")
    case out :: rest =>
      Files.createDirectories(Paths.get(out))
      val (ds, items) = prelude()
      val tree = new TreeWriter(ds, Map(), Map(), 0).file(items, Nil, None, false, "", withPrims = true)
      Files.write(Paths.get(out, "prelude.rct"), tree)
      val c = new Checker(ds)
      c.checkPrelude(items)
      Files.writeString(Paths.get(out, "prelude.txt"), new ResultWriter(c, Set()).text(None))
      rest.drop(1).foreach(program(out, _))
    case Nil => println("usage: DumpCheck OUTDIR [--cases FILE|FOLDER...] | DumpCheck --time N")

  /** the prelude after desugaring (as in Driver) */
  private def prelude(): (Desugar, List[XItem]) =
    val toks = Lexer.tokenize(Driver.preludeSource, internal = true)
    val types = new TypeNames
    types.collect(toks)
    val ds = new Desugar
    val items = ds.lowerPrelude(Parser.parseSource(toks, types, internal = true))
    ds.warnings.clear()
    (ds, items)

  private lazy val snapshot = Platform.preludeSnapshot().get

  private def program(out: String, path: String): Unit =
    val isDir = Platform.isDir(path)
    val name = Paths.get(path).getFileName.toString.stripSuffix(".rana")
    val base = if isDir then path else Platform.dirOf(path)
    def diagnostics(warnings: List[Diag.Warn], end: String): Unit =
      Files.writeString(Paths.get(out, name + ".diag"), (warnings.map(_.render) :+ end).map(_ + "\n").mkString)
    try
      val sources = (if isDir then Platform.sourceFiles(path) else List(path)).map { f =>
        (Paths.get(f).getFileName.toString, CaseRunner.fillVersion(Driver.decode(f, Platform.readBytes(f))))
      }
      val directives = sources.flatMap(_._2.split("\n")).map(l => if l.startsWith(";;; ") then l.substring(1) else l)
      val mode =
        if directives.contains(";; mode: test") then Driver.Mode.Test
        else if directives.contains(";; mode: check") then Driver.Mode.Check
        else Driver.Mode.Run
      val needMain = mode == Driver.Mode.Run
      // the driver decides whether the program is valid up to the desugaring; its answer is compared with ours below
      val answer =
        try
          val loaded = asErrors(Driver.load(sources, base, mode))
          diagnostics(loaded.warnings, "ok")
          Right(loaded.report)
        catch case e: Diag.Error =>
          diagnostics(e.warnings, e.render)
          if e.kind == Diag.Kind.Syntax then throw e else Left(e.code)
      val (nss, entry) = namespaces(sources, base)
      val (ds, c, _) = Snapshot.read(snapshot, Driver.preludeSource.text, () => Driver.preludeSource).get
      val slots = c.codes.keySet.toSet
      val tree = new TreeWriter(ds, ds.sumTable.toMap, ds.opKeys.toMap, ds.uncommonFields.length)
      val xns = ds.lowerProgram(nss)
      Files.write(Paths.get(out, name + ".rct"), tree.file(Nil, xns, entry, needMain, base, withPrims = false))
      val (text, ours) =
        try
          val r = asErrors(c.checkSources(xns, entry, needMain))
          (new ResultWriter(c, slots).text(Some(r)), Right(c.report.toList))
        catch case e: Diag.Error =>
          (new ResultWriter(c, slots).error(e), Left(e.code))
      Files.writeString(Paths.get(out, name + ".txt"), text)
      // E0573 is found by the driver after the check
      if ours != answer && answer != Left("E0573") then println(s"$name: DIFFERS FROM THE DRIVER")
      println(s"$name: ${ours.fold(code => s"error $code", _ => "ok")}")
    catch
      case e: Diag.Error =>
        if !Files.exists(Paths.get(out, name + ".diag")) then diagnostics(e.warnings, e.render)
        println(s"$name: before the check, error ${e.code}")
      case _: StackOverflowError => println(s"$name: before the check, error E0601")

  /** An internal error (R0999) of the checker is a result like the others. */
  private def asErrors[A](f: => A): A =
    try f
    catch case e: Diag.Runtime => throw new Diag.Error(Diag.Kind.Run, e.code, e.msg, None)

  /** the namespaces of a program and its entry, as Driver.loadOnce finds them in a valid program */
  private def namespaces(sources: List[(String, String)], base: String): (List[(String, Pos, List[Item])], Option[(String, Pos)]) =
    val types = new TypeNames
    def tokens(name: String, text: String) = { val t = Lexer.tokenize(new Source(name, text)); types.collect(t); t }
    val toks = sources.map(tokens(_, _))
    val libs = toks.map(Parser.parseSource(_, types)).flatten.collect { case Item.IProject(es, _) => es }.flatten
      .filter(_.key == "libs").flatMap(_.list.getOrElse(Nil)).map(_._1)
    val libToks = libs.flatMap(d => Platform.sourceFiles(Platform.join(base, d))).map(f => tokens(f, Driver.decode(f, Platform.readBytes(f))))
    val nss = ArrayBuffer[(String, Pos, List[Item])]()
    var entry = Option.empty[(String, Pos)]
    toks.map(Parser.parseSource(_, types)).foreach { items =>
      val loose = ArrayBuffer[Item]()
      items.foreach {
        case Item.IProject(es, _) => entry = es.find(_.key == "entry").map(e => (e.value, e.vpos))
        case Item.INs(name, p, its) => nss += ((name, p, its))
        case it => loose += it
      }
      if loose.nonEmpty then nss += (("Main", loose.head.pos.copy(off = 0), loose.toList))
    }
    libToks.flatMap(Parser.parseSource(_, types)).foreach {
      case Item.INs(name, p, its) => nss += ((name, p, its))
      case _ => ()
    }
    (nss.toList, entry)

  // ---- the tree ----
  /** writes what `ds` holds beyond `sumsBefore`, `opsBefore` and the first `uncommonBefore` fields (the prelude's) */
  private final class TreeWriter(ds: Desugar, sumsBefore: Map[String, SumInfo], opsBefore: Map[String, Int], uncommonBefore: Int):
    private type Buf = DumpCode.Buf
    private def newBuf(f: Buf => Unit): Buf = { val b = new DumpCode.Buf; f(b); b }

    private val texts = mutable.LinkedHashMap[String, Int]()
    private val sources = new IdentityHashMap[Source, Integer]()
    private val sourceNames = ArrayBuffer[String]()
    private val nodes = new DumpCode.Buf
    private var count = 0
    private val done = new IdentityHashMap[E, Integer]()

    extension (b: Buf)
      private def name(s: String): Unit = b.num(texts.getOrElseUpdate(s, texts.size))
      private def pos(p: Pos): Unit =
        if !sources.containsKey(p.src) then { sources.put(p.src, sources.size); sourceNames += p.src.name }
        b.num(sources.get(p.src).toLong)
        b.num(p.off)
      private def flag(x: Boolean): Unit = b.num(if x then 1 else 0)
      private def list[A](l: Iterable[A])(f: A => Unit): Unit = { b.num(l.size); l.foreach(f) }
      private def option[A](o: Option[A])(f: A => Unit): Unit = { b.flag(o.isDefined); o.foreach(f) }
      private def expr(e: E): Unit = b.num(node(e))

    def file(items: List[XItem], nss: List[XNs], entry: Option[(String, Pos)], needMain: Boolean, base: String, withPrims: Boolean): Array[Byte] =
      val body = newBuf { b =>
        b.list(ds.sumTable.toList.filter((k, s) => !sumsBefore.get(k).exists(_ eq s)).map(_._2))(sum(b, _))
        b.list(ds.opKeys.toList.filter((k, n) => !opsBefore.get(k).contains(n)).sorted)((k, n) => { b.name(k); b.num(n) })
        b.list(ds.uncommonFields.drop(uncommonBefore))(b.name)
        b.list(if withPrims then PrimSigs.table.toList.sortBy(_._1) else Nil) { case (n, (sig, _)) =>
          b.name(n)
          b.flag(PrimSigs.ioActions(n))
          val toks = Lexer.tokenize(new Source(s"<builtin $n>", sig), internal = true)
          b.expr(ds.lowerTy(Nil, Nil, new Parser(toks, new TypeNames, true).parseType()))
        }
        b.list(if withPrims then Nil else ds.externs.toList) { case (ty, file, f, full, p) =>
          b.expr(ty); b.name(file); b.name(f); b.name(full); b.pos(p)
        }
        b.list(items)(item(b, _))
        b.list(nss)(namespace(b, _))
        b.option(entry)((n, p) => { b.name(n); b.pos(p) })
        b.flag(needMain)
        b.name(base)
      }
      val names = newBuf(b => b.list(sourceNames)(b.name))
      val all = newBuf { b =>
        b.b.writeBytes("RCT\n".getBytes)
        b.num(Format)
        b.list(texts.keys)(b.text)
        b.add(names)
        b.num(count)
        b.add(nodes)
        b.add(body)
      }
      all.b.toByteArray

    private def sum(b: Buf, s: SumInfo): Unit =
      b.name(s.full)
      b.option(s.path)(p => b.list(p)(b.name))
      b.num(s.nparams)
      b.list(s.ctors.zipWithIndex) { case ((c, fields, names), i) =>
        b.name(c)
        b.num(fields.length)
        b.option(names)(ns => b.list(ns)(b.name))
        b.list(s.strict.lift(i).getOrElse(Nil))(b.flag)
      }

    private def namespace(b: Buf, x: XNs): Unit =
      b.name(x.name); b.list(x.path)(b.name); b.pos(x.pos); b.list(x.items)(item(b, _))

    private def item(b: Buf, x: XItem): Unit = x match
      case XItem.XType(n, rhs, p) => b.num(0); b.name(n); b.pos(p); b.expr(rhs)
      case XItem.XAnn(n, ty, p, where) =>
        b.num(1); b.name(n); b.pos(p); b.expr(ty)
        b.list(where)((w: Where) => { b.name(w.v); b.list(w.names)((n, q) => { b.name(n); b.pos(q) }) })
      // whether the right side is made from a type definition (it is not a test)
      case XItem.XDef(n, rhs, p) => b.num(2); b.name(n); b.pos(p); b.expr(rhs); b.flag(ds.generated.exists(_ eq rhs))
      case XItem.XDecl(n, ty, p) => b.num(3); b.name(n); b.pos(p); b.expr(ty)
      // whether it is derived, and whether it is kept only if every field has `compare`
      case XItem.XImpl(n, ty, rhs, p, derived) =>
        b.num(4); b.name(n); b.pos(p); b.expr(ty); b.expr(rhs); b.flag(derived.isDefined); b.flag(ds.derivedCompare.contains(rhs))
      case XItem.XSub(ns) => b.num(5); namespace(b, ns)
      case XItem.XEffect(n, k, p) => b.num(6); b.name(n); b.pos(p); b.num(k)
      case XItem.XDeprecated(n, p, desc) => b.num(7); b.name(n); b.pos(p); b.name(desc)

    private def node(e: E): Int =
      val old = done.get(e)
      if old != null then old
      else
        def fields(tag: Int)(f: Buf => Unit): (Int, Buf) = (tag, newBuf(f))
        val (tag, body) = e match
          case E.Var(n, _) => fields(0)(_.name(n))
          case E.Num(NumV.NNum(q), _) => fields(1)(_.name(exact(q)))
          case E.Num(NumV.NFloat(f), _) => fields(2)(_.name(bits(f)))
          case E.Str(s, _) => fields(3)(_.name(s))
          case E.App(f, args, _) => fields(4) { b => b.expr(f); b.list(args)(b.expr) }
          case E.Lam(types, body, _) => fields(5) { b => b.list(types)(b.expr); b.expr(body) }
          case E.SLam(n, body, _) => fields(6) { b => b.num(n); b.expr(body) }
          case E.Bind(n, rhs, body, _) => fields(7) { b => b.name(n); b.expr(rhs); b.expr(body) }
          case E.Sugar(kind, args, _) => fields(8) { b => b.name(kind); b.list(args)((x, isField) => { b.expr(x); b.flag(isField) }) }
          case E.Case(v, arms, _) => fields(9) { b =>
            b.expr(v)
            b.list(arms) { a => b.list(a.pats)(pat(b, _)); b.option(a.guard)(b.expr); b.expr(a.body); b.pos(a.pos) }
          }
          case E.Destr(p, rhs, body, _) => fields(10) { b => pat(b, p); b.expr(rhs); b.expr(body) }
          case E.LetRec(defs, body, _) => fields(11) { b =>
            b.list(defs)((n, p, ann, rhs) => { b.name(n); b.pos(p); b.option(ann)(b.expr); b.expr(rhs) })
            b.expr(body)
          }
          case E.At(x, ty, _) => fields(12) { b => b.expr(x); b.expr(ty) }
          case E.Handle(c, arms, _) => fields(13) { b => b.expr(c); b.list(arms)(a => { b.name(a.op); b.pos(a.opPos); b.expr(a.fn) }) }
        nodes.num(tag)
        nodes.pos(e.pos)
        nodes.add(body)
        done.put(e, count)
        count += 1
        count - 1

    private def pat(b: Buf, p: FPat): Unit = p match
      case FPat.PWild(at) => b.num(0); b.pos(at)
      case FPat.PVar(n, at) => b.num(1); b.pos(at); b.name(n)
      case FPat.PLit(e) => b.num(2); b.pos(e.pos); b.expr(e)
      case FPat.PCon(c, at, args) =>
        b.num(3); b.pos(at); b.name(c)
        b.list(args) {
          case FPArg.APat(q) => b.num(0); pat(b, q)
          case FPArg.AField(f, q, sub) => b.num(1); b.name(f); b.pos(q); b.option(sub)(pat(b, _))
        }
      case FPat.PList(front, rest, back, at) =>
        b.num(4); b.pos(at)
        b.list(front)(pat(b, _))
        b.option(rest)((n, q) => { b.name(n); b.pos(q) })
        b.list(back)(pat(b, _))

  private def exact(q: Num): String = if Num.isInt(q) then Num.num(q).toString else s"${Num.num(q)}/${Num.den(q)}"
  private def bits(f: Double): String = java.lang.Long.toHexString(java.lang.Double.doubleToRawLongBits(f))

  // ---- the result ----
  /** writes what the checker found beyond the slots `before` (those of the prelude) */
  private final class ResultWriter(c: Checker, before: Set[String]):
    private val sb = new StringBuilder

    private def line(fields: String*): Unit = sb.append(fields.mkString("\t")).append('\n')

    def text(result: Option[Checker#Result]): String =
      line(s"rana-check-result $Format")
      if result.isEmpty then c.globals.toList.sortBy(_._1).foreach(entry(_, _)) else namespace(c.root)
      groups(c.root).foreach(g => g.insts.filter(i => !before(i.islot)).foreach(i => line(("impl" :: g.gname :: i.islot :: scheme(i.ischeme))*)))
      c.codes.foreach((slot, code) => if !before(slot) then line("code", slot, new CoreText().text(code)))
      result.foreach { r =>
        r.entry.foreach((slot, _) => line("entry", slot))
        r.inspectSlot.foreach(line("inspect", _))
        if r.server then line("server")
        c.tests.foreach((name, slot) => line("test", name, slot))
        c.report.foreach((name, text) => line("report", name, text))
        warnings()
      }
      sb.toString

    def error(e: Diag.Error): String =
      line(s"rana-check-result $Format")
      line(List("error", e.code, e.kind.text, escaped(e.msg)) ++ place(e.pos)*)
      e.related.foreach((p, msg) => line(List("note", escaped(msg)) ++ place(Some(p))*))
      warnings()
      sb.toString

    private def warnings(): Unit = c.warnings.foreach(w => line(List("warning", w.code, escaped(w.msg)) ++ place(Some(w.pos))*))
    private def place(p: Option[Pos]): List[String] = p.toList.flatMap(p => List(p.src.name, p.off.toString))
    private def escaped(s: String): String = s.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n")

    private def namespace(ns: Ns): Unit =
      ns.ndefs.toList.sortBy(_._1).foreach((n, e) => entry(c.fullName(ns.npath, n), e))
      ns.nchildren.values.foreach(namespace)

    private def entry(name: String, e: Entry): Unit = e match
      case Entry.EDef(g) => line(("def" :: name :: g.slot :: scheme(g.gsch))*)
      case Entry.EGroup(g) => line(("group" :: name :: scheme(g.gscheme))*)
      case _ => line("undecided", name)

    private def groups(ns: Ns): List[Group] =
      val own = ns.ndefs.toList.sortBy(_._1).collect { case (_, Entry.EGroup(g)) => g }
      val prelude = if ns eq c.root then c.globals.toList.sortBy(_._1).collect { case (_, Entry.EGroup(g)) => g } else Nil
      prelude ++ own ++ ns.nchildren.values.flatMap(groups)

    private def scheme(s: Scheme): List[String] =
      val t = new TypeText
      t.text(s.sty) :: s.cons.map((g, ct) => g.gname + ": " + t.text(ct))

  /** a type as text; the variables are numbered across all types given to one TypeText */
  private final class TypeText:
    private val vars = new IdentityHashMap[Ty, Integer]()
    /** a type with more nodes than this is written as a graph (`0=...;1=...;`), where equal parts are written once */
    private val limit = 1000L

    def text(t: Ty): String = if size(t) <= limit then tree(t) else graph(t)

    private def parts(t: Ty): (String, List[Ty]) = t match
      case v: TVar =>
        if !vars.containsKey(v) then vars.put(v, vars.size)
        ((if v.level == Types.generic then "'" else "?") + vars.get(v), Nil)
      case r: TRigid => ("!" + r.rname, Nil)
      case TCon(d, args) => (d.dname, args)
      case TFun(a, b) => ("->", List(a, b))
      case TApp(f, x) => ("@", List(f, x))
      case TExt(l, r) => ("row", List(l, r))
      case p: TParam => ("%" + (p.i + 1), Nil)
      case _ => ("{}", Nil)

    private def tree(t0: Ty): String = parts(prune(t0)) match
      case (head, Nil) => head
      case (head, args) => "(" + head + args.map(a => " " + tree(a)).mkString + ")"

    private def size(t0: Ty): Long =
      val memo = new IdentityHashMap[Ty, java.lang.Long]()
      def go(t1: Ty): Long =
        val t = prune(t1)
        val old = memo.get(t)
        if old != null then old
        else
          val args = t match
            case _: TVar => Nil
            case t => parts(t)._2
          val n = args.foldLeft(1L)((acc, a) => math.min(acc + go(a), limit + 1))
          memo.put(t, n)
          n
      go(t0)

    private def graph(t0: Ty): String =
      val seen = new IdentityHashMap[Ty, Integer]()
      val ids = mutable.HashMap[String, Int]()
      val out = new StringBuilder
      def go(t1: Ty): Int =
        val t = prune(t1)
        val old = seen.get(t)
        if old != null then old
        else
          val (head, args) = parts(t)
          val key = (head :: args.map(a => go(a).toString)).mkString(" ")
          val i = ids.getOrElseUpdate(key, { out.append(ids.size).append('=').append(key).append(';'); ids.size })
          seen.put(t, i)
          i
      go(t0)
      out.toString

  /** core code as text; the local variables are numbered */
  private final class CoreText:
    private val locals = mutable.HashMap[Int, Int]()
    private val sb = new StringBuilder

    def text(c: Core): String = { go(c); sb.toString }

    private def local(id: Int): Unit = sb.append('x').append(locals.getOrElseUpdate(id, locals.size))

    private var source = ""
    private def at(p: Pos): Unit =
      sb.append('@')
      if p.src.name != source then { source = p.src.name; sb.append(source).append(':') }
      sb.append(p.off)

    private def quote(s: String): Unit =
      sb.append('"')
      s.foreach {
        case '"' => sb.append("\\\"")
        case '\\' => sb.append("\\\\")
        case '\n' => sb.append("\\n")
        case '\t' => sb.append("\\t")
        case '\r' => sb.append("\\r")
        case c => sb.append(c)
      }
      sb.append('"')

    private def named(head: String, s: String): Unit = { sb.append('(').append(head).append(' '); quote(s); sb.append(')') }
    private def all(cs: List[Core]): Unit = cs.foreach { c => sb.append(' '); go(c) }

    private def go(c: Core): Unit = c match
      case null => sb.append("none")
      case Core.Hole(h) => go(h.target)
      case Core.Local(id, p) => local(id); at(p)
      case Core.Global(k, p) => named("global", k); at(p)
      case Core.Prim(n, p) => named("prim", n); at(p)
      case Core.Lit(v) => v match
        case q: Num => sb.append("(num ").append(exact(q)).append(')')
        case f: FloatV => sb.append("(float ").append(bits(f.v)).append(')')
        case t: Text => named("text", t.s)
        case _ => sys.error("a literal of another class")
      case Core.Con(k, p) => named("con", k.name); at(p)
      case Core.Lam(ps, b) =>
        sb.append("(fn (")
        ps.foreach { p => sb.append(' '); local(p) }
        sb.append(" ) ")
        go(b)
        sb.append(')')
      case Core.App(f, args, p) => sb.append("(app "); go(f); all(args); sb.append(')'); at(p)
      case Core.Let(binds, b) =>
        sb.append("(let (")
        binds.foreach { (id, rhs) => sb.append(" ("); local(id); sb.append(' '); go(rhs); sb.append(')') }
        sb.append(" ) ")
        go(b)
        sb.append(')')
      case Core.Match(v, arms, p) => sb.append("(match "); go(v); all(arms); sb.append(')'); at(p)
      case Core.Handle(comp, ops, pure, p) =>
        sb.append("(handle ")
        go(comp)
        (ops ++ pure.map((k, w) => ("pure", k, w))).foreach { (key, k, wrap) =>
          sb.append(" (")
          quote(key)
          sb.append(if wrap then " wrap " else " ")
          go(k)
          sb.append(')')
        }
        sb.append(')')
        at(p)
      case Core.Perform(key, n) => sb.append("(perform "); quote(key); sb.append(' ').append(n).append(')')
      case Core.Case(_, _, _) => sys.error("the checker makes no Case")
