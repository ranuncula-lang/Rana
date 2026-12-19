package rana

import rana.core.Program
import rana.check.Checker
import rana.eval.*
import rana.front.Desugar
import rana.ir.Compile
import rana.platform.Platform
import rana.syntax.*
import scala.collection.mutable

/** The stages: lexing and parsing (syntax), desugaring (front), name resolution (core; the type checker will take its
  * place), intermediate code (ir), evaluation (eval). Shared by the JVM command line and the browser build. */
object Driver:
  val version = "0.11.0"
  val versionLabel = "0.2.0-proto (Ranuncula 0.11, Scala)"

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
        val ok = e.list.isEmpty && (parts.length == 2 || parts.length == 3) && parts.forall(x => x.nonEmpty && x.forall(_.isDigit))
        if !ok then err(e.vpos, "E0610", "`spec` is a version such as `0.11` or `0.11.1`")
    }
    p.entries.filter(_.key == "spec").flatMap { e =>
      val v = e.value.split('.').map(_.toInt)
      val r = version.split('.').map(_.toInt)
      val differs = if r(0) >= 1 then v(0) != r(0) else v(0) != r(0) || v(1) != r(1)
      if differs then List(Diag.Warn(e.vpos, "W0010", s"the project spec ${e.value} differs from the version ${r(0)}.${r(1)} of the running Rana")) else Nil
    }

  private lazy val preludeItems: List[Item] =
    val src = new Source("<prelude>", PreludeSource.text)
    val toks = Lexer.tokenize(src, internal = true)
    val tn = new TypeNames
    tn.collect(toks)
    Parser.parseSource(toks, tn, internal = true)

  /** what a run does: run the entry, report the types (`rana check`), or run the tests (`rana test`) */
  enum Mode:
    case Run, Check, Test

  /** report: names and types for `rana check`; tests: names and slots of the definitions of type Test */
  final case class Loaded(program: Program, warnings: List[Diag.Warn], report: List[(String, String)] = Nil,
                          tests: List[(String, String)] = Nil)

  /** the errors that a right side read as a type annotation by mistake can cause (S4) */
  private val s4Codes = Set("E0296", "E0451", "E0407", "E0262", "E0408", "E0409")

  /** Load a program from sources (file name, text). baseDir is the folder the paths of `libs` start from. */
  /** a test hook: sources may use internal names (`#Io.fetch` and the like), which programs cannot write */
  var internalNames: Boolean = false

  def load(sources: List[(String, String)], baseDir: String = ".", mode: Mode = Mode.Run): Loaded =
    try loadOnce(sources, baseDir, mode)
    catch
      case e: Diag.Error if s4Codes(e.code) && e.pos.isDefined =>
        val hint = try s4Hint(sources, baseDir, e.code, e.pos.get) catch case scala.util.control.NonFatal(_) => None
        hint match
          case Some(h) =>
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

  private def loadOnce(sources: List[(String, String)], baseDir: String, mode: Mode): Loaded =
    Extern.reset()
    Extern.baseDir = baseDir
    val warns = mutable.ListBuffer[Diag.Warn]()
    val toks = sources.map((n, t) => Lexer.tokenize(new Source(n, t), internal = internalNames))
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
      val srcs = Platform.rnclFiles(dir).map { f =>
        val bytes = try Platform.readBytes(f) catch case e: java.io.IOException => err(pos, "E0803", s"cannot read the file: ${e.getMessage}")
        (f, decode(f, bytes))
      }
      (path, srcs.map((n, t) => Lexer.tokenize(new Source(n, t))))
    }
    libSources.foreach(_._2.foreach(types.collect))
    if libSources.nonEmpty then parsed = parseAll()
    val libNss = libSources.flatMap { (path, ts) =>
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
    val ds = new Desugar
    val prel = ds.lowerPrelude(preludeItems)
    ds.warnings.clear()
    val xns = ds.lowerProgram(all)
    val (prog, checker, cws) =
      try Checker.check(ds, prel, xns, entry, needMain = mode == Mode.Run)
      catch case e: Diag.Error =>
        e.warnings = (warns ++ ds.warnings).toList ++ e.warnings
        throw e
    Loaded(prog, (warns ++ ds.warnings ++ cws).toList, checker.report.toList, checker.tests.toList)

  enum Status:
    case Finished(code: Int)
    case Waiting(p: Pending)

  /** One run of a program. The machine may stop at an operation that finishes later (browser); then `status` is
    * Waiting, and the host calls `resume` or `fail` when it finishes. */
  final class Session(prog: Program, output: Output):
    val runtime = new Runtime(prog.preludeCtors, output)
    val machine = new Machine(runtime)
    private val globals =
      val externs = prog.externs.map((k, x) => k -> new PrimDef(k, 0, 0, (_, _) => Extern.externValue(runtime, x)))
      new Compile(prog, Prims.table(runtime) ++ externs).run()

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

    /** run the tests in written order: the lines `ok   name` / `FAIL name: reason` and the summary; whether all
      * passed, and whether a runtime failure happened */
    def runTests(tests: List[(String, String)]): (String, Boolean, Boolean) =
      var runtimeFailed = false
      val lines = tests.map { (name, slot) =>
        try
          machine.force(globals(slot)) match
            case k: Con if k.info.tag == 0 => (true, s"ok   $name")
            case k: Con if k.fields.length == 1 =>
              machine.force(k.fields(0)) match
                case t: Text => (false, s"FAIL $name: ${Diag.safe(t.s, keepTab = false)}")
                case _ => (false, s"FAIL $name")
            case _ => (false, s"FAIL $name")
        catch
          case e: Diag.Runtime => runtimeFailed = true; (false, s"FAIL $name: ${e.render}")
          case _: StackOverflowError => runtimeFailed = true; (false, s"FAIL $name: runtime error [R0001]: out of memory")
      }
      val passed = lines.count(_._1)
      ((lines.map(_._2) :+ s";; tests: ${lines.length}, passed: $passed").mkString("\n"), passed == lines.length, runtimeFailed)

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
          output.err("runtime error [R0998]: the host stack overflowed (a built-in recursed too deeply)\n")
          Status.Finished(3)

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
