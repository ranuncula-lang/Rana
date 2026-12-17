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

  /** grapheme clusters (java.text.BreakIterator) */
  def graphemes(s: String): Array[String] =
    val it = java.text.BreakIterator.getCharacterInstance(java.util.Locale.ROOT)
    it.setText(s)
    val out = scala.collection.mutable.ArrayBuffer[String]()
    var start = it.first()
    var end = it.next()
    while end != java.text.BreakIterator.DONE do
      out += s.substring(start, end)
      start = end
      end = it.next()
    out.toArray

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
