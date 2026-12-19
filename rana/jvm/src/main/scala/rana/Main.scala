package rana

import rana.eval.StdOutput
import rana.platform.Platform

/** Command line of the JVM build: `rana [run|check|test] FILE [ARG...]` (FILE may be a project folder). */
object Main:
  private val usage = "usage: rana [run|check|test] FILE [ARG...]\n       rana --version"

  def main(args: Array[String]): Unit =
    val code = args.toList match
      case List("--version") => println("rana " + Driver.version + " " + Driver.versionLabel); 0
      case ("-h" | "--help") :: _ => println(usage); 0
      case "run" :: file :: rest => run(file, Driver.Mode.Run, rest)
      case "check" :: file :: rest => run(file, Driver.Mode.Check, rest)
      case "test" :: file :: rest => run(file, Driver.Mode.Test, rest)
      case file :: rest if !Set("run", "check", "test")(file) && !file.startsWith("-") => run(file, Driver.Mode.Run, rest)
      case _ =>
        System.err.println(usage)
        2
    Platform.flush()
    System.exit(code)

  /** a file, or a project folder (its direct .rncl files, except those starting with `_`). Exit codes as the OCaml
    * rana: 2 for errors of the check stage, 3 for runtime failures; `test`: 1 if a test failed */
  def run(file: String, mode: Driver.Mode = Driver.Mode.Run, progArgs: List[String] = Nil): Int =
    val (files, base) =
      try
        if Platform.isDir(file) then (Platform.rnclFiles(file).map(f => (f, Platform.readBytes(f))), file)
        else (List((file, Platform.readBytes(file))), Platform.dirOf(file))
      catch case e: java.io.IOException =>
        System.err.println(s"error: cannot read $file: ${e.getMessage}")
        return 2
    val sources =
      try files.map((n, b) => (n, Driver.decode(n, b)))
      catch case e: Diag.Error =>
        System.err.println(e.render)
        return 2
    if mode != Driver.Mode.Run then return checkOrTest(sources, base, mode, progArgs)
    // RANA_REPEAT=n: run n-1 times with output discarded first (to measure after the JIT has warmed up)
    val repeat = Option(System.getenv("RANA_REPEAT")).map(_.toInt).getOrElse(1)
    for _ <- 1 until repeat do
      Driver.start(sources, new rana.eval.Output { def out(s: String) = (); def err(s: String) = () }, base)
    val t0 = System.nanoTime()
    val st = Driver.start(sources, StdOutput, base, progArgs)._2
    if System.getenv("RANA_TIME") != null then
      Platform.flush()
      System.err.println(f"rana: load and run ${(System.nanoTime() - t0) / 1e6}%.1f ms")
    st match
      case Driver.Status.Finished(c) => c
      case Driver.Status.Waiting(_) => rana.Diag.internal("the JVM build does not wait for operations")

  private def checkOrTest(sources: List[(String, String)], base: String, mode: Driver.Mode, progArgs: List[String]): Int =
    try
      val l = Driver.load(sources, base, mode)
      l.warnings.foreach(w => System.err.println(w.render))
      if mode == Driver.Mode.Check then
        l.report.foreach((n, d) => println(s"$n: $d"))
        0
      else
        val s = Driver.Session(l.program, StdOutput)
        s.runtime.args = progArgs
        val (text, allPassed, runtimeFailed) = s.runTests(l.tests)
        Platform.flush()
        println(text)
        if runtimeFailed then 3 else if allPassed then 0 else 1
    catch
      case e: Diag.Error =>
        e.warnings.foreach(w => System.err.println(w.render))
        System.err.println(e.render)
        2
