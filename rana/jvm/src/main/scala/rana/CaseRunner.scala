package rana

import rana.eval.{Output, Show, Text}
import rana.platform.Platform

/** Runs test cases written like Rana's tests/cases (OCaml version): the first `;; expect: ` or `;; error: ` line, or the
  * `;; out: ` lines, give the expected result; `;; warning: ` lines require warnings. A folder is a project folder
  * (its main.rana holds the directives). Usage: CaseRunner DIR [PREFIX] */
object CaseRunner:
  private def isCode(w: String) = w.length == 5 && "EWR".contains(w(0)) && w.substring(1).forall(_.isDigit)

  final class Capture extends Output:
    val buf = new StringBuilder
    def out(s: String): Unit = buf.append(s)
    def err(s: String): Unit = buf.append("[stderr] ").append(s)
    def text: String = if buf.nonEmpty && buf.last == '\n' then buf.substring(0, buf.length - 1) else buf.toString

  /** Right(output) or Left((code, rendered error)), and the warnings (code, rendered). When the program ran Io, the
    * result is what it wrote; Io.exit adds `[exit N]`. */
  def runSources(sources: List[(String, String)], base: String, input: String = "", args: List[String] = Nil,
                 mode: Driver.Mode = Driver.Mode.Run): (Either[(String, String), String], List[(String, String)]) =
    var warns = List.empty[(String, String)]
    val r =
      try
        val l = Driver.load(sources, base, mode)
        warns = l.warnings.map(w => (w.code, w.render))
        val cap = new Capture
        val s = new Driver.Session(l.program, cap)
        val m = s.machine
        var pos = 0
        s.runtime.readLine = () =>
          if pos >= input.length then None
          else
            val e = input.indexOf('\n', pos) match { case -1 => input.length; case k => k + 1 }
            val line = input.substring(pos, e)
            pos = e
            Some(line.getBytes("ISO-8859-1"))
        s.runtime.readAll = () =>
          val rest = input.substring(math.min(pos, input.length))
          pos = input.length
          rest.getBytes("ISO-8859-1")
        s.runtime.args = args
        if mode == Driver.Mode.Check then Right(l.report.map((n, d) => s"$n: $d").mkString("\n"))
        else if mode == Driver.Mode.Test then Right(s.runTests(l.tests)._1)
        else l.program.entry match
          case None => Left(("E0459", "no entry"))
          case Some((key, _)) =>
            try
              l.program.inspect match
                case Some(ik) => m.force(s.globalThunk(ik)) match
                  case t: Text => Right(t.s)
                  case v => Right(Show.inspect(m, v))
                case None => m.runMain(s.globalThunk(key)); Right(cap.text)
            catch
              case e: Diag.Runtime => Left((e.code, e.render))
              case e: rana.eval.ExitCode => Right((if cap.text.isEmpty then "" else cap.text + "\n") + s"[exit ${e.code}]")
              case _: StackOverflowError => Left(("R0016", "the call stack overflowed (recursion is too deep)"))
      catch
        case e: Diag.Error =>
          warns = e.warnings.map(w => (w.code, w.render))
          Left((e.code, e.render))
        case _: StackOverflowError => Left(("E0601", "nested too deeply"))
    (r, warns)

  /** OCaml string escapes (\xff, \n, \\) in `;; stdin-esc:` and `;; args:` lines; the result holds one char per byte */
  private def unescape(s: String): String =
    val b = new StringBuilder
    var i = 0
    while i < s.length do
      if s(i) == '\\' && i + 1 < s.length then
        s(i + 1) match
          case 'x' if i + 3 < s.length => b += Integer.parseInt(s.substring(i + 2, i + 4), 16).toChar; i += 4
          case 'n' => b += '\n'; i += 2
          case 'r' => b += '\r'; i += 2
          case 't' => b += '\t'; i += 2
          case c => b += c; i += 2
      else { b ++= new String(s.substring(i, i + 1).getBytes("UTF-8"), "ISO-8859-1"); i += 1 }
    b.toString
  private def latin1(s: String): String = new String(s.getBytes("UTF-8"), "ISO-8859-1")

  /** The version markers of the tests: {VERSION} is this rana's version (0.16.2) and {LANGUAGE_VERSION} the
    * language version (Major.Minor, 0.12), so that no expected result holds a version */
  def fillVersion(s: String): String =
    s.replace("{VERSION}", Driver.version).replace("{LANGUAGE_VERSION}", Driver.versionMP)

  def runCase(path: String): (Boolean, String) =
    val isDir = Platform.isDir(path)
    val text0 = fillVersion(Driver.decodeLossy(Platform.readBytes(if isDir then Platform.join(path, "main.rana") else path)))
    val sources =
      try
        if isDir then Right(Platform.sourceFiles(path).map(f => (java.nio.file.Paths.get(f).getFileName.toString, fillVersion(Driver.decode(f, Platform.readBytes(f))))))
        else Right(List((java.nio.file.Paths.get(path).getFileName.toString, fillVersion(Driver.decode(path, Platform.readBytes(path))))))
      catch case e: Diag.Error => Left((e.code, e.render))
    val text = text0.dropWhile(_ == '\uFEFF')
    val lines = text.split("\n", -1).toList.map(l => if l.startsWith(";;; ") then l.substring(1) else l)
    val first = lines.find(l => l.startsWith(";; expect: ") || l.startsWith(";; error: ")).getOrElse(lines.headOption.getOrElse(""))
    val outs = lines.filter(_.startsWith(";; out: ")).map(_.substring(8))
    val base = if isDir then path else Platform.dirOf(path)
    val (result, warns) = sources match
      case Left(e) => (Left(e), Nil)
      case Right(srcs) =>
        val stdin = lines.flatMap { l =>
          if l.startsWith(";; stdin: ") then Some(latin1(l.substring(10)))
          else if l.startsWith(";; stdin-esc: ") then Some(unescape(l.substring(14)))
          else None
        }
        val noeol = lines.contains(";; stdin-noeol")
        val input = stdin.mkString("\n") + (if stdin.isEmpty || noeol then "" else "\n")
        val args = lines.filter(_.startsWith(";; args: ")).flatMap(l => unescape(l.substring(9)).split(' ').filter(_.nonEmpty))
          .map(a => Driver.decodeLossy(a.getBytes("ISO-8859-1")))
        val mode =
          if lines.contains(";; mode: test") then Driver.Mode.Test
          else if lines.contains(";; mode: check") then Driver.Mode.Check
          else Driver.Mode.Run
        runSources(srcs, base, input, args, mode)
    def show(r: Either[(String, String), String]) = r match
      case Right(s) => "output " + s
      case Left((_, e)) => "error " + e
    def matches(want: String, ce: (String, String)) = if isCode(want) then want == ce._1 else ce._2.contains(want)
    val wantWarn = lines.filter(_.startsWith(";; warning: ")).map(_.substring(12))
    val missing = wantWarn.filterNot(w => warns.exists(matches(w, _)))
    if lines.contains(";; no-warning") && warns.nonEmpty then (false, "expected no warnings but got: " + warns.map(_._2).mkString(" / "))
    else if missing.nonEmpty then (false, s"warning ${missing.mkString(", ")} was not reported (reported: ${warns.map(_._2).mkString(" / ")})")
    else if outs.nonEmpty then
      val want = outs.mkString("\n")
      (result == Right(want), s"expected\n$want\nactual\n${show(result)}")
    else if first.startsWith(";; expect: ") then
      val want = first.substring(11)
      (result == Right(want), s"expected $want / actual ${show(result)}")
    else if first.startsWith(";; error: ") then
      val want = first.substring(10)
      val notes = lines.filter(_.startsWith(";; note: ")).map(l => ": note: " + l.substring(9))
      (result match
        case Left(e) => matches(want, e) && notes.forall(e._2.contains)
        case Right(_) => false, s"expected error $want / actual ${show(result)}")
    else (false, "no ;; expect: or ;; error: (or ;; out: lines) on the first line")

  def main(args: Array[String]): Unit =
    // RANA_NO_SNAPSHOT=1 / RANA_NO_OPT=1: check the prelude at every load / no simplifier (to compare)
    if System.getenv("RANA_NO_SNAPSHOT") != null then Driver.useSnapshot = false
    if System.getenv("RANA_NO_OPT") != null then Driver.optimize = false
    val dir = args(0)
    val prefix = if args.length > 1 then args(1) else ""
    val files = Option(new java.io.File(dir).list()).map(_.toList).getOrElse(Nil).filter { f =>
      f.endsWith(".rana") || new java.io.File(new java.io.File(dir, f), "main.rana").exists
    }.filter(_.startsWith(prefix)).sorted
    var failed = 0
    files.foreach { f =>
      val (ok, msg) =
        try runCase(Platform.join(dir, f))
        catch case e @ (scala.util.control.NonFatal(_) | _: StackOverflowError) => (false, "crash: " + e)
      if ok then println(s"ok   $f") else { failed += 1; println(s"FAIL $f\n     $msg") }
    }
    println(s"${files.length - failed}/${files.length} passed")
