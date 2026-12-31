package rana

import rana.core.ExternSpec
import rana.eval.{ExitCode, HttpHost, Output, StdOutput}
import rana.platform.Platform
import java.nio.file.{Files, Path, StandardCopyOption}

/** `rana serve` (A72-6): the handler of a server as an HTTP/1.1 server; and `rana bundle --target workers` (A70):
  * the files of a Cloudflare Worker that runs it. */
object Serve:
  private val serveUsage =
    "usage: rana serve [--host HOST] [--port PORT] [--timeout SECONDS] [--max-body SIZE] [--max-memory SIZE] [FILE | DIR]"
  private val bundleUsage = "usage: rana bundle --target workers [--out DIR] [--name NAME] [FILE | DIR]"

  /** the sources of FILE, of the .rana files of DIR, or of the current folder; and the folder paths start from */
  private def sources(target: Option[String], usage: String): (List[(String, String)], String) =
    Main.oldExtension(target)
    val (s, base) = target match
      case None => (Main.read(Platform.sourceFiles(".")), ".")
      case Some(f) if Platform.isDir(f) => (Main.read(Platform.sourceFiles(f)), f)
      case Some(f) => (Main.read(List(f)), Platform.dirOf(f))
    if s.isEmpty then Main.cliError("E0804", "no .rana files to load", Some(usage))
    (s, base)

  private def unknown(a: String, usage: String): Nothing = Main.cliError("E0801", s"unknown option: $a", Some(usage))

  // ---------------- rana serve ----------------

  /** Output of one request: lines go out whole, so the output of requests running at once is not mixed within a
    * line (A72-6-5); what is left without a line break goes out when the request ends. Write errors are ignored so
    * the server keeps running. */
  private final class LineOutput extends Output:
    private val out = new StringBuilder
    private val err = new StringBuilder
    private def writeSafe(s: String, write: String => Unit): Unit =
      LineOutput.synchronized {
        try { write(s); Platform.flush() } catch case _: Exception => ()
      }
    private def lines(b: StringBuilder, s: String, write: String => Unit): Unit =
      b ++= s
      val i = b.lastIndexOf("\n")
      if i >= 0 then
        val whole = b.substring(0, i + 1)
        b.delete(0, i + 1)
        writeSafe(whole, write)
    def out(s: String): Unit = lines(out, s, StdOutput.out)
    def err(s: String): Unit = lines(err, s, StdOutput.err)
    def flushRest(): Unit =
      if out.nonEmpty then { val s = out.toString; out.clear(); writeSafe(s, StdOutput.out) }
      if err.nonEmpty then { val s = err.toString; err.clear(); writeSafe(s, StdOutput.err) }
  private object LineOutput

  /** read a request body up to maxBody bytes (0 = no limit); None if the body exceeds maxBody */
  private def readBody(ex: com.sun.net.httpserver.HttpExchange, maxBody: Long): Option[Array[Byte]] =
    if maxBody > 0 && Option(ex.getRequestHeaders.getFirst("Content-Length")).flatMap(_.trim.toLongOption).exists(_ > maxBody) then
      return None
    val in = ex.getRequestBody
    val out = new java.io.ByteArrayOutputStream
    val buf = new Array[Byte](8192)
    var total = 0L
    var n = in.read(buf)
    while n >= 0 do
      total += n
      if maxBody > 0 && total > maxBody then return None
      out.write(buf, 0, n)
      n = in.read(buf)
    Some(out.toByteArray)

  /** one request on an instance, on a thread of the pool, within the timeout. A method of its own, so that nothing of
    * the evaluation (the call, the future) stays reachable from the handler once it has returned: a failed
    * instance is dropped before the 500 goes out */
  private def evaluate(inst: Server.Instance, req: HttpHost.Req, computePool: java.util.concurrent.ExecutorService,
      sem: java.util.concurrent.Semaphore, timeoutSec: Int): Either[String, HttpHost.Res] =
    val reqCall = inst.call(req)
    val fut = computePool.submit(new java.util.concurrent.Callable[Either[String, HttpHost.Res]]:
      def call(): Either[String, HttpHost.Res] =
        try
          reqCall.start() match
            case Right(r) => Right(r)
            case Left(_) => Left("internal error: a host operation did not finish")
        catch
          case f: Server.Failed => Left(s"failed: ${f.msg}")
          case e: Diag.Runtime => Left(e.render)
          case e: ExitCode => Left(Diag.render(Diag.Kind.Run, "R0012", s"Io.exit ${e.code} cannot end a request", None, Nil))
          case _: StackOverflowError => Left(Diag.render(Diag.Kind.Run, "R0016", "the call stack overflowed (recursion is too deep)", None, Nil))
          case _: OutOfMemoryError => Left("runtime error [R0001]: out of memory")
        finally sem.release()
    )
    try fut.get(timeoutSec.toLong, java.util.concurrent.TimeUnit.SECONDS)
    catch
      case _: java.util.concurrent.TimeoutException =>
        reqCall.cancel(timeoutSec)
        fut.cancel(true)
        Left(Diag.render(Diag.Kind.Run, "R0015", s"the request timed out after $timeoutSec seconds", None, Nil))
      case e: java.util.concurrent.ExecutionException =>
        Left(s"internal error: ${Option(e.getCause).getOrElse(e)}")

  def serve(args: List[String]): Int =
    var host = "127.0.0.1"
    var port = 8080
    var timeoutSec = 60
    var maxBody = 10L * 1024 * 1024
    var maxMemory = Driver.defaultMaxMemory()
    var memGiven = false
    def opts(l: List[String]): List[String] = l match
      case ("-h" | "--help") :: _ => Main.err(serveUsage); throw new Main.Exit(0)
      case "--host" :: h :: r => host = h; opts(r)
      case "--port" :: p :: r =>
        port = p.toIntOption.filter(n => n >= 0 && n <= 65535).getOrElse(Main.cliError("E0810", s"invalid port: ${Diag.safe(p)} (a whole number from 0 to 65535)"))
        opts(r)
      case "--timeout" :: t :: r =>
        timeoutSec = t.toIntOption.filter(_ > 0).getOrElse(Main.cliError("E0817", s"invalid timeout: ${Diag.safe(t)} (a positive whole number of seconds)"))
        opts(r)
      case "--max-body" :: v :: r =>
        Driver.parseSize(v, minBytes = 1L) match
          case Some(n) => maxBody = n; opts(r)
          case None => Main.cliError("E0818", s"invalid value for --max-body: ${Diag.safe(v)} (write a positive whole number with optional unit K, M or G, such as 10M, or `none` for no limit)")
      case "--max-memory" :: v :: r =>
        Driver.parseSize(v) match
          case Some(n) => maxMemory = n; memGiven = true; opts(r)
          case None => Main.cliError("E0802", Driver.maxMemoryMsg("--max-memory", Diag.safe(v)))
      case r => r
    val rest = opts(args)
    if !memGiven then maxMemory = Main.memoryFromEnv(maxMemory)
    val target = rest match
      case Nil => None
      case List(f) if !(f.nonEmpty && f(0) == '-') => Some(f)
      case a :: _ if a.nonEmpty && a(0) == '-' => unknown(a, serveUsage)
      case _ => Main.cliError("E0815", "rana serve takes one FILE or DIR", Some(serveUsage))
    val (srcs, base) = try sources(target, serveUsage) catch case e: Diag.Error => { Main.err(e.render); return 2 }
    val prog =
      try
        val (p, ws) = Server.load(srcs, base)
        ws.foreach(w => Main.err(w.render))
        p
      catch case e: Diag.Error =>
        e.warnings.foreach(w => Main.err(w.render))
        Main.err(e.render)
        return 2
    // instances (the compiled code and its top-level values) are made when requests need them and reused: one
    // request at a time each. A failed instance is discarded so memory held by top-level thunks is released.
    val pool = new java.util.concurrent.ConcurrentLinkedQueue[(Server.Instance, LineOutput)]()
    def take(): (Server.Instance, LineOutput) = Option(pool.poll()).getOrElse {
      val o = new LineOutput
      val inst = new Server.Instance(prog, o)
      inst.runtime.maxMemory = maxMemory
      // as in a Worker (A70-3): no standard input and no arguments
      inst.runtime.readLine = () => None
      inst.runtime.readAll = () => Array[Byte]()
      inst.runtime.args = Nil
      (inst, o)
    }
    // check that the code compiles before listening. Not through a local of this method: serve's frame lives as long
    // as the server, and would keep that instance (and all the memory a failed request left in it) for good
    pool.add(take())
    // 30-second limit for receiving a request (headers and body), unless overridden by a system property
    if System.getProperty("sun.net.httpserver.maxReqTime") == null then
      System.setProperty("sun.net.httpserver.maxReqTime", "30")
    def maxReqTime(): String = System.getProperty("sun.net.httpserver.maxReqTime")
    // computation runs on bounded daemon platform threads so heavy requests never starve virtual thread carriers
    val maxConcurrent = math.max(32, java.lang.Runtime.getRuntime.availableProcessors() * 8)
    val sem = new java.util.concurrent.Semaphore(maxConcurrent)
    val computePool = java.util.concurrent.Executors.newCachedThreadPool { (r: Runnable) =>
      val t = new Thread(r, "rana-serve-eval")
      t.setDaemon(true)
      t
    }
    val server =
      try com.sun.net.httpserver.HttpServer.create(new java.net.InetSocketAddress(host, port), 0)
      catch case e: java.io.IOException =>
        Main.cliError("E0811", s"cannot listen on $host:$port: ${Option(e.getMessage).getOrElse(e.getClass.getSimpleName)}")
    server.setExecutor(java.util.concurrent.Executors.newVirtualThreadPerTaskExecutor())
    server.createContext("/", ex => {
      val method = ex.getRequestMethod
      val uri = ex.getRequestURI
      val url = Option(uri.getRawPath).getOrElse("/") + Option(uri.getRawQuery).fold("")("?" + _)
      var pair: (Server.Instance, LineOutput) = null
      var reusable = false
      // what was being done when the connection failed, for the log
      var doing = "reading the request"
      try
        val bodyRead = readBody(ex, maxBody)
        doing = "writing the response"
        bodyRead match
          case None =>
            val b = "Payload Too Large\n".getBytes("UTF-8")
            ex.getResponseHeaders.add("content-type", "text/plain; charset=utf-8")
            ex.sendResponseHeaders(413, b.length.toLong)
            ex.getResponseBody.write(b)
          case Some(body) =>
            import scala.jdk.CollectionConverters.*
            val hs = ex.getRequestHeaders.entrySet.asScala.toList
              .flatMap(e => e.getValue.asScala.map(v => (e.getKey.toLowerCase(java.util.Locale.ROOT), v)))
            val acquired = sem.tryAcquire(timeoutSec.toLong, java.util.concurrent.TimeUnit.SECONDS)
            val res: Either[String, HttpHost.Res] =
              if !acquired then
                Left(Diag.render(Diag.Kind.Run, "R0015", s"the request timed out after $timeoutSec seconds", None, Nil))
              else
                pair = take()
                evaluate(pair._1, HttpHost.Req(method, url, hs, body), computePool, sem, timeoutSec)
            res match
              case Right(r) =>
                reusable = true
                val rh = ex.getResponseHeaders
                r.headers.foreach((k, v) => if !Set("content-length", "transfer-encoding", "date")(k.toLowerCase(java.util.Locale.ROOT)) then rh.add(k, v))
                val noBody = method == "HEAD" || r.status == 204 || r.status == 205 || r.status == 304 || r.body.isEmpty
                ex.sendResponseHeaders(r.status, if noBody then -1 else r.body.length.toLong)
                if !noBody then ex.getResponseBody.write(r.body)
              case Left(msg) =>
                val logLine = s"rana serve: $method $url: $msg\n"
                if pair != null then pair._2.err(logLine) else try { StdOutput.err(logLine); Platform.flush() } catch case _: Exception => ()
                // the failed instance (and the memory it held) is dropped now, and the next memory check collects
                // again rather than use a collection made while it still held its memory
                if pair != null then { pair._2.flushRest(); pair = null; Platform.forgetCollect() }
                val b = "Internal Server Error\n".getBytes("UTF-8")
                ex.getResponseHeaders.add("content-type", "text/plain; charset=utf-8")
                ex.sendResponseHeaders(500, b.length.toLong)
                ex.getResponseBody.write(b)
      catch case e: java.io.IOException =>
        // the server closes a connection whose request has not come in whole within maxReqTime (an IOException
        // without a message)
        val why = e match
          case _: java.nio.channels.AsynchronousCloseException => "the connection was closed"
          case _ => Option(e.getMessage).filter(_.nonEmpty).getOrElse(e.getClass.getSimpleName)
        val what =
          if doing == "reading the request" then
            s"the request did not come in whole (the client stopped sending, or it took longer than ${maxReqTime()} seconds): $why"
          else s"the connection failed while $doing: $why"
        val logLine = s"rana serve: $method $url: $what\n"
        if pair != null then pair._2.err(logLine) else try { StdOutput.err(logLine); Platform.flush() } catch case _: Exception => ()
      finally
        if pair != null then
          pair._2.flushRest()
          if reusable then pool.add(pair)
        try ex.close() catch case _: Exception => ()
    })
    server.start()
    Platform.ignoreWriteErrors = true
    val bound = server.getAddress
    try Main.err(s"rana serve: listening on http://$host:${bound.getPort} (Ctrl-C to stop)") catch case _: Exception => ()
    while true do Thread.sleep(Long.MaxValue)
    0

  // ---------------- rana bundle --target workers ----------------

  /** the files of the Worker runtime (made by tools/dist-workers.mjs): the release bundle's lib/workers */
  private def runtimeDir(): Path =
    Option(System.getProperty("rana.workers")).map(Path.of(_)).orElse(rana.platform.Platform.bundleLib.map(_.resolve("workers")))
      .filter(Files.isDirectory(_)).getOrElse(
      Main.cliError("E0812", "the files of the Worker runtime are not found (a release bundle has them in lib/workers)"))

  private val runtimeFiles = List("rana.wasm", "regex.wasm", "rana_worker.js", "host.mjs")

  def bundle(args: List[String]): Int =
    var target: Option[String] = None
    var out = "worker"
    var name: Option[String] = None
    def opts(l: List[String]): List[String] = l match
      case ("-h" | "--help") :: _ => Main.err(bundleUsage); throw new Main.Exit(0)
      case "--target" :: t :: r => target = Some(t); opts(r)
      case "--out" :: d :: r => out = d; opts(r)
      case "--name" :: n :: r => name = Some(n); opts(r)
      case r => r
    val rest = opts(args)
    target match
      case Some("workers") =>
      case Some(t) => Main.cliError("E0813", s"unknown target: ${Diag.safe(t)} (the target is `workers`)", Some(bundleUsage))
      case None => Main.cliError("E0816", "write the target: `--target workers`", Some(bundleUsage))
    val file = rest match
      case Nil => None
      case List(f) if !(f.nonEmpty && f(0) == '-') => Some(f)
      case a :: _ if a.nonEmpty && a(0) == '-' => unknown(a, bundleUsage)
      case _ => Main.cliError("E0815", "rana bundle takes one FILE or DIR", Some(bundleUsage))
    val rt = runtimeDir()
    val (srcs, base) = try sources(file, bundleUsage) catch case e: Diag.Error => { Main.err(e.render); return 2 }
    // each module file of `extern` becomes a module of the Worker, named by its place in the list
    val modules = scala.collection.mutable.LinkedHashMap[String, String]()
    def moduleName(x: ExternSpec): String =
      modules.getOrElseUpdate(x.path, {
        val n = Path.of(x.path).getFileName.toString.replaceAll("[^A-Za-z0-9._-]", "_")
        s"ext/${modules.size}-$n"
      })
    val (bytes, prog) =
      try
        val (b, ws, p) = Server.bundle(srcs, base, moduleName)
        ws.foreach(w => Main.err(w.render))
        (b, p)
      catch case e: Diag.Error =>
        e.warnings.foreach(w => Main.err(w.render))
        Main.err(e.render)
        return 2
    // a Worker cannot provide WASI (A70-1)
    prog.externs.values.find(_.module.imports.nonEmpty).foreach { x =>
      val (mn, n) = x.module.imports.head
      Main.cliError("E0814", s"the module `${x.shown}` of `${x.what}` imports `$mn.$n`; a Worker cannot provide imports such as WASI")
    }
    val dir = Path.of(out)
    Files.createDirectories(if modules.isEmpty then dir else dir.resolve("ext"))
    runtimeFiles.foreach(f => Files.copy(rt.resolve(f), dir.resolve(f), StandardCopyOption.REPLACE_EXISTING))
    Files.write(dir.resolve("program.bin"), bytes)
    modules.foreach((path, m) => Files.copy(Path.of(path), dir.resolve(m), StandardCopyOption.REPLACE_EXISTING))
    val imports = modules.values.toList.zipWithIndex.map((m, i) => s"import m$i from \"./$m\";\nmodules[\"$m\"] = m$i;\n").mkString
    Files.writeString(dir.resolve("worker.mjs"), workerMjs(srcs.map(_._1), imports))
    val toml = dir.resolve("wrangler.toml")
    val workerName = name.getOrElse(Option(dir.toAbsolutePath.normalize.getFileName).fold("rana-worker")(_.toString))
      .toLowerCase(java.util.Locale.ROOT).replaceAll("[^a-z0-9-]", "-")
    if !Files.exists(toml) then
      Files.writeString(toml,
        s"""name = "$workerName"
           |main = "worker.mjs"
           |compatibility_date = "2026-12-01"
           |# program.bin is read as bytes; the .wasm files are modules that Cloudflare compiles (CompiledWasm)
           |rules = [{ type = "Data", globs = ["**/*.bin"], fallthrough = true }]
           |""".stripMargin)
    Main.err(s"rana bundle: wrote $out (program.bin ${bytes.length} bytes${if modules.isEmpty then "" else s", ${modules.size} extern modules"}); deploy it with `npx wrangler deploy` in that folder")
    0

  private def workerMjs(files: List[String], imports: String): String =
    s"""// Made by rana bundle --target workers (Rana ${Driver.version}) from ${files.map(f => Path.of(f).getFileName).mkString(", ")}.
       |// The checked program (program.bin) is read once, when the Worker starts; each request runs its entry.
       |import { modules } from "./host.mjs";
       |import * as rana from "./rana_worker.js";
       |import program from "./program.bin";
       |$imports
       |rana.workerLoad(new Uint8Array(program), (s) => console.log(s), (s) => console.error(s));
       |
       |// statuses whose responses have no body
       |const noBody = new Set([204, 205, 304]);
       |
       |export default {
       |  async fetch(request) {
       |    const u = new URL(request.url);
       |    const body = new Uint8Array(await request.arrayBuffer());
       |    try {
       |      const r = await rana.workerHandle(request.method, u.pathname + u.search, [...request.headers], body);
       |      return new Response(noBody.has(r.status) || request.method === "HEAD" ? null : r.body, { status: r.status, headers: r.headers });
       |    } catch (e) {
       |      console.error(String(e));
       |      return new Response("Internal Server Error\\n", { status: 500, headers: { "content-type": "text/plain; charset=utf-8" } });
       |    }
       |  },
       |};
       |""".stripMargin
