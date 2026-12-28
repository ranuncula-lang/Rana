package rana

import rana.core.{Core, GlobalDef, Program}
import rana.check.{Checker, Snapshot}
import rana.eval.*
import rana.front.Desugar
import rana.ir.Compile
import rana.platform.Platform
import rana.syntax.*
import scala.collection.mutable

/** The stages: lexing and parsing (syntax), desugaring (front), name resolution (core; the type checker will take its
  * place), intermediate code (ir), evaluation (eval). Shared by the JVM command line and the browser build. */
object Driver:
  val version = "0.16.2"
  /** Major.Patch.Fix of the version, without a pre-release part such as `-rc.1` */
  val versionCore: String = version.takeWhile(_ != '-')
  /** Major.Patch of the running Rana; the `spec` item of `project { }` is compared with it */
  val versionMP: String = versionCore.split('.').take(2).mkString(".")
  /** the label of the language version, for display (rana --version, the REPL, the browser build) */
  val languageLabel: String = s"Ranuncula $versionMP Beta"

  val nestingLimitMsg =
    "implementation limit: the expression is nested too deeply to check (split deeply nested parentheses, long `|>` chains or `do` blocks, or `case` with many arms)"
  val recursionLimitMsg = "the call stack overflowed (recursion is too deep)"

  /** S6, N118: a positive decimal integer, optionally with one of the units K, M and G (uppercase only), or `none`
    * (no limit, 0). Anything else, values that do not fit and values below `minBytes` are None */
  def parseSize(s: String, minBytes: Long = 1024L): Option[Long] =
    if s == "none" then Some(0L)
    else if s.isEmpty then None
    else
      val (mult, digits) = s.last match
        case 'K' => (1024L, s.dropRight(1))
        case 'M' => (1024L * 1024, s.dropRight(1))
        case 'G' => (1024L * 1024 * 1024, s.dropRight(1))
        case _ => (1L, s)
      if digits.isEmpty || !digits.forall(c => c >= '0' && c <= '9') then None
      else
        val limit = ((1L << 62) - 1) / mult  // OCaml max_int on 64-bit systems, so the same values are accepted
        var v = 0L
        var ok = true
        for c <- digits if ok do
          val d = c - '0'
          if v > (limit - d) / 10 then ok = false else v = v * 10 + d
        if ok && v * mult >= minBytes then Some(v * mult) else None

  def maxMemoryMsg(what: String, v: String): String =
    s"invalid value for $what: $v (write a whole number of at least 1K with the unit K, M or G, such as 512M, or `none` for no limit)"

  /** the default memory limit: half of the physical memory, at most three quarters of the heap's limit on the JVM
    * (0, no limit, where it is not known) */
  def defaultMaxMemory(): Long = Platform.defaultMaxMemory()

  /** a syntax check of one source (the types of this source decide how right sides are read) */
  def parseCheck(name: String, text: String): Unit =
    val toks = Lexer.tokenize(new Source(name, text))
    val types = new TypeNames
    types.collect(toks)
    Parser.parseSource(toks, types)

  private def err(p: Pos, code: String, msg: String): Nothing = Diag.syntax(p, code, msg)
  private def err0(code: String, msg: String): Nothing = throw new Diag.Error(Diag.Kind.Syntax, code, msg, None)

  /** a file's bytes as text; invalid UTF-8 is the error E0104 at its place */
  def decode(name: String, bytes: Array[Byte]): String =
    Cp.decodeUtf8(bytes) match
      case Right(s) => s
      case Left(i) =>
        val before = Cp.decodeUtf8(bytes.take(i)).getOrElse("")
        val src = new Source(name, before + " ")
        err(Pos(src, src.cps.length - 1), "E0104", f"the source is not valid UTF-8 (byte 0x${bytes(i) & 0xff}%02X)")

  /** W0017: sources with the extension of 0.14 and before (.rncl) in a folder are not read */
  def oldExtensionMsg(dir: String, files: List[String]): String =
    val names = files.map(f => s"`${f.split('/').last}`").mkString(", ")
    s"$names in the folder `$dir` ${if files.length == 1 then "is" else "are"} not read: sources end with `.rana` since Rana 0.15 (rename ${if files.length == 1 then "it" else "them"}, such as with `git mv ${files.head.split('/').last} ${files.head.split('/').last.stripSuffix(".rncl")}.rana`)"

  def decodeLossy(bytes: Array[Byte]): String = rana.text.TextFns.decodeLossy(bytes)

  private final case class Project(entries: List[ProjEntry], pos: Pos)

  private def checkProject(p: Project): List[Diag.Warn] =
    val seen = mutable.HashSet[String]()
    p.entries.foreach { e =>
      if e.key != "entry" && e.key != "spec" && e.key != "libs" then
        err(e.kpos, "E0614", s"unknown item `${e.key}` in `project { }` (the items are `entry`, `spec` and `libs`)")
      if seen(e.key) then err(e.kpos, "E0608", s"`${e.key}` is written twice in `project { }`")
      seen += e.key
      val upper = e.value.nonEmpty && e.value(0) >= 'A' && e.value(0) <= 'Z'
      if e.key == "entry" && !(upper && e.value.contains('.') && e.list.isEmpty) then
        err(e.vpos, "E0609", "`entry` is the full name of a definition, such as `Main.main`")
      if e.key == "libs" && e.list.isEmpty then err(e.vpos, "E0617", "`libs` is a list of folders, such as `libs: [\"../geo-lib\"]`")
      if e.key == "spec" then
        val parts = e.value.split("\\.", -1).toList
        val ok = e.list.isEmpty && (parts.length == 2 || parts.length == 3) && parts.forall(x => x.nonEmpty && x.forall(c => c >= '0' && c <= '9'))
        if !ok then err(e.vpos, "E0610", "`spec` is a version such as `0.16` or `0.16.1`")
    }
    p.entries.filter(_.key == "spec").flatMap { e =>
      val v = e.value.split('.').map(_.toInt)
      val r = versionCore.split('.').map(_.toInt)
      val differs = if r(0) >= 1 then v(0) != r(0) else v(0) != r(0) || v(1) != r(1)
      if differs then List(Diag.Warn(e.vpos, "W0010", s"the project spec ${e.value} differs from the version ${r(0)}.${r(1)} of the running Rana")) else Nil
    }

  /** RANA_PHASES: the time of each phase of loading, on standard error (to measure startup) */
  var phases: Boolean = false
  private var phaseT0 = 0L
  def phase(name: String): Unit =
    if phases then
      val t = System.nanoTime()
      if phaseT0 != 0 then Platform.stderr(f"rana: phase $name%-16s ${(t - phaseT0) / 1e6}%7.1f ms\n")
      phaseT0 = t

  lazy val preludeSource: Source = new Source("<prelude>", PreludeSource.text)

  /** whether the checked prelude is read from the snapshot made at build time (RANA_NO_SNAPSHOT=1 checks it at
    * every start, to compare) */
  var useSnapshot: Boolean = true
  private lazy val snapshotBytes: Option[Array[Byte]] = Platform.preludeSnapshot()

  /** a desugarer and a checker that have done the prelude, and the prelude's simplified code: from the snapshot,
    * or None (no snapshot, or one made from another prelude) */
  private def fromSnapshot(): Option[(Desugar, Checker, List[(String, Core)])] =
    if !useSnapshot then None
    else snapshotBytes.flatMap(b => Snapshot.read(b, PreludeSource.text, () => preludeSource))

  /** the bytes of a snapshot of the checked prelude (rana.GenPrelude, at build time) */
  def makeSnapshot(): Array[Byte] =
    val ds = new Desugar
    val prel = ds.lowerPrelude(preludeItems)
    ds.warnings.clear()
    val c = new Checker(ds)
    c.checkPrelude(prel)
    // every implementation of the prelude is finished: its code is in `codes`
    c.globals.values.foreach {
      case rana.check.Entry.EGroup(g) => g.insts.foreach(i =>
        if i.state != rana.check.IState.Done || c.codes.get(i.islot).forall(_ == null) then
          Diag.internal(s"the prelude implementation ${i.islot} is not finished"))
      case _ =>
    }
    val prog = Program(c.codes.toVector.map((k, b) => k -> GlobalDef.Value(b, Pos.none)), None, c.preludeCtors.toMap)
    val opt = new rana.ir.Opt(prog)
    val optimized = c.codes.keys.toList.map(k => k -> opt.optimize(k))
    // ids made by the simplifier stay below those the checker makes after the snapshot
    c.idCounter = math.max(c.idCounter, opt.lastId + 1)
    Snapshot.write(PreludeSource.text, preludeSource, ds, c, optimized)

  private lazy val preludeItems: List[Item] =
    val src = preludeSource
    val toks = Lexer.tokenize(src, internal = true)
    val tn = new TypeNames
    tn.collect(toks)
    Parser.parseSource(toks, tn, internal = true)

  /** what a run does: run the entry, report the types (`rana check`), or run the tests (`rana test`) */
  enum Mode:
    /** Serve: the entry must be the handler of a server (rana serve, rana bundle --target workers) */
    case Run, Check, Test, Serve

  /** report: names and types for `rana check`; tests: names and slots of the definitions of type Test */
  final case class Loaded(program: Program, warnings: List[Diag.Warn], report: List[(String, String)] = Nil,
                          tests: List[(String, String)] = Nil, preludeType: String => Option[String] = _ => None,
                          libFiles: List[String] = Nil)

  /** the errors that a right side read as a type annotation by mistake can cause (S4) */
  private val s4Codes = Set("E0296", "E0451", "E0407", "E0262", "E0408", "E0409")

  /** Load a program from sources (file name, text). baseDir is the folder the paths of `libs` start from. */
  /** a test hook: sources may use internal names (`#Io.fetch` and the like), which programs cannot write */
  var internalNames: Boolean = false

  /** whether core code is simplified before it is compiled (RANA_NO_OPT=1 turns it off, to compare) */
  var optimize: Boolean = true

  /** whether the last error of load got the hint of S4 as a note */
  var s4Hinted = false

  def load(sources: List[(String, String)], baseDir: String = ".", mode: Mode = Mode.Run): Loaded =
    s4Hinted = false
    try
      // an expression nested too deeply exhausts the host stack in the parser, desugaring or the checker: an
      // implementation limit (E0601), as in the OCaml rana
      try loadOnce(sources, baseDir, mode)
      catch case _: StackOverflowError => throw new Diag.Error(Diag.Kind.Syntax, "E0601", nestingLimitMsg, None)
    catch
      case e: Diag.Error if s4Codes(e.code) && e.pos.isDefined =>
        val hint = try s4Hint(sources, baseDir, e.code, e.pos.get) catch case scala.util.control.NonFatal(_) => None
        hint match
          case Some(h) =>
            s4Hinted = true
            val e2 = new Diag.Error(e.kind, e.code, e.msg, e.pos, e.related :+ h)
            e2.warnings = e.warnings
            throw e2
          case None => throw e

  /** S4: if the binding `name: Type ...` at or before p checks with its right side in parentheses, a note saying so */
  private def s4Hint(sources: List[(String, String)], baseDir: String, code: String, p: Pos): Option[(Pos, String)] =
    sources.find(_._1 == p.src.name).flatMap { (_, text) =>
      val src = new Source(p.src.name, text)
      val toks = Lexer.tokenize(src).toArray
      val n = toks.length
      def tok(i: Int): Tok = if i < n then toks(i).tok else Tok.Eof
      def itemStart(i: Int) = i == 0 || (tok(i - 1) match { case Tok.Comma | Tok.Sym("{") => true; case _ => false })
      def lowerStart(v: String) = v.nonEmpty && (Character.isLowerCase(v.codePointAt(0)) || v(0) == '_')
      def upperName(v: String) = v.nonEmpty && Character.isUpperCase(v.codePointAt(0)) && !v.contains('.')
      var best = -1
      var i = 0
      while i < n && toks(i).pos.off <= p.off do
        (tok(i), tok(i + 1), tok(i + 2)) match
          case (Tok.Name(v), Tok.Sym(":"), Tok.Name(h)) if itemStart(i) && lowerStart(v) && upperName(h) => best = i
          case _ =>
        i += 1
      if best < 0 then None
      else
        val opens = Set("(", "[", "{", "%{", "#record(", "#copy(", "#re(")
        def stop(j: Int, depth: Int): Int =
          if j >= n then -1
          else tok(j) match
            case Tok.Sym(o) if opens(o) => stop(j + 1, depth + 1)
            case Tok.Sym(")" | "]" | "}") => if depth == 0 then -1 else stop(j + 1, depth - 1)
            case Tok.Kw("where") if depth == 0 => -1
            case Tok.Comma | Tok.Kw("deprecated") if depth == 0 => j
            case Tok.Eof => -1
            case _ => stop(j + 1, depth)
        val j = stop(best + 2, 0)
        if j < 0 then None
        else
          val a = toks(best + 2).pos.off
          val z = toks(j).pos.off
          if p.off > z then None
          else
            def cps(from: Int, to: Int) = new String(src.cps, from, to - from)
            val rhs0 = cps(a, z)
            val fixed = cps(0, a) + "(" + rhs0 + ")" + cps(z, src.cps.length)
            val ok = try { loadOnce(sources.map((nm, t) => if nm == p.src.name then (nm, fixed) else (nm, t)), baseDir, Mode.Check); true }
              catch case scala.util.control.NonFatal(_) => false
            if !ok then None
            else
              val name = tok(best) match { case Tok.Name(v) => v; case _ => "" }
              val r1 = rhs0.map(c => if c == ' ' || c == '\t' || c == '\n' || c == '\r' then ' ' else c).split(' ').filter(_.nonEmpty).mkString(" ")
              val rhs = if Cp.array(r1).length > 40 then new String(Cp.array(r1), 0, 37) + "..." else r1
              Some((toks(best).pos, s"`$name: $rhs` is read as a type annotation, because its right side starts with a type name; if it is meant as a value, wrap the right side in parentheses: `$name: ($rhs)`"))
    }

  /** a hook for rana lsp: the text of a library file that is open in the editor */
  var readLibFile: String => Option[String] = _ => None

  /** the files of the folders of `libs` read by the last load (also after an error) */
  var lastLibFiles: List[String] = Nil

  private def loadOnce(sources: List[(String, String)], baseDir: String, mode: Mode): Loaded =
    phase("before load")
    lastLibFiles = Nil
    Extern.reset()
    Extern.baseDir = baseDir
    val warns = mutable.ListBuffer[Diag.Warn]()
    val toks = sources.map((n, t) => Lexer.tokenize(new Source(n, t), internal = internalNames))
    phase("lex program")
    val types = new TypeNames
    toks.foreach(types.collect)
    def parseAll() = toks.map(Parser.parseSource(_, types))
    var parsed = parseAll()
    // the folders of `libs`: their files are read, and their type names known, before the program is parsed again
    val libs = parsed.flatten.collect { case Item.IProject(es, _) => es.filter(_.key == "libs").flatMap(_.list.getOrElse(Nil)) }.flatten
    val seenLib = mutable.HashSet[String]()
    val libSources = libs.map { (path, pos) =>
      val dir = Platform.join(baseDir, path)
      if !Platform.isDir(dir) then
        err(pos, "E0618", s"the library folder `$path` does not exist (paths in `libs` start from the folder of the file with `project { }`)")
      val key = Platform.realPath(dir)
      if seenLib(key) then err(pos, "E0619", s"the library folder `$path` is written twice in `libs`")
      seenLib += key
      val old = Platform.oldSourceFiles(dir)
      if old.nonEmpty then warns += Diag.Warn(pos, "W0017", oldExtensionMsg(path, old))
      val srcs = Platform.sourceFiles(dir).map { f =>
        readLibFile(f) match
          case Some(t) => (f, t)
          case None =>
            val bytes = try Platform.readBytes(f) catch case e: java.io.IOException => err(pos, "E0803", s"cannot read the file: ${e.getMessage}")
            (f, decode(f, bytes))
      }
      (path, srcs.map((n, t) => Lexer.tokenize(new Source(n, t))), srcs.map(_._1))
    }
    lastLibFiles = libSources.flatMap(_._3)
    libSources.foreach(_._2.foreach(types.collect))
    if libSources.nonEmpty then parsed = parseAll()
    val libNss = libSources.flatMap { (path, ts, _) =>
      ts.flatMap(t => Parser.parseSource(t, types).map {
        case Item.INs(name, p, items) => (name, p, items, path)
        case Item.INsAlias(name, p, target, _) =>
          err(p, "E0623", s"the alias `$name: $target,` directly in a file of the library `$path` would be a binding of `Main`; write it inside a namespace of the library, such as `Lib: { $name: $target, },`")
        case it =>
          err(it.pos, "E0620", s"a file of the library `$path` can only have namespace bindings `Name: { },` directly inside it (no `project { }` and no bindings of `Main`)")
      })
    }
    val projects = mutable.ListBuffer[Project]()
    val nss = mutable.ListBuffer[(String, Pos, List[Item])]()
    var looseFile: Option[(String, Pos)] = None
    var looseMain: Option[(String, List[Item], Pos)] = None
    sources.zip(parsed).foreach { case ((fname, _), items) =>
      val loose = mutable.ListBuffer[Item]()
      items.foreach {
        case Item.IProject(es, pp) => projects += Project(es, pp)
        case Item.INs(name, p, its) => nss += ((name, p, its))
        case it => loose += it
      }
      if loose.nonEmpty then
        val p = loose.head.pos
        looseFile match
          case Some((other, op)) =>
            throw new Diag.Error(Diag.Kind.Syntax, "E0615",
              s"bindings outside a namespace are written in two files, `$other` and `$fname` (only one file of a program can have them; wrap the bindings of the other file in `Name: { },`)",
              Some(p), List((op, "the bindings outside a namespace of the other file begin here")))
          case None => looseFile = Some((fname, p))
        nss += (("Main", p.copy(off = 0), loose.toList))
        looseMain = Some((fname, loose.toList, p))
    }
    // a namespace of a library is at the top level; one bound twice is an error
    val libSeen = mutable.HashMap[String, Option[String]]()
    nss.foreach(n => libSeen(n._1) = None)
    libNss.foreach { (n, p, _, path) =>
      libSeen.get(n) match
        case Some(None) => err(p, "E0621", s"the namespace `$n` of the library `$path` is also bound by the program")
        case Some(Some(other)) if other != path => err(p, "E0622", s"the namespace `$n` is bound by two libraries, `$other` and `$path`")
        case _ => libSeen(n) = Some(path)
    }
    val all = nss.toList ++ libNss.map((n, p, items, _) => (n, p, items))
    looseMain.foreach { (lf, looseItems, lp) =>
      all.find((n, _, items) => n == "Main" && (items ne looseItems)).foreach { (_, p, _) =>
        throw new Diag.Error(Diag.Kind.Syntax, "E0616",
          s"`Main: { }` binds the namespace `Main`, which already holds the bindings outside a namespace in `$lf` (move those bindings into `Main: { }`, or use another name)",
          Some(p), List((lp, "the bindings outside a namespace begin here")))
      }
    }
    val seenNs = mutable.HashMap[String, Pos]()
    all.foreach { (n, p, _) =>
      seenNs.get(n) match
        case Some(q) if q.src eq p.src => err(p, "E0613", s"the namespace `$n` is written twice in this file (bindings outside a namespace are the namespace `Main`)")
        case Some(_) => err(p, "E0611", s"the namespace `$n` is written in two files (write each namespace `Name: { }` in one file)")
        case None => seenNs(n) = p
    }
    val project = projects.toList match
      case Nil => None
      case List(p) => Some(p)
      case _ :: b :: _ => err(b.pos, "E0602", "there are two `project { }`s (a program has at most one)")
    project.foreach(p => warns ++= checkProject(p))
    val entry = project.flatMap(_.entries.find(_.key == "entry")).map(e => (e.value, e.vpos))
    phase("parse program")
    val snap = fromSnapshot()
    phase("read snapshot")
    val ds = snap.fold(new Desugar)(_._1)
    val prel =
      if snap.isDefined then Nil
      else
        val pi = preludeItems
        phase("parse prelude")
        val p = ds.lowerPrelude(pi)
        ds.warnings.clear()
        phase("desugar prelude")
        p
    val xns = ds.lowerProgram(all)
    phase("desugar program")
    val (prog0, checker, cws) =
      try snap match
        case Some((_, c, _)) => Checker.checkAfterPrelude(c, xns, entry, needMain = mode == Mode.Run || mode == Mode.Serve)
        case None => Checker.check(ds, prel, xns, entry, needMain = mode == Mode.Run || mode == Mode.Serve)
      catch case e: Diag.Error =>
        e.warnings = (warns ++ ds.warnings).toList ++ e.warnings
        throw e
    val prog = snap.fold(prog0)(sn => prog0.copy(preOptimized = sn._3.toMap))
    entry.foreach { (name, epos) =>
      def fail(code: String, msg: String) =
        val e = new Diag.Error(Diag.Kind.Type, code, msg, Some(epos))
        e.warnings = (warns ++ ds.warnings ++ cws).toList
        throw e
      if mode == Mode.Run && prog.server then
        fail("E0573", s"the entry `$name` is the handler of a server (`Request -> Eff {..} Response`); start it with `rana serve`, or make a Worker with `rana bundle --target workers`")
      if mode == Mode.Serve && !prog.server then
        fail("E0574", s"the entry `$name` is not the handler of a server; a server's entry has the type `Request -> Eff {..} Response`")
    }
    Loaded(prog, (warns ++ ds.warnings ++ cws).toList, checker.report.toList, checker.tests.toList, checker.preludeType,
      libSources.flatMap(_._3))

  enum Status:
    case Finished(code: Int)
    case Waiting(p: Pending)

  /** One run of a program. The machine may stop at an operation that finishes later (browser); then `status` is
    * Waiting, and the host calls `resume` or `fail` when it finishes. */
  /** `optimized`: the code of `prog` is already simplified (a server's instances, a bundle) */
  final class Session(prog: Program, output: Output, optimized: Boolean = false):
    val runtime = new Runtime(prog.preludeCtors, output)
    private val sendAct = HttpHost.sendAction(runtime)
    /** the operations the host does when no `handle` takes them: Http.send (A72) */
    val hostOps: String => Action = k => if k == HttpHost.sendKey then sendAct else null
    /** a machine for one run on this session's code (a server runs each request on its own) */
    def newMachine(): Machine =
      val m = new Machine(runtime)
      m.hostOps = hostOps
      m
    val machine = newMachine()
    private val globals =
      val externs = prog.externs.map((k, x) => k -> new PrimDef(k, 0, 0, (_, _) => Extern.externValue(runtime, x)))
      phase("session")
      val p2 = if optimize && !optimized then rana.ir.Opt.run(prog) else rana.ir.Opt.unoptimized(prog)
      phase("optimize")
      val pt = new Prims.Table(runtime)
      phase("built-ins")
      val g = new Compile(p2, n => externs.get(n).orElse(pt.get(n))).run()
      phase("compile")
      g

    def start(): Status =
      prog.entry match
        case None =>
          output.err("error: no entry (write `project { entry: Main.main, },`)\n")
          Status.Finished(2)
        case Some((key, _)) =>
          guard {
            val t = globals(key)
            prog.inspect match
              case Some(ik) =>
                machine.force(globals(ik)) match
                  case s: Text => output.out(s.s + "\n")
                  case v => output.out(Show.inspect(machine, v) + "\n")
                Status.Finished(0)
              case None => finish(machine.runMain(t))
          }

    def globalThunk(key: String): Thunk = globals(key)

    /** run the tests in written order: name, whether it passed, the reason of a failure, whether a runtime failure
      * happened */
    def testResults(tests: List[(String, String)]): List[(String, Boolean, String, Boolean)] =
      tests.map { (name, slot) =>
        try
          machine.force(globals(slot)) match
            case k: Con if k.info.tag == 0 => (name, true, "", false)
            case k: Con if k.fields.length == 1 =>
              machine.force(k.fields(0)) match
                case t: Text => (name, false, Diag.safe(t.s, keepTab = false), false)
                case _ => (name, false, "", false)
            case _ => (name, false, "", false)
        catch
          case e: Diag.Runtime => (name, false, e.render, true)
          case _: StackOverflowError => (name, false, "runtime error [R0016]: " + recursionLimitMsg, true)
          case _: OutOfMemoryError => (name, false, "runtime error [R0001]: out of memory", true)
      }

    /** run the tests: the lines `ok   name` / `FAIL name: reason` and the summary; whether all passed, and whether a
      * runtime failure happened */
    def runTests(tests: List[(String, String)]): (String, Boolean, Boolean) = formatTests(testResults(tests))

    def formatTests(rs: List[(String, Boolean, String, Boolean)]): (String, Boolean, Boolean) =
      val lines = rs.map { (name, ok, m, _) => if ok then s"ok   $name" else if m.isEmpty then s"FAIL $name" else s"FAIL $name: $m" }
      val passed = rs.count(_._2)
      ((lines :+ s";; tests: ${lines.length}, passed: $passed").mkString("\n"), passed == lines.length, rs.exists(_._4))

    def resume(v: Value): Status = guard(finish(machine.resume(v)))
    def fail(msg: String): Status = guard(machine.resumeFailure(msg))

    private def finish(r: Value): Status =
      if r eq Machine.Suspended then Status.Waiting(machine.pending) else Status.Finished(0)

    private def guard(body: => Status): Status =
      try body
      catch
        case e: Diag.Runtime =>
          output.err(e.render + "\n")
          Status.Finished(3)
        case e: ExitCode => Status.Finished(e.code)
        case _: StackOverflowError =>
          output.err(s"runtime error [R0016]: $recursionLimitMsg\n")
          Status.Finished(3)

  /** the result of runSources: the text to show (the report of `check`, the test lines, or the inspected value of a
    * non-Io entry), whether an Io entry ran (its output went to the output), the warnings */
  final case class RunOut(text: String, ioRan: Boolean, warnings: List[Diag.Warn], testsFailed: Boolean = false,
                          testsRuntimeFailed: Boolean = false)

  /** Load and run sources as the OCaml rana's run_sources does (the REPL, `-e`, the browser functions). Throws
    * Diag.Error (check stage), Diag.Runtime, ExitCode */
  /** the warnings of the last runSources (also when it ended with an exception after loading) */
  var lastWarnings: List[Diag.Warn] = Nil
  /** the test results of the last runSources in Test mode: (name, passed, reason, runtime failure) */
  var lastTestResults: List[(String, Boolean, String, Boolean)] = Nil
  /** the browser build: the memory limit counts from the heap in use when evaluation starts (the heap holds what
    * the check left, which is not collected on request) */
  var memoryFromEvalStart = false
  /** true while evaluating (after loading/checking succeeded), so the browser wrapper distinguishes a runtime
    * RangeError (R0016, exit 3) from a check-stage RangeError (E0601, exit 2) */
  var inEval = false

  def runSources(sources: List[(String, String)], output: Output, baseDir: String = ".", mode: Mode = Mode.Run,
                 args: List[String] = Nil, maxMemory: Long = 0, setup: Runtime => Unit = _ => ()): RunOut =
    lastWarnings = Nil
    lastTestResults = Nil
    inEval = false
    val l = load(sources, baseDir, mode)
    lastWarnings = l.warnings
    def session() =
      val s = Session(l.program, output)
      s.runtime.args = args
      setup(s.runtime)
      val base = if memoryFromEvalStart && maxMemory > 0 then math.max(0L, Platform.heapUsed()) else 0L
      s.runtime.maxMemory = if maxMemory > 0 then maxMemory + base else 0
      s
    mode match
      case Mode.Check => RunOut(l.report.map((n, d) => s"$n: $d").mkString("\n"), false, l.warnings)
      case Mode.Test =>
        inEval = true
        try
          val s = session()
          val rs = s.testResults(l.tests)
          lastTestResults = rs
          val (text, all, rt) = s.formatTests(rs)
          RunOut(text, false, l.warnings, !all, rt)
        finally inEval = false
      case Mode.Run =>
        inEval = true
        try
          val s = session()
          l.program.entry match
            case None => RunOut("", false, l.warnings)
            case Some((key, _)) =>
              try
                l.program.inspect match
                  case Some(ik) =>
                    val text = s.machine.force(s.globalThunk(ik)) match
                      case t: Text => t.s
                      case v => try Show.inspect(s.machine, v) catch case _: StackOverflowError =>
                        Diag.runtimeCode("R0002", "out of memory (the value to display is nested too deeply)")
                    RunOut(text, false, l.warnings)
                  case None =>
                    if s.machine.runMain(s.globalThunk(key)) eq Machine.Suspended then
                      Diag.runtime("a host operation that finishes later was started where the run cannot wait")
                    RunOut("", true, l.warnings)
              catch
                case _: StackOverflowError => Diag.runtimeCode("R0016", recursionLimitMsg)
                case _: OutOfMemoryError => Diag.runtimeCode("R0001", "out of memory")
        finally inEval = false
      case Mode.Serve => Diag.internal("runSources does not serve")

  /** load and start; errors before evaluation give exit code 2 */
  def start(files: List[(String, String)], output: Output, baseDir: String = ".", args: List[String] = Nil): (Option[Session], Status) =
    try
      val l = load(files, baseDir)
      l.warnings.foreach(w => output.err(w.render + "\n"))
      val s = Session(l.program, output)
      s.runtime.args = args
      (Some(s), s.start())
    catch
      case e: Diag.Error =>
        output.err(e.render + "\n")
        (None, Status.Finished(2))
      case _: StackOverflowError =>
        output.err("syntax error [E0601]: implementation limit: the expression is nested too deeply to check\n")
        (None, Status.Finished(2))
