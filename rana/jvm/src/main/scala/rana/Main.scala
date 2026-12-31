package rana

import rana.eval.{ExitCode, StdOutput}
import rana.platform.Platform
import rana.tools.{Doc, Fmt, Repl, ReplSession, TestOnce}

/** The command line of the JVM build (a port of the OCaml rana's bin/rana.ml and bin/tools.ml):
  * `rana [run|check|test] [--max-memory SIZE] [FILE [ARG...] | -e SOURCE [ARG...] | -- ARG...]`, `rana fmt`,
  * `rana repl`, `rana doc`, `rana lsp`, `rana --version`. Exit codes (reference "Io and input/output", D49): 2 for
  * errors of the check stage, 3 for runtime failures, n for `Io.exit n`. */
object Main:
  private val usage =
    "usage: rana [run|check|test] [--max-memory SIZE] [FILE [ARG...] | -e SOURCE [ARG...] | -- ARG...]\n" +
      "       rana fmt [--check] [FILE...]\n" +
      "       rana repl\n" +
      "       rana doc [--prelude] [--with-private] [FILE...]\n" +
      "       rana lsp\n" +
      "       rana serve [--host HOST] [--port PORT] [--timeout SECONDS] [--max-body SIZE] [--max-memory SIZE] [FILE | DIR]\n" +
      "       rana bundle --target workers [--out DIR] [--name NAME] [FILE | DIR]\n" +
      "       rana --version"

  final class Exit(val code: Int) extends Exception(null, null, false, false)

  private def out(s: String): Unit = StdOutput.out(s + "\n")
  def err(s: String): Unit = { Platform.flush(); StdOutput.err(s + "\n") }

  /** command-line errors: "error [E0801]: ..." and exit code 2 */
  def cliError(code: String, msg: String, withUsage: Option[String] = None): Nothing =
    err(s"error [$code]: ${Diag.safe(msg, keepTab = false)}")
    withUsage.foreach(err)
    throw new Exit(2)

  def main(argv: Array[String]): Unit =
    // the JVM ignores SIGPIPE, so writing to a closed pipe fails with an exception (a broken pipe ends the run with
    // exit code 3, silently); a native image keeps the default action, which would kill the process
    if Platform.isNative then
      try sun.misc.Signal.handle(new sun.misc.Signal("PIPE"), sun.misc.SignalHandler.SIG_IGN)
      catch case _: Exception => ()
    if System.getenv("RANA_NO_OPT") != null then Driver.optimize = false
    if System.getenv("RANA_NO_SNAPSHOT") != null then Driver.useSnapshot = false
    if System.getenv("RANA_PHASES") != null then { Driver.phases = true; Driver.phase("start") }
    val code =
      try
        val c = run(argv.toList)
        Platform.flush()
        c
      catch
        case e: Exit =>
          try Platform.flush() catch case _: rana.eval.OutputFailed => ()
          e.code
        case e: rana.eval.OutputFailed =>
          if !e.brokenPipe then
            try
              Platform.ignoreWriteErrors = true
              System.err.println(Diag.render(Diag.Kind.Run, "R0017", s"cannot write to ${e.stream}: ${e.msg}", None, Nil))
              System.err.flush()
            catch case _: Exception => ()
          3
    System.exit(code)

  def run(args: List[String]): Int =
    args match
      case List("--version") => out(s"rana ${Driver.version} (${Driver.languageLabel})"); return 0
      case "fmt" :: r => return fmt(r)
      case "repl" :: r => return repl(r, memoryFromEnv(Driver.defaultMaxMemory()))
      case "doc" :: r => return doc(r)
      case "lsp" :: r => return Lsp.main(r)
      case "serve" :: r => return Serve.serve(r)
      case "bundle" :: r => return Serve.bundle(r)
      case _ =>
    val (mode, rest0) = args match
      case "run" :: r => (Driver.Mode.Run, r)
      case "check" :: r => (Driver.Mode.Check, r)
      case "test" :: r => (Driver.Mode.Test, r)
      case r => (Driver.Mode.Run, r)
    // options for rana itself (written before FILE and -e)
    var maxMemory = Driver.defaultMaxMemory()
    var memGiven = false
    def opts(l: List[String]): List[String] = l match
      case ("-h" | "--help") :: _ => out(usage); throw new Exit(0)
      case "--max-memory" :: v :: r =>
        Driver.parseSize(v) match
          case Some(n) => maxMemory = n; memGiven = true; opts(r)
          case None => cliError("E0802", Driver.maxMemoryMsg("--max-memory", Diag.safe(v)))
      case r => r
    val rest = opts(rest0)
    // RANA_MAX_MEMORY is checked only where the limit applies (N123, N124)
    val evaluates = rest match { case "-e" :: _ => true; case _ => mode != Driver.Mode.Check }
    if evaluates && !memGiven then maxMemory = memoryFromEnv(maxMemory)
    rest match
      case "-e" :: e :: r =>
        // N101: with every subcommand, -e SOURCE is one REPL input
        return if mode == Driver.Mode.Test then { val c = TestOnce.run(e, StdOutput, r, maxMemory); Platform.flush(); c }
        else evalOnce(e, r, maxMemory)
      case _ =>
    val (target, progArgs) = rest match
      case "--" :: r => (Option.empty[String], r)
      case Nil => (Option.empty[String], List.empty[String])
      case f :: _ if f.nonEmpty && f(0) == '-' && f != "-" => cliError("E0801", s"unknown option: $f", Some(usage))
      case f :: r => (Some(f), r)
    oldExtension(target)
    val loaded: (List[(String, String)], String) =
      try
        target match
          case None => (read(Platform.sourceFiles(".")), ".")
          case Some(f) if Platform.isDir(f) => (read(Platform.sourceFiles(f)), f)
          case Some(f) => (read(List(f)), Platform.dirOf(f))
      catch case e: Diag.Error => { err(e.render); return 2 }
    val (sources, base) = loaded
    if sources.isEmpty then cliError("E0804", "no .rana files to load", Some(usage))
    runProgram(sources, base, mode, progArgs, maxMemory)

  /** W0017 for the .rncl files of a folder (not read), or for a .rncl file given by name (read) */
  def oldExtension(target: Option[String]): Unit =
    target match
      case Some(f) if !Platform.isDir(f) =>
        if f.endsWith(".rncl") then
          err(Diag.render(Diag.Kind.Warning, "W0018", s"`$f`: sources end with `.rana` since Rana 0.15 (rename the file); it is read because it is named", None, Nil))
      case t =>
        val dir = t.getOrElse(".")
        val old = Platform.oldSourceFiles(dir)
        if old.nonEmpty then err(Diag.render(Diag.Kind.Warning, "W0017", Driver.oldExtensionMsg(dir, old), None, Nil))

  def read(files: List[String]): List[(String, String)] =
    files.map { f =>
      val bytes =
        try Platform.readBytes(f)
        catch case e: java.io.IOException => cliError("E0803", s"cannot read the file: $f: ${ioMessage(e)}")
      (f, Driver.decode(f, bytes))
    }

  private def ioMessage(e: java.io.IOException): String = e match
    case _: java.nio.file.NoSuchFileException => "No such file or directory"
    case _: java.nio.file.AccessDeniedException => "Permission denied"
    case _ => Option(e.getMessage).getOrElse(e.getClass.getSimpleName)

  /** the limit from RANA_MAX_MEMORY, if it is set (an invalid value is E0802, N118) */
  def memoryFromEnv(default: Long): Long =
    Option(System.getenv("RANA_MAX_MEMORY")) match
      case None => default
      case Some(s) =>
        Driver.parseSize(s) match
          case Some(v) => v
          case None => err("syntax error [E0802]: " + Driver.maxMemoryMsg("RANA_MAX_MEMORY", Diag.safe(s))); throw new Exit(2)

  private def runProgram(sources: List[(String, String)], base: String, mode: Driver.Mode, progArgs: List[String],
                         maxMemory: Long): Int =
    // RANA_REPEAT=n: run n-1 times with output discarded first (to measure after the JIT has warmed up)
    val repeat = Option(System.getenv("RANA_REPEAT")).map(_.toInt).getOrElse(1)
    val quiet = new rana.eval.Output { def out(s: String) = (); def err(s: String) = () }
    for _ <- 1 until repeat do
      try Driver.runSources(sources, quiet, base, mode, progArgs, maxMemory) catch case scala.util.control.NonFatal(_) => ()
    val t0 = System.nanoTime()
    var warnings: List[Diag.Warn] = Nil
    def showWarnings(): Unit = warnings.foreach(w => err(w.render))
    val code =
      try
        val r = Driver.runSources(sources, StdOutput, base, mode, progArgs, maxMemory)
        Platform.flush()
        Driver.phase("run")
        warnings = r.warnings
        showWarnings()
        if !r.ioRan then out(r.text)
        if mode == Driver.Mode.Test && r.testsRuntimeFailed then 3
        else if mode == Driver.Mode.Test && r.testsFailed then 1
        else 0
      catch
        case e: ExitCode => e.code
        case e: Diag.Error =>
          e.warnings.foreach(w => err(w.render))
          err(e.render)
          2
        case e: Diag.Runtime => err(e.render); 3
        case _: StackOverflowError => err(Diag.render(Diag.Kind.Run, "R0016", "the call stack overflowed (recursion is too deep)", None, Nil)); 3
        case _: OutOfMemoryError => err("runtime error [R0001]: out of memory"); 3
    if System.getenv("RANA_TIME") != null then
      Platform.flush()
      System.err.println(f"rana: load and run ${(System.nanoTime() - t0) / 1e6}%.1f ms")
    code

  /** rana -e SOURCE: one REPL input (an expression is evaluated and shown, bindings are defined; N92) */
  private def evalOnce(src: String, progArgs: List[String], maxMemory: Long): Int =
    val s = new ReplSession(StdOutput, ".", progArgs, once = true, maxMemory = maxMemory)
    val code =
      try if s.eval(src) then 0 else if s.lastErrorRuntime then 3 else 2
      catch
        case _: Repl.Quit => 0
        case e: ExitCode => e.code
    Platform.flush()
    code

  private def repl(args: List[String], maxMemory: Long): Int =
    val s = new ReplSession(StdOutput, ".", Nil, maxMemory = maxMemory)
    out(s";; Rana ${Driver.version} (${Driver.languageLabel}) REPL. :help for help, :quit to exit")
    val in = new java.io.BufferedReader(new java.io.InputStreamReader(System.in, java.nio.charset.StandardCharsets.UTF_8))
    var buf = ""
    var going = true
    while going do
      StdOutput.out(if buf.isEmpty then "rana> " else "....> ")
      Platform.flush()
      val line = in.readLine()
      if line == null then
        if buf.nonEmpty then try s.eval(buf) catch case _: Repl.Quit => ()
        going = false
      else if buf.isEmpty && line.trim.isEmpty then ()
      else
        val text = if buf.isEmpty then line else buf + "\n" + line
        if Repl.inputOpen(text) then buf = text
        else
          buf = ""
          try s.eval(text) catch case _: Repl.Quit => going = false
      Platform.flush()
    0

  /** rana fmt [--check] [FILE...]: rewrite the files, or format standard input to standard output. --check prints the
    * names of files that need formatting and exits with 1. Sources with syntax errors are not formatted (2) */
  private def fmt(args: List[String]): Int =
    val check = args.contains("--check")
    val files = args.filter(_ != "--check")
    files.find(a => a.nonEmpty && a(0) == '-').foreach(a => cliError("E0801", s"unknown option: $a", Some("usage: rana fmt [--check] [FILE...]")))
    def format(name: String, text: String): String =
      try { Driver.parseCheck(name, text); Fmt.format(text) }
      catch
        case e: Diag.Error => err(e.render); throw new Exit(2)
        case _: StackOverflowError => err(Diag.render(Diag.Kind.Syntax, "E0601", Driver.nestingLimitMsg, None, Nil)); throw new Exit(2)
    var need = false
    try
      if files.isEmpty then
        val text = Driver.decode("<stdin>", System.in.readAllBytes())
        val o = format("<stdin>", text)
        if check then { if o != text then { need = true; out("<stdin>") } }
        else StdOutput.out(o)
      else
        files.foreach { f =>
          val text = read(List(f)).head._2
          val o = format(f, text)
          if o != text then
            if check then { need = true; out(f) }
            else java.nio.file.Files.write(java.nio.file.Paths.get(f), o.getBytes("UTF-8"))
        }
    catch case e: Diag.Error => { err(e.render); return 2 }
    if need then 1 else 0

  private def doc(args: List[String]): Int =
    val prelude = args.contains("--prelude")
    val priv = args.contains("--with-private")
    val files = args.filter(a => a != "--prelude" && a != "--with-private")
    files.find(a => a.nonEmpty && a(0) == '-').foreach(a =>
      cliError("E0801", s"unknown option: $a", Some("usage: rana doc [--prelude] [--with-private] [FILE...]")))
    try
      if !prelude && files.isEmpty then oldExtension(None)
      val sources = if prelude then Nil else if files.isEmpty then read(Platform.sourceFiles(".")) else read(files)
      val base = files.headOption.filter(_ => !prelude).map(Platform.dirOf).getOrElse(".")
      StdOutput.out(Doc(sources, base, prelude, priv))
      0
    catch case e: Diag.Error => { err(e.render); 2 }
