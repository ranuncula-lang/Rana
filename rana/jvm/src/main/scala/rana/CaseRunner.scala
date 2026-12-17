package rana

import rana.eval.{Io, Output, Show}
import rana.platform.Platform

/** Runs test cases written like Rana's tests/cases (OCaml version): the first `;; expect: ` or `;; error: ` line, or the
  * `;; out: ` lines, give the expected result; `;; warning: ` lines require warnings. A folder is a project folder
  * (its main.rncl holds the directives). Usage: CaseRunner DIR [PREFIX] */
object CaseRunner:
  private def isCode(w: String) = w.length == 5 && "EWR".contains(w(0)) && w.substring(1).forall(_.isDigit)

  final class Capture extends Output:
    val buf = new StringBuilder
    def out(s: String): Unit = buf.append(s)
    def err(s: String): Unit = buf.append("[stderr] ").append(s)
    def text: String = if buf.nonEmpty && buf.last == '\n' then buf.substring(0, buf.length - 1) else buf.toString

  /** Right(output) or Left((code, rendered error)), and the warnings (code, rendered) */
  def runSources(sources: List[(String, String)], base: String): (Either[(String, String), String], List[(String, String)]) =
    var warns = List.empty[(String, String)]
    val r =
      try
        val l = Driver.load(sources, base)
        warns = l.warnings.map(w => (w.code, w.render))
        val cap = new Capture
        val s = new Driver.Session(l.program, cap)
        val m = s.machine
        l.program.entry match
          case None => Left(("E0459", "no entry"))
          case Some((key, _)) =>
            try
              val t = s.globalThunk(key)
              m.force(t) match
                case _: Io => m.runMain(t); Right(cap.text)
                case v => Right(Show.inspect(m, v))
            catch
              case e: Diag.Runtime => Left((e.code, e.render))
              case _: StackOverflowError => Left(("R0998", "host stack overflow"))
      catch
        case e: Diag.Error => Left((e.code, e.render))
        case _: StackOverflowError => Left(("E0601", "nested too deeply"))
    (r, warns)

  def runCase(path: String): (Boolean, String) =
    val isDir = Platform.isDir(path)
    val text0 = Driver.decodeLossy(Platform.readBytes(if isDir then Platform.join(path, "main.rncl") else path))
    val sources =
      try
        if isDir then Right(Platform.rnclFiles(path).map(f => (java.nio.file.Paths.get(f).getFileName.toString, Driver.decode(f, Platform.readBytes(f)))))
        else Right(List((java.nio.file.Paths.get(path).getFileName.toString, Driver.decode(path, Platform.readBytes(path)))))
      catch case e: Diag.Error => Left((e.code, e.render))
    val text = text0.dropWhile(_ == '\uFEFF')
    val lines = text.split("\n", -1).toList.map(l => if l.startsWith(";;; ") then l.substring(1) else l)
    val first = lines.find(l => l.startsWith(";; expect: ") || l.startsWith(";; error: ")).getOrElse(lines.headOption.getOrElse(""))
    val outs = lines.filter(_.startsWith(";; out: ")).map(_.substring(8))
    val base = if isDir then path else Platform.dirOf(path)
    val (result, warns) = sources match
      case Left(e) => (Left(e), Nil)
      case Right(srcs) => runSources(srcs, base)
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
    val dir = args(0)
    val prefix = if args.length > 1 then args(1) else ""
    val files = Option(new java.io.File(dir).list()).map(_.toList).getOrElse(Nil).filter { f =>
      f.endsWith(".rncl") || new java.io.File(new java.io.File(dir, f), "main.rncl").exists
    }.filter(_.startsWith(prefix)).sorted
    var failed = 0
    files.foreach { f =>
      val (ok, msg) =
        try runCase(Platform.join(dir, f))
        catch case e: Throwable => (false, "crash: " + e)
      if ok then println(s"ok   $f") else { failed += 1; println(s"FAIL $f\n     $msg") }
    }
    println(s"${files.length - failed}/${files.length} passed")
