package rana.platform

import java.math.BigInteger

/** The platform layer of the JVM build: the only place that touches the JVM's environment. */
object Platform:
  val name = "jvm"

  type Big = BigInteger

  object big extends BigOps[BigInteger]:
    def ofLong(v: Long) = BigInteger.valueOf(v)
    def parse(s: String) = new BigInteger(s)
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

  private val out = new java.io.PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), false, "UTF-8")
  def stdout(s: String): Unit = out.print(s)
  def stderr(s: String): Unit = { out.flush(); System.err.print(s); System.err.flush() }
  def flush(): Unit = out.flush()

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

  def sleep(ms: Long): Async[Unit] =
    Thread.sleep(math.max(0L, ms))
    Async.ready(())

  /** wasm extensions run on Chicory (a wasm interpreter written in Java) */
  def wasmLoad(bytes: Array[Byte]): WasmInstance = new ChicoryInstance(bytes)

  def readFile(path: String): String = new String(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path)), "UTF-8")
  def readBytes(path: String): Array[Byte] = java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path))

  /** the folder a path is in ("." for a bare name) */
  def dirOf(path: String): String = Option(java.nio.file.Paths.get(path).getParent).map(_.toString).getOrElse(".")
  def isDir(path: String): Boolean = java.nio.file.Files.isDirectory(java.nio.file.Paths.get(path))
  def join(dir: String, rel: String): String =
    val r = java.nio.file.Paths.get(rel)
    if r.isAbsolute then rel else java.nio.file.Paths.get(dir).resolve(r).normalize.toString
  def realPath(path: String): String =
    try java.nio.file.Paths.get(path).toRealPath().toString catch case _: java.io.IOException => path

  /** the .rncl files directly in a folder, except those starting with `_`, sorted by name */
  def rnclFiles(dir: String): List[String] =
    val d = java.io.File(dir)
    Option(d.listFiles()).map(_.toList).getOrElse(Nil)
      .filter(f => f.isFile && f.getName.endsWith(".rncl") && !f.getName.startsWith("_"))
      .map(_.getName).sorted.map(n => join(dir, n))
