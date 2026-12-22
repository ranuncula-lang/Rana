package rana

import rana.eval.{ExitCode, Output}
import rana.platform.Platform
import rana.tools.Highlight
import scala.scalajs.js
import scala.scalajs.js.annotation.JSExportTopLevel
import scala.scalajs.js.typedarray.Uint8Array
import scala.util.control.NonFatal

/** Entry points of the browser build (an ES module; the code itself is WebAssembly). */
object WebMain:
  @JSExportTopLevel("version")
  val version: String = Driver.version

  /** Run a program. Output goes to the given functions. The Promise gives the exit code once the program has finished,
    * including waiting for host operations (fetch, timers): the machine stops and continues without JSPI. */
  @JSExportTopLevel("run")
  def run(name: String, src: String, outFn: js.Function1[String, Unit], errFn: js.Function1[String, Unit],
          opts: js.UndefOr[js.Dynamic] = js.undefined): js.Promise[Int] =
    // opts.internal: the test hook that lets sources use internal names (Driver.internalNames)
    Driver.internalNames = opts.exists(o => o.internal.asInstanceOf[js.UndefOr[Boolean]].getOrElse(false))
    new js.Promise[Int]((resolve, _) =>
      val output = new Output:
        def out(s: String): Unit = outFn(s)
        def err(s: String): Unit = errFn(s)
      val (session, st) = Driver.start(List((name, src)), output)
      def step(st: Driver.Status): Unit = st match
        case Driver.Status.Finished(c) => resolve(c)
        case Driver.Status.Waiting(p) =>
          p.onDone(v => step(session.get.resume(v)), msg => step(session.get.fail(msg)))
      step(st)
    )

  @JSExportTopLevel("graphemeCheck")
  def graphemeCheck(data: String): js.Array[Any] =
    val (ok, total, fails) = GraphemeCheck.run(data)
    js.Array(ok, total, js.Array(fails*))

  @JSExportTopLevel("graphemes")
  def graphemes(s: String): js.Array[String] = js.Array(rana.text.Grapheme.clusters(s)*)

  // ---- the contract with the playground (the OCaml rana's browser/rana_web.ml): run, check, test, tokenize,
  // provide, version, languageVersion, nestingLimit. tools/rana.js wraps them as the OCaml build's rana.js does.
  // Positions are UTF-16 code units from the start of the source. ----

  private val sourceName = "main.rana"

  @JSExportTopLevel("languageVersion")
  val languageVersion: String = Driver.languageLabel

  /** the UTF-16 offset of each code point offset of the source */
  private final class U16(cps: Array[Int]):
    private val tbl =
      val a = new Array[Int](cps.length + 1)
      var u = 0
      for i <- cps.indices do { a(i) = u; u += (if cps(i) >= 0x10000 then 2 else 1) }
      a(cps.length) = u
      a
    def apply(off: Int): Int = tbl(math.max(0, math.min(cps.length, off)))

  private def lit(kv: (String, js.Any)*): js.Dynamic = js.Dynamic.literal(kv*)

  private def diag(text: String, severity: String, code: String, message: String, pos: Option[Pos]): js.Dynamic =
    val (from, to) = pos match
      case Some(p) if p.src.name == sourceName =>
        val cps = p.src.cps
        val u = new U16(cps)
        (u(p.off), u(Highlight.tokenEnd(cps, p.off)))
      case _ => (0, 0)
    lit("severity" -> severity, "message" -> message, "from" -> from, "to" -> to, "code" -> code)

  private def warningDiags(text: String, ws: List[Diag.Warn]): List[js.Dynamic] =
    ws.map(w => diag(text, "warning", w.code, s"${Diag.Kind.Warning.text} [${w.code}]: ${Diag.safe(w.msg, keepTab = false)}", Some(w.pos)))

  private def errorDiag(text: String, kind: Diag.Kind, code: String, msg: String, pos: Option[Pos],
                        related: List[(Pos, String)] = Nil): js.Dynamic =
    val d = diag(text, "error", code, s"${kind.text} [$code]: ${Diag.safe(msg, keepTab = false)}", pos)
    val rel = related.filter(_._1.src.name == sourceName)
    if rel.nonEmpty then
      d.related = js.Array(rel.map { (q, note) =>
        val u = new U16(q.src.cps)
        lit("from" -> u(q.off), "to" -> u(Highlight.tokenEnd(q.src.cps, q.off)), "message" -> Diag.safe(note, keepTab = false))
      }*)
    d

  /** failures from outside the checker and the machine during a run */
  private def otherError(text: String, e: Throwable): js.Dynamic = e match
    case _: StackOverflowError => errorDiag(text, Diag.Kind.Run, "R0016", Driver.recursionLimitMsg, None)
    case _: OutOfMemoryError => errorDiag(text, Diag.Kind.Run, "R0001", "out of memory", None)
    case js.JavaScriptException(je) if js.typeOf(je) == "object" && (je.asInstanceOf[js.Dynamic].name: Any) == "RangeError" =>
      val m = String.valueOf(je.asInstanceOf[js.Dynamic].message)
      if m.toLowerCase.contains("stack") then errorDiag(text, Diag.Kind.Run, "R0016", Driver.recursionLimitMsg, None)
      else errorDiag(text, Diag.Kind.Run, "R0003", s"out of memory ($m)", None)
    case e => errorDiag(text, Diag.Kind.Run, "R0999", s"internal error: $e", None)

  /** an unpaired surrogate in the source is the error E0607 at its place (reference "Source encoding", N43) */
  private def loneSurrogate(s: String): Option[js.Dynamic] =
    var i = 0
    var found = -1
    while found < 0 && i < s.length do
      val c = s.charAt(i)
      if Character.isHighSurrogate(c) then
        if i + 1 < s.length && Character.isLowSurrogate(s.charAt(i + 1)) then i += 2 else found = i
      else if Character.isLowSurrogate(c) then found = i
      else i += 1
    if found < 0 then None
    else
      val c = s.charAt(found).toInt
      val msg = f"the source contains an unpaired surrogate (U+$c%04X)"
      Some(lit("severity" -> "error", "message" -> s"${Diag.Kind.Syntax.text} [E0607]: $msg", "from" -> found,
        "to" -> (found + 1), "code" -> "E0607"))

  private final class Events extends Output:
    val list = js.Array[js.Dynamic]()
    def out(s: String): Unit = list.push(lit("stream" -> "out", "text" -> s))
    def err(s: String): Unit = list.push(lit("stream" -> "err", "text" -> s))

  private def field(opts: js.UndefOr[js.Dynamic], k: String): Option[js.Dynamic] =
    opts.toOption.filter(o => o != null).flatMap { o =>
      val v = o.selectDynamic(k)
      if js.isUndefined(v) || v == null then None else Some(v)
    }

  /** standard input from a string: lines (with their `\n`) and the rest as UTF-8 bytes */
  private def stdinOf(rt: rana.eval.Runtime, input: String): Unit =
    val bytes = input.getBytes(java.nio.charset.StandardCharsets.UTF_8)
    var pos = 0
    rt.readLine = () =>
      if pos >= bytes.length then None
      else
        var e = pos
        while e < bytes.length && bytes(e) != '\n' do e += 1
        val end = math.min(bytes.length, e + 1)
        val line = java.util.Arrays.copyOfRange(bytes, pos, end)
        pos = end
        Some(line)
    rt.readAll = () => { val r = java.util.Arrays.copyOfRange(bytes, pos, bytes.length); pos = bytes.length; r }

  private def prepare(): Unit =
    Driver.internalNames = false
    Driver.memoryFromEvalStart = true

  @JSExportTopLevel("apiRun")
  def apiRun(source: String, opts: js.UndefOr[js.Dynamic]): js.Dynamic =
    loneSurrogate(source) match
      case Some(d) => lit("events" -> js.Array(), "exitCode" -> 2, "value" -> null, "diagnostics" -> js.Array(d))
      case None =>
        prepare()
        val text = source
        val events = new Events
        val stdin = field(opts, "stdin").map(_.asInstanceOf[String]).getOrElse("")
        val args = field(opts, "args").map(_.asInstanceOf[js.Array[String]].toList).getOrElse(Nil)
        val maxBytes = field(opts, "maxMemoryBytes").map(_.asInstanceOf[Double]).getOrElse(268435456.0)
        def finish(code: Int, value: Option[String], diags: List[js.Dynamic]) =
          lit("events" -> events.list, "exitCode" -> code, "value" -> value.orNull, "diagnostics" -> js.Array(diags*))
        try
          val r = Driver.runSources(List((sourceName, text)), events, ".", Driver.Mode.Run, args,
            if maxBytes <= 0 then 0L else maxBytes.toLong, rt => stdinOf(rt, stdin))
          finish(0, if r.ioRan then None else Some(r.text), warningDiags(text, r.warnings))
        catch
          case e: ExitCode => finish(e.code, None, warningDiags(text, Driver.lastWarnings))
          case e: Diag.Error =>
            finish(2, None, warningDiags(text, e.warnings) :+ errorDiag(text, e.kind, e.code, e.msg, e.pos, e.related))
          case e: Diag.Runtime =>
            finish(3, None, warningDiags(text, Driver.lastWarnings) :+ errorDiag(text, Diag.Kind.Run, e.code, e.msg, None))
          case e @ (NonFatal(_) | _: StackOverflowError | _: OutOfMemoryError) =>
            finish(3, None, warningDiags(text, Driver.lastWarnings) :+ otherError(text, e))

  @JSExportTopLevel("apiCheck")
  def apiCheck(source: String): js.Dynamic =
    loneSurrogate(source) match
      case Some(d) => lit("diagnostics" -> js.Array(d))
      case None =>
        prepare()
        val text = source
        val diags =
          try warningDiags(text, Driver.runSources(List((sourceName, text)), new Events, ".", Driver.Mode.Check).warnings)
          catch
            case e: Diag.Error => warningDiags(text, e.warnings) :+ errorDiag(text, e.kind, e.code, e.msg, e.pos, e.related)
            case e @ (NonFatal(_) | _: StackOverflowError | _: OutOfMemoryError) => warningDiags(text, Driver.lastWarnings) :+ otherError(text, e)
        lit("diagnostics" -> js.Array(diags*))

  @JSExportTopLevel("apiTest")
  def apiTest(source: String): js.Dynamic =
    loneSurrogate(source) match
      case Some(d) => lit("results" -> js.Array(), "exitCode" -> 2, "diagnostics" -> js.Array(d))
      case None =>
        prepare()
        val text = source
        // exit codes (D57): 0 all passed, 1 a test failed, 2 an error of the check stage, 3 a runtime failure
        val (code, diags) =
          try
            val r = Driver.runSources(List((sourceName, text)), new Events, ".", Driver.Mode.Test, Nil, 268435456L,
              rt => stdinOf(rt, ""))
            ((if r.testsRuntimeFailed then 3 else if r.testsFailed then 1 else 0), warningDiags(text, r.warnings))
          catch
            case e: ExitCode => (e.code, warningDiags(text, Driver.lastWarnings))
            case e: Diag.Error =>
              (2, warningDiags(text, e.warnings) :+ errorDiag(text, e.kind, e.code, e.msg, e.pos, e.related))
            case e: Diag.Runtime => (3, warningDiags(text, Driver.lastWarnings) :+ errorDiag(text, Diag.Kind.Run, e.code, e.msg, None))
            case e @ (NonFatal(_) | _: StackOverflowError | _: OutOfMemoryError) => (3, warningDiags(text, Driver.lastWarnings) :+ otherError(text, e))
        val results = Driver.lastTestResults.map((n, ok, m, _) => lit("name" -> n, "pass" -> ok, "message" -> m))
        lit("results" -> js.Array(results*), "exitCode" -> code, "diagnostics" -> js.Array(diags*))

  @JSExportTopLevel("apiTokenize")
  def apiTokenize(source: String): js.Array[js.Dynamic] =
    val cps = Cp.array(source)
    val u = new U16(cps)
    js.Array(Highlight.tokenizeCps(cps).map((a, b, k) => lit("from" -> u(a), "to" -> u(b), "kind" -> k))*)

  /** the diagnostic for an expression nested too deeply (rana.js gives it when the wasm stack overflows) */
  @JSExportTopLevel("nestingLimit")
  def nestingLimit(): js.Dynamic =
    lit("severity" -> "error", "message" -> s"${Diag.Kind.Syntax.text} [E0601]: ${Driver.nestingLimitMsg}", "from" -> 0, "to" -> 0,
      "code" -> "E0601")

  /** the diagnostic for a runtime call-stack overflow (wasm RangeError during evaluation) */
  @JSExportTopLevel("recursionLimit")
  def recursionLimit(): js.Dynamic =
    lit("severity" -> "error", "message" -> s"${Diag.Kind.Run.text} [R0016]: ${Driver.recursionLimitMsg}", "from" -> 0, "to" -> 0,
      "code" -> "R0016")

  @JSExportTopLevel("wasInEval")
  def wasInEval(): Boolean =
    val r = Driver.inEval
    Driver.inEval = false
    r

  /** `run` of the contract, as a Promise: the program may wait for the host (Http.send with fetch, A72-4). The
    * result has the same fields as apiRun's. */
  @JSExportTopLevel("apiRunAsync")
  def apiRunAsync(source: String, opts: js.UndefOr[js.Dynamic]): js.Promise[js.Dynamic] =
    new js.Promise[js.Dynamic]((resolve, _) =>
      loneSurrogate(source) match
        case Some(d) => resolve(lit("events" -> js.Array(), "exitCode" -> 2, "value" -> null, "diagnostics" -> js.Array(d)))
        case None =>
          prepare()
          val text = source
          val events = new Events
          var warns: List[Diag.Warn] = Nil
          val stdin = field(opts, "stdin").map(_.asInstanceOf[String]).getOrElse("")
          val args = field(opts, "args").map(_.asInstanceOf[js.Array[String]].toList).getOrElse(Nil)
          val maxBytes = field(opts, "maxMemoryBytes").map(_.asInstanceOf[Double]).getOrElse(268435456.0)
          def finish(code: Int, value: Option[String], diags: List[js.Dynamic]) =
            resolve(lit("events" -> events.list, "exitCode" -> code, "value" -> value.orNull, "diagnostics" -> js.Array(diags*)))
          def failed(e: Throwable): Unit = e match
            case e: ExitCode => finish(e.code, None, warningDiags(text, warns))
            case e: Diag.Error => finish(2, None, warningDiags(text, e.warnings) :+ errorDiag(text, e.kind, e.code, e.msg, e.pos, e.related))
            case e: Diag.Runtime => finish(3, None, warningDiags(text, warns) :+ errorDiag(text, Diag.Kind.Run, e.code, e.msg, None))
            case e => finish(3, None, warningDiags(text, warns) :+ otherError(text, e))
          try
            Driver.inEval = false
            val l = Driver.load(List((sourceName, text)), ".", Driver.Mode.Run)
            warns = l.warnings
            Driver.inEval = true
            val s = new Driver.Session(l.program, events)
            s.runtime.args = args
            stdinOf(s.runtime, stdin)
            val max = if maxBytes <= 0 then 0L else maxBytes.toLong
            s.runtime.maxMemory = if max > 0 then max + math.max(0L, Platform.heapUsed()) else 0
            (l.program.entry, l.program.inspect) match
              case (None, _) => Driver.inEval = false; finish(0, None, warningDiags(text, warns))
              case (_, Some(ik)) =>
                val v = s.machine.force(s.globalThunk(ik))
                Driver.inEval = false
                finish(0, Some(v match { case t: rana.eval.Text => t.s; case _ => rana.eval.Show.inspect(s.machine, v) }), warningDiags(text, warns))
              case (Some((key, _)), None) =>
                def step(r: => rana.eval.Value): Unit =
                  try
                    if r eq rana.eval.Machine.Suspended then
                      s.machine.pending.onDone(v => step(s.machine.resume(v)), msg => step(s.machine.resumeFailure(msg)))
                    else { Driver.inEval = false; finish(0, None, warningDiags(text, warns)) }
                  catch case e @ (NonFatal(_) | _: StackOverflowError | _: OutOfMemoryError) => { Driver.inEval = false; failed(e) }
                step(s.machine.runMain(s.globalThunk(key)))
          catch case e @ (NonFatal(_) | _: StackOverflowError | _: OutOfMemoryError) => { Driver.inEval = false; failed(e) }
    )

  // ---- Workers (A70): workerLoad reads the checked program (Server.bundle) once, when the Worker starts;
  // workerHandle runs its entry for one request on a machine of its own. Output goes to the given functions by
  // lines (console.log and console.error, the Worker's logs). ----

  private var server: Server.Instance = null
  private var flushOut: () => Unit = () => ()

  @JSExportTopLevel("workerLoad")
  def workerLoad(bytes: Uint8Array, outFn: js.Function1[String, Unit], errFn: js.Function1[String, Unit]): Unit =
    Platform.hostName = "Workers"
    Platform.fixedUtcOffset = Some(0)
    val prog = Server.read(Array.tabulate(bytes.length)(k => bytes(k).toByte))
    final class Lines(f: js.Function1[String, Unit]):
      private val buf = new StringBuilder
      def add(s: String): Unit =
        buf ++= s
        var i = buf.indexOf("\n")
        while i >= 0 do { f(buf.substring(0, i)); buf.delete(0, i + 1); i = buf.indexOf("\n") }
      def flush(): Unit = if buf.nonEmpty then { f(buf.toString); buf.clear() }
    val o = new Lines(outFn)
    val e = new Lines(errFn)
    flushOut = () => { o.flush(); e.flush() }
    server = new Server.Instance(prog, new Output:
      def out(s: String): Unit = o.add(s)
      def err(s: String): Unit = e.add(s))
    // A70-3 (N143): no standard input (empty) and no arguments
    server.runtime.readLine = () => None
    server.runtime.readAll = () => Array[Byte]()
    server.runtime.args = Nil

  /** the response as { status, headers, body }; a handler that ends with Fail, a runtime failure or Io.exit rejects
    * with the text for the log (the Worker answers 500) */
  @JSExportTopLevel("workerHandle")
  def workerHandle(method: String, url: String, headers: js.Array[js.Array[String]], body: Uint8Array): js.Promise[js.Dynamic] =
    new js.Promise[js.Dynamic]((resolve, reject) =>
      val req = rana.eval.HttpHost.Req(method, url, headers.toList.map(p => (p(0), p(1))), Array.tabulate(body.length)(k => body(k).toByte))
      def done(r: Either[rana.eval.Pending, rana.eval.HttpHost.Res]): Unit = r match
        case Right(res) =>
          flushOut()
          val u = new Uint8Array(res.body.length)
          for i <- res.body.indices do u(i) = (res.body(i) & 0xff).toShort
          resolve(lit("status" -> res.status, "headers" -> js.Array(res.headers.map((k, v) => js.Array(k, v))*), "body" -> u))
        case Left(p) =>
          p.onDone(v => step(call.continue(v)), msg => step(call.fail(msg)))
      def step(r: => Either[rana.eval.Pending, rana.eval.HttpHost.Res]): Unit =
        try done(r)
        catch case e @ (NonFatal(_) | _: StackOverflowError | _: OutOfMemoryError) =>
          flushOut()
          reject(s"$method $url: " + (e match
            case f: Server.Failed => s"failed: ${f.msg}"
            case d: Diag.Runtime => d.render
            case x: ExitCode => Diag.render(Diag.Kind.Run, "R0012", s"Io.exit ${x.code} cannot end a request", None, Nil)
            case _: StackOverflowError => "runtime error [R0016]: " + Driver.recursionLimitMsg
            case _: OutOfMemoryError => "runtime error [R0001]: out of memory"
            case x => s"internal error: $x"))
      lazy val call = server.call(req)
      step(call.start())
    )

  /** module files for `extern` (the browser build reads no files) */
  @JSExportTopLevel("provide")
  def provide(path: String, bytes: Uint8Array): Unit =
    Platform.provided(path) = Array.tabulate(bytes.length)(k => bytes(k).toByte)

