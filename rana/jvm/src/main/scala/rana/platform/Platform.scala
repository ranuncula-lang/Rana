package rana.platform

import java.math.BigInteger

/** The platform layer of the JVM build: the only place that touches the JVM's environment. */
object Platform:
  val name = "jvm"

  type Big = BigInteger

  object big extends BigOps[BigInteger]:
    def ofLong(v: Long) = BigInteger.valueOf(v)
    def parseSmall(s: String) = new BigInteger(s)
    val one = BigInteger.ONE
    def add(a: Big, b: Big) = a.add(b)
    def sub(a: Big, b: Big) = a.subtract(b)
    def mul(a: Big, b: Big) = a.multiply(b)
    def quot(a: Big, b: Big) = a.divide(b)
    def rem(a: Big, b: Big) = a.remainder(b)
    def neg(a: Big) = a.negate()
    def gcd(a: Big, b: Big) = a.gcd(b)
    def compare(a: Big, b: Big) = a.compareTo(b)
    def signum(a: Big) = a.signum()
    def isOne(a: Big) = a == BigInteger.ONE || a.equals(BigInteger.ONE)
    def fitsLong(a: Big) = a.bitLength() < 64 && a.longValue() != Long.MinValue
    def toLong(a: Big) = a.longValue()
    def show(a: Big) = a.toString
    def pow10(k: Int) = BigInteger.TEN.pow(k)
    def pow(a: Big, k: Int) = a.pow(k)
    def shiftLeft(a: Big, k: Int) = a.shiftLeft(k)
    def shiftRight(a: Big, k: Int) = a.shiftRight(k)
    def lowestSetBit(a: Big) = a.getLowestSetBit
    def bitLength(a: Big) = a.abs().bitLength()
    def toDouble(a: Big) = a.doubleValue()
    def ofDouble(d: Double) = new java.math.BigDecimal(d).toBigIntegerExact()
    def magnitudeLE(a: Big) =
      val be = a.abs().toByteArray.dropWhile(_ == 0)
      be.reverse
    def ofMagnitudeLE(bytes: Array[Byte]) = new BigInteger(1, bytes.reverse)

  /** when true (`rana serve`), write failures on stdout/stderr are ignored so the server continues */
  @volatile var ignoreWriteErrors: Boolean = false
  private val outStream = new java.io.BufferedOutputStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), 8192)
  private val errStream = new java.io.FileOutputStream(java.io.FileDescriptor.err)
  private def isBrokenPipe(e: java.io.IOException): Boolean =
    val m = Option(e.getMessage).getOrElse("").toLowerCase(java.util.Locale.ROOT)
    m.contains("broken pipe") || m.contains("stream closed")
  private def failWrite(stream: String, e: java.io.IOException): Unit =
    if !ignoreWriteErrors then
      throw new rana.eval.OutputFailed(isBrokenPipe(e), stream, Option(e.getMessage).getOrElse(e.getClass.getSimpleName))
  def stdout(s: String): Unit = stdoutBytes(s.getBytes(java.nio.charset.StandardCharsets.UTF_8))
  def stderr(s: String): Unit = stderrBytes(s.getBytes(java.nio.charset.StandardCharsets.UTF_8))
  def flush(): Unit =
    try outStream.flush()
    catch case e: java.io.IOException => failWrite("standard output", e)
  /** bytes as they are (output of wasm extensions), in order with the text written before. Each write goes out at
    * once (one Io.print or Io.println is one write), as in 0.16.1: through a pipe, a line printed before a long
    * computation is seen before it ends, and is not lost when the run is stopped */
  def stdoutBytes(b: Array[Byte]): Unit =
    try { outStream.write(b, 0, b.length); outStream.flush() }
    catch case e: java.io.IOException => failWrite("standard output", e)
  def stderrBytes(b: Array[Byte]): Unit =
    flush()
    try { errStream.write(b, 0, b.length); errStream.flush() }
    catch case e: java.io.IOException => failWrite("standard error", e)

  private lazy val client = java.net.http.HttpClient.newBuilder()
    .followRedirects(java.net.http.HttpClient.Redirect.NORMAL)
    .connectTimeout(java.time.Duration.ofSeconds(20))
    .proxy(java.net.ProxySelector.getDefault()) // https.proxyHost etc., or none
    .build()

  /** HTTP(S) GET; the body as text. Certificates are verified by the JDK's trust store. */
  def httpGet(url: String): Async[Either[String, String]] =
    try
      val req = java.net.http.HttpRequest.newBuilder(java.net.URI.create(url)).GET().build()
      val res = client.send(req, java.net.http.HttpResponse.BodyHandlers.ofString())
      if res.statusCode() / 100 == 2 then Async.ready(Right(res.body()))
      else Async.ready(Left(s"HTTP ${res.statusCode()} from $url"))
    catch case e: Exception => Async.ready(Left(s"$url: ${e.getClass.getSimpleName}: ${e.getMessage}"))

  /** the client of Http.send: redirects are followed here (to count them), certificates verified by the JDK */
  private lazy val sendClient = java.net.http.HttpClient.newBuilder()
    .followRedirects(java.net.http.HttpClient.Redirect.NEVER)
    .connectTimeout(java.time.Duration.ofSeconds(30))
    .proxy(java.net.ProxySelector.getDefault())
    .build()

  /** the time Http.send may take, from connecting to the end of the body, over all redirects (A72-3; the tests
    * shorten it with RANA_HTTP_TIMEOUT_MS) */
  private def sendTimeoutMs: Long =
    Option(System.getenv("RANA_HTTP_TIMEOUT_MS")).flatMap(_.toLongOption).filter(_ > 0).getOrElse(30000L)

  /** headers the client sets itself; given ones are left out */
  private val restrictedHeaders = Set("connection", "content-length", "expect", "host", "upgrade")
  /** headers dropped when a redirect crosses origins (scheme, host or port) */
  private val sensitiveHeaders = Set("authorization", "cookie", "proxy-authorization")

  /** Http.send (A72-3): the status, the headers and the body, or the text of NetworkError. Statuses 4xx and 5xx are
    * responses. Redirects (301, 302, 303, 307, 308 with Location) are followed up to 20 times; 303, and 301 and 302
    * of a POST, continue as GET without a body, as browsers do. */
  def httpSend(method: String, url: String, headers: List[(String, String)], body: Array[Byte])
      : Async[Either[String, (Int, List[(String, String)], Array[Byte])]] =
    import scala.jdk.CollectionConverters.*
    val deadline = System.nanoTime() + sendTimeoutMs * 1000000L
    def originOf(uri: java.net.URI): (String, String, Int) =
      val s = Option(uri.getScheme).map(_.toLowerCase(java.util.Locale.ROOT)).getOrElse("")
      val h = Option(uri.getHost).map(_.toLowerCase(java.util.Locale.ROOT)).getOrElse("")
      val p = uri.getPort match
        case -1 => if s == "https" then 443 else if s == "http" then 80 else -1
        case k => k
      (s, h, p)
    def once(m: String, u: java.net.URI, hs: List[(String, String)], b: Array[Byte]): java.net.http.HttpResponse[Array[Byte]] =
      val pub =
        if b.isEmpty then java.net.http.HttpRequest.BodyPublishers.noBody()
        else java.net.http.HttpRequest.BodyPublishers.ofByteArray(b)
      val rb = java.net.http.HttpRequest.newBuilder(u).method(m, pub)
      hs.foreach((k, v) => if !restrictedHeaders(k.toLowerCase(java.util.Locale.ROOT)) then rb.header(k, v))
      val left = (deadline - System.nanoTime()) / 1000000L
      if left <= 0 then throw new java.util.concurrent.TimeoutException
      val f = sendClient.sendAsync(rb.build(), java.net.http.HttpResponse.BodyHandlers.ofByteArray())
      try f.get(left, java.util.concurrent.TimeUnit.MILLISECONDS)
      catch case e: java.util.concurrent.TimeoutException => { f.cancel(true); throw e }
    def describe(e: Throwable): String =
      val c = e match
        case x: java.util.concurrent.ExecutionException if x.getCause != null => x.getCause
        case x => x
      c match
        case _: java.util.concurrent.TimeoutException | _: java.net.http.HttpTimeoutException => "timeout"
        case x: java.net.ConnectException => s"$url: cannot connect" + Option(x.getMessage).filter(_.nonEmpty).fold("")(": " + _)
        case x: java.nio.channels.UnresolvedAddressException => s"$url: the host name cannot be resolved"
        case x: java.net.UnknownHostException => s"$url: the host name cannot be resolved"
        case x: javax.net.ssl.SSLException => s"$url: TLS: ${x.getMessage}"
        case x: IllegalArgumentException => s"$url: ${x.getMessage}"
        case x => s"$url: ${x.getClass.getSimpleName}" + Option(x.getMessage).filter(_.nonEmpty).fold("")(": " + _)
    try
      var u = java.net.URI.create(url)
      if u.getScheme == null || !Set("http", "https")(u.getScheme.toLowerCase(java.util.Locale.ROOT)) then
        Async.ready(Left(s"$url: not an http or https URL"))
      else
        var m = method
        var curHeaders = headers
        var b = body
        var res = once(m, u, curHeaders, b)
        var redirects = 0
        def location = res.headers().firstValue("location").orElse(null)
        while Set(301, 302, 303, 307, 308)(res.statusCode()) && location != null do
          if redirects == 20 then throw new java.io.IOException("more than 20 redirects")
          redirects += 1
          val nextU = u.resolve(location)
          if originOf(nextU) != originOf(u) then
            curHeaders = curHeaders.filterNot((k, _) => sensitiveHeaders(k.toLowerCase(java.util.Locale.ROOT)))
          u = nextU
          if res.statusCode() == 303 && m != "HEAD" || (res.statusCode() == 301 || res.statusCode() == 302) && m == "POST" then
            m = "GET"; b = Array()
          res = once(m, u, curHeaders, b)
        val hs = res.headers().map().asScala.toList.filter(!_._1.startsWith(":"))
          .flatMap((k, vs) => vs.asScala.map(v => (k.toLowerCase(java.util.Locale.ROOT), v)))
        Async.ready(Right((res.statusCode(), hs, res.body())))
    catch
      case e: java.io.IOException if e.getMessage == "more than 20 redirects" => Async.ready(Left(s"$url: more than 20 redirects"))
      case e: Exception => Async.ready(Left(describe(e)))

  def sleep(ms: Long): Async[Unit] =
    Thread.sleep(math.max(0L, ms))
    Async.ready(())

  /** wasm extensions run on Chicory (a wasm interpreter written in Java) */
  def wasmLoadStd(name: String, bytes: => Array[Byte]): Either[String, WasmInstance] =
    if name == "stdext/regex" && StdRegex.factory.isDefined then
      try Right(new ChicoryInstance(bytes, machine = StdRegex.factory))
      catch case e: Exception => Left(Option(e.getMessage).getOrElse(e.getClass.getSimpleName))
    else wasmLoad(bytes)

  /** running as a native image (GraalVM Native Image): no classes can be defined at run time */
  val isNative: Boolean = System.getProperty("org.graalvm.nativeimage.imagecode") == "runtime"

  /** the lib folder of the bundle of the native version: bin/rana is the executable (symbolic links followed), and
    * lib/ beside bin/ holds the Worker runtime (lib/workers) and may hold prelude.snap. The JVM version's launcher
    * names these with system properties instead. None if there is no such folder. */
  lazy val bundleLib: Option[java.nio.file.Path] =
    if !isNative then None
    else
      try
        val exe = java.nio.file.Paths.get(ProcessHandle.current().info().command().orElseThrow()).toRealPath()
        Option(exe.getParent).flatMap(b => Option(b.getParent)).map(_.resolve("lib")).filter(java.nio.file.Files.isDirectory(_))
      catch case _: Exception => None

  /** the name of this host in messages about what it cannot do */
  var hostName: String = "this version"

  def wasmLoad(bytes: Array[Byte]): Either[String, WasmInstance] =
    try Right(new ChicoryInstance(bytes))
    catch case e: Exception => Left(Option(e.getMessage).getOrElse(e.getClass.getSimpleName))

  def readFile(path: String): String = new String(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path)), "UTF-8")
  def readBytes(path: String): Array[Byte] = java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path))

  /** the folder a path is in ("." for a bare name) */
  def dirOf(path: String): String = Option(java.nio.file.Paths.get(path).getParent).map(_.toString).getOrElse(".")
  def isDir(path: String): Boolean = try java.nio.file.Files.isDirectory(java.nio.file.Paths.get(path)) catch case _: Exception => false
  def join(dir: String, rel: String): String =
    val isAbs = try java.nio.file.Paths.get(rel).isAbsolute catch case _: java.nio.file.InvalidPathException => false
    // as OCaml's Filename.concat: no normalization, so `..` stays in the names shown
    if isAbs then rel else if dir.endsWith("/") then dir + rel else dir + "/" + rel
  /** the snapshot of the checked prelude (made at build time by rana.GenPrelude): the file that the system property
    * rana.snapshot names (the launchers of dist/ point to a copy beside the jars: reading a file is faster at
    * startup than reading a resource of a jar), else lib/prelude.snap of the native version's bundle (bundleLib), else
    * the resource (in the jar, or in the native image) */
  def preludeSnapshot(): Option[Array[Byte]] =
    val file = Option(System.getProperty("rana.snapshot")).map(java.nio.file.Paths.get(_))
      .orElse(bundleLib.map(_.resolve("prelude.snap")))
    file.filter(java.nio.file.Files.isRegularFile(_)) match
      case Some(f) => Some(java.nio.file.Files.readAllBytes(f))
      case None =>
        Option(getClass.getResourceAsStream("/rana/prelude.snap")).map { in =>
          try in.readAllBytes() finally in.close()
        }
  private val maxModuleBytes = 64L * 1024 * 1024
  def readModule(path: String): Either[SysErr, Array[Byte]] = attempt {
    val pt = p(path)
    if !java.nio.file.Files.isRegularFile(pt) then
      throw new java.io.IOException("not a regular file")
    val sz = java.nio.file.Files.size(pt)
    if sz > maxModuleBytes then
      throw new java.io.IOException("module file exceeds 64MB")
    val in = java.nio.file.Files.newInputStream(pt)
    try
      val out = new java.io.ByteArrayOutputStream(math.min(sz, 1024 * 1024).toInt)
      val buf = new Array[Byte](8192)
      var total = 0L
      var n = in.read(buf)
      while n >= 0 do
        total += n
        if total > maxModuleBytes then throw new java.io.IOException("module file exceeds 64MB")
        out.write(buf, 0, n)
        n = in.read(buf)
      out.toByteArray
    finally in.close()
  }
  def realPath(path: String): String =
    try java.nio.file.Paths.get(path).toRealPath().toString catch case _: java.io.IOException => path

  /** the .rana files directly in a folder, except those starting with `_`, sorted by name */
  def sourceFiles(dir: String): List[String] = filesEnding(dir, ".rana")

  /** the sources with the extension of 0.14 and before, which are not read (W0017) */
  def oldSourceFiles(dir: String): List[String] = filesEnding(dir, ".rncl")

  private def filesEnding(dir: String, ext: String): List[String] =
    val d = java.io.File(dir)
    Option(d.listFiles()).map(_.toList).getOrElse(Nil)
      .filter(f => f.isFile && f.getName.endsWith(ext) && !f.getName.startsWith("_"))
      .map(_.getName).sorted.map(n => join(dir, n))

  // ---- host operations of Io (reference "Io and input/output") ----
  private val stdin = new java.io.BufferedInputStream(System.in)
  /** standard input as Rana reads it (WASI fd_read of extensions reads the same stream, after Rana's buffer) */
  def stdinStream: java.io.InputStream = new java.io.InputStream:
    def read(): Int = { flush(); stdin.read() }
    override def read(b: Array[Byte], off: Int, len: Int): Int = { flush(); stdin.read(b, off, len) }
    override def available(): Int = stdin.available()
  /** one line including its \n, or None at the end of input */
  def readLine(): Option[Array[Byte]] =
    flush()
    val b = new java.io.ByteArrayOutputStream
    var c = stdin.read()
    if c < 0 then return None
    while c >= 0 && c != '\n' do { b.write(c); c = stdin.read() }
    if c == '\n' then b.write(c)
    Some(b.toByteArray)
  def readAllBytes(): Array[Byte] = { flush(); stdin.readAllBytes() }

  private def p(s: String) = java.nio.file.Paths.get(s)
  private def err(e: Throwable): SysErr = e match
    case _: java.nio.file.NoSuchFileException | _: java.io.FileNotFoundException | _: java.nio.file.NotDirectoryException => SysErr.NotFound
    case _: java.nio.file.AccessDeniedException => SysErr.Denied
    case e: java.nio.file.FileSystemException => SysErr.Other(Option(e.getReason).map(r => s"${e.getFile}: $r").getOrElse(e.toString))
    case e => SysErr.Other(String.valueOf(e.getMessage))
  private def attempt[A](f: => A): Either[SysErr, A] =
    try Right(f)
    catch
      case e: java.nio.file.InvalidPathException => Left(SysErr.Other(s"${e.getInput}: not a valid name"))
      case e: Exception => Left(err(e))
  private def isDirP(path: String) = try java.nio.file.Files.isDirectory(p(path)) catch case _: Exception => false

  def readFileBytes(path: String): Either[SysErr, Array[Byte]] = attempt(java.nio.file.Files.readAllBytes(p(path)))
  def writeFileBytes(path: String, b: Array[Byte]): Either[SysErr, Unit] = attempt { java.nio.file.Files.write(p(path), b); () }
  /** the names in a folder, and whether each is valid UTF-8 */
  private def namesIn(path: String): Either[SysErr, List[(String, Boolean)]] =
    if exists(path) && !isDirP(path) then Left(SysErr.Other(path + ": not a folder"))
    else attempt {
      val s = java.nio.file.Files.list(p(path))
      try s.toArray.toList.map(x => x.asInstanceOf[java.nio.file.Path].getFileName.toString) finally s.close()
    }.map { names =>
      // the JVM decodes names lossily: a name that is not valid UTF-8 does not name the file once encoded again
      val nofollow = java.nio.file.LinkOption.NOFOLLOW_LINKS
      names.map { n =>
        val ok = try java.nio.file.Files.exists(p(path).resolve(n), nofollow) catch case _: java.nio.file.InvalidPathException => false
        (n, ok)
      }
    }
  def listDir(path: String): Either[SysErr, List[String]] =
    namesIn(path).flatMap { ns =>
      if ns.forall(_._2) then Right(ns.map(_._1)) else Left(SysErr.Other(path + ": contains a name that is not valid UTF-8"))
    }
  /** for Io.glob: the names that are valid UTF-8 (the others are left out, as in the OCaml rana) */
  def globNames(path: String): Option[List[String]] = namesIn(path).toOption.map(_.collect { case (n, true) => n })
  def removeFile(path: String): Either[SysErr, Unit] =
    if isDirP(path) then Left(SysErr.Other(path + ": is a folder (io.remove-file only removes files)"))
    else attempt(java.nio.file.Files.delete(p(path)))
  def makeDir(path: String): Either[SysErr, Unit] =
    try { java.nio.file.Files.createDirectory(p(path)); Right(()) }
    catch
      case _: java.nio.file.FileAlreadyExistsException =>
        if isDirP(path) then Right(()) else Left(SysErr.Other(path + ": a file with the same name exists"))
      case e: Exception => Left(err(e))
  def exists(path: String): Boolean = try java.nio.file.Files.exists(p(path)) catch case _: Exception => false
  def isFile(path: String): Boolean = try java.nio.file.Files.isRegularFile(p(path)) catch case _: Exception => false
  def isLink(path: String): Boolean = try java.nio.file.Files.isSymbolicLink(p(path)) catch case _: Exception => false
  def currentDir(): String = System.getProperty("user.dir")
  def realPathOf(path: String): Either[SysErr, String] =
    attempt(p(path).toRealPath().toString).flatMap { r =>
      // as in listDir: a lossily decoded name does not name the file
      if java.nio.file.Files.exists(p(r), java.nio.file.LinkOption.NOFOLLOW_LINKS) then Right(r)
      else Left(SysErr.Other(path + ": contains a name that is not valid UTF-8"))
    }
  /** environment variables whose name and value are valid UTF-8. The JVM decodes the environment lossily, so on
    * Linux the raw bytes are read from /proc/self/environ (the JVM cannot change its environment) */
  private def rawEnv: List[(String, String)] =
    val raw =
      try Some(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get("/proc/self/environ")))
      catch case _: Exception => None
    raw match
      case Some(bytes) =>
        val dec = java.nio.charset.StandardCharsets.UTF_8.newDecoder()
        def strict(b: Array[Byte]): Option[String] =
          try Some(dec.decode(java.nio.ByteBuffer.wrap(b)).toString) catch case _: java.nio.charset.CharacterCodingException => None
        val entries = scala.collection.mutable.ListBuffer[(String, String)]()
        var start = 0
        for i <- 0 to bytes.length do
          if i == bytes.length || bytes(i) == 0 then
            if i > start then
              strict(java.util.Arrays.copyOfRange(bytes, start, i)).foreach { kv =>
                val k = kv.indexOf('=')
                if k > 0 then entries += ((kv.substring(0, k), kv.substring(k + 1)))
              }
            start = i + 1
        entries.toList
      case None =>
        import scala.jdk.CollectionConverters.*
        System.getenv().asScala.toList
  /** the launcher starts the JVM with LC_ALL=C.UTF-8 when the locale is not UTF-8 (the JVM would decode file names
    * as ASCII), and keeps the value LC_ALL had in RANA_SAVED_LC_ALL ("" if unset, "=value" if set). The program,
    * its child processes and extensions see the environment as it was. */
  private val savedLcAll = "RANA_SAVED_LC_ALL"
  private def restore(kvs: List[(String, String)]): List[(String, String)] =
    kvs.find(_._1 == savedLcAll) match
      case None => kvs
      case Some((_, saved)) =>
        val rest = kvs.filter(kv => kv._1 != savedLcAll && kv._1 != "LC_ALL")
        if saved.startsWith("=") then rest :+ ("LC_ALL" -> saved.substring(1)) else rest
  private lazy val env: List[(String, String)] = restore(rawEnv)
  def getenv(name: String): Option[String] = env.find(_._1 == name).map(_._2)
  def environment(): List[(String, String)] = env
  /** bytes of the heap in use (-1 if unknown) */
  def heapUsed(): Long = { val r = java.lang.Runtime.getRuntime; r.totalMemory() - r.freeMemory() }
  val canCollect = true
  /** whether the heap in use after a collection is over `limit` (called when the heap in use, garbage included, is
    * over it). Machines over the limit (several requests of `rana serve` at once) share one collection: one made
    * recently (half a second ago, or four times as long as it took) gives its answer again, so that they do not
    * collect one after another and stop every thread. Within that time a result near the limit (nine tenths) counts
    * as over, and a heap filled a quarter of the way from the limit to the heap's own limit is collected at once:
    * otherwise a program whose memory grows would fill the heap before the next check, and the collections the
    * JVM then makes stop every request for seconds (0.16.2, adversarial 4 and 5) */
  def overLimitAfterCollect(limit: Long): Boolean = collectLock.synchronized {
    val now = System.nanoTime()
    val max = java.lang.Runtime.getRuntime.maxMemory()
    val filling = max > limit && max != Long.MaxValue && heapUsed() > limit + (max - limit) / 4
    if stale || filling || now - lastCollect > math.max(500000000L, lastTook * 4) then
      stale = false
      System.gc()
      lastUsed = heapUsed()
      lastCollect = System.nanoTime()
      lastTook = lastCollect - now
      lastUsed > limit
    else lastUsed > limit / 10 * 9
  }
  /** the result of the last collection no longer stands: rana serve has dropped an instance (one that failed, with
    * the memory it held), so the next check collects again. Otherwise a light request after a heavy one that ended
    * with R0001 would be measured with the heavy one's memory and fail too (0.16.2, adversarial) */
  def forgetCollect(): Unit = collectLock.synchronized { stale = true }
  private object collectLock
  @volatile private var stale = false
  private var lastCollect = Long.MinValue / 2
  private var lastTook = 0L
  private var lastUsed = 0L
  /** the default memory limit: half of the physical memory (as the OCaml rana), but no more than half of the most the
    * heap may grow to. Near the heap's limit the collector takes all the time (and every request of `rana serve`
    * with it) before R0001 or the timeout can stop a program that keeps memory (0.16.2, adversarial 4 and 5); with
    * half of the heap free it does not. The heap is a quarter of the memory (the JVM's default, and
    * -R:MaximumHeapSizePercent=25 in the native version), so the limit is an eighth of the memory. */
  def defaultMaxMemory(): Long =
    val half =
      try
        val l = scala.io.Source.fromFile("/proc/meminfo").getLines().find(_.startsWith("MemTotal:"))
        l.map(x => x.substring(9).trim.split("\\s+")(0).toLong * 1024 / 2).getOrElse(4L << 30)
      catch case _: Exception => 4L << 30
    val heap = java.lang.Runtime.getRuntime.maxMemory()
    if heap <= 0 || heap == Long.MaxValue then half else math.min(half, heap / 2)
  def nowMs(): Double = System.currentTimeMillis().toDouble
  /** Io.utc-offset (A77-8): the offset of the default time zone now, in minutes */
  def utcOffsetMinutes(): Int =
    Math.floorDiv(java.time.ZoneId.systemDefault().getRules.getOffset(java.time.Instant.now()).getTotalSeconds, 60)
  def monotonicNs(): Long = System.nanoTime()
  def randomBytes(n: Int): Array[Byte] = { val b = new Array[Byte](n); new java.security.SecureRandom().nextBytes(b); b }
  def globSupported: Boolean = true
  /** start a program, give it input, wait: exit code, standard output, standard error */
  def runProgram(prog: String, args: List[String], input: String): Either[SysErr, (Int, String, String)] =
    attempt {
      val pb = new ProcessBuilder((prog :: args)*)
      Option(System.getenv(savedLcAll)).foreach { saved =>
        val e = pb.environment()
        e.remove(savedLcAll)
        if saved.startsWith("=") then e.put("LC_ALL", saved.substring(1)) else e.remove("LC_ALL")
      }
      val pr = pb.start()
      val in = pr.getOutputStream
      val outF = java.util.concurrent.CompletableFuture.supplyAsync(() => pr.getInputStream.readAllBytes())
      val errF = java.util.concurrent.CompletableFuture.supplyAsync(() => pr.getErrorStream.readAllBytes())
      in.write(input.getBytes("UTF-8")); in.close()
      val code = pr.waitFor()
      (code, new String(outF.get(), "UTF-8"), new String(errF.get(), "UTF-8"))
    }
