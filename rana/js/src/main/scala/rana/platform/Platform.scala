package rana.platform

import scala.scalajs.js
import scala.scalajs.js.typedarray.Uint8Array

/** The platform layer of the browser build (Scala.js, WebAssembly): the only place that touches JavaScript. */
object Platform:
  val name = "js"

  type Big = js.BigInt

  object big extends BigOps[js.BigInt]:
    private val zeroB = js.BigInt(0)
    private val minL = js.BigInt("-9223372036854775807")
    private val maxL = js.BigInt("9223372036854775807")
    def ofLong(v: Long) = js.BigInt(v.toString)
    def parse(s: String) = js.BigInt(s)
    val one = js.BigInt(1)
    def add(a: Big, b: Big) = a + b
    def sub(a: Big, b: Big) = a - b
    def mul(a: Big, b: Big) = a * b
    def quot(a: Big, b: Big) = a / b
    def rem(a: Big, b: Big) = a % b
    def neg(a: Big) = -a
    def gcd(a0: Big, b0: Big) =
      var a = if a0 < zeroB then -a0 else a0
      var b = if b0 < zeroB then -b0 else b0
      while b != zeroB do { val t = a % b; a = b; b = t }
      a
    def compare(a: Big, b: Big) = if a < b then -1 else if a > b then 1 else 0
    def signum(a: Big) = compare(a, zeroB)
    def isOne(a: Big) = a == one
    def fitsLong(a: Big) = a >= minL && a <= maxL
    def toLong(a: Big) = a.toString().toLong
    def show(a: Big) = a.toString()
    def pow10(k: Int) = js.BigInt(10) ** js.BigInt(k)

  /** output goes to functions the page (or Node.js) sets; by default console */
  var outFn: js.Function1[String, Unit] = (s: String) => js.Dynamic.global.process.stdout.write(s)
  var errFn: js.Function1[String, Unit] = (s: String) => js.Dynamic.global.process.stderr.write(s)
  def stdout(s: String): Unit = outFn(s)
  def stderr(s: String): Unit = errFn(s)
  def flush(): Unit = ()

  private def fromPromise[A](p: js.Promise[A]): Async[A] = new Async[A]:
    def now = None
    def onDone(ok: A => Unit, fail: String => Unit): Unit =
      p.`then`[Unit]((a: A) => ok(a), js.defined((e: Any) => fail(String.valueOf(e))))

  /** HTTP GET with fetch: the machine stops and continues when the Promise settles */
  def httpGet(url: String): Async[Either[String, String]] =
    val p = js.Dynamic.global.fetch(url).asInstanceOf[js.Promise[js.Dynamic]]
      .`then`[Either[String, String]]({ (res: js.Dynamic) =>
        if res.ok.asInstanceOf[Boolean] then
          res.text().asInstanceOf[js.Promise[String]].`then`[Either[String, String]]((t: String) => Right(t)): js.Thenable[Either[String, String]] | Either[String, String]
        else Left(s"HTTP ${res.status} from $url"): js.Thenable[Either[String, String]] | Either[String, String]
      }, js.defined((e: Any) => (Left(s"$url: $e"): js.Thenable[Either[String, String]] | Either[String, String])))
    fromPromise(p)

  def sleep(ms: Long): Async[Unit] =
    fromPromise(new js.Promise[Unit]((resolve, _) => scala.scalajs.js.timers.setTimeout(ms.toDouble)(resolve(()))))

  /** wasm extensions run on the host's WebAssembly (synchronous compile; fine for small modules and in Node.js) */
  def wasmLoad(bytes: Array[Byte]): WasmInstance = new WasmInstance:
    private val u8 = new Uint8Array(bytes.length)
    bytes.indices.foreach(i => u8(i) = (bytes(i) & 0xff).toShort)
    private val module = js.Dynamic.newInstance(js.Dynamic.global.WebAssembly.Module)(u8)
    private val inst = js.Dynamic.newInstance(js.Dynamic.global.WebAssembly.Instance)(module, js.Dynamic.literal())
    private val ex = inst.exports
    def exports: Seq[String] = js.Object.keys(ex.asInstanceOf[js.Object]).toSeq
    def call(fname: String, args: Array[Byte]): Array[Byte] =
      val p = ex.alloc(args.length).asInstanceOf[Int]
      def mem = new Uint8Array(ex.memory.buffer.asInstanceOf[js.typedarray.ArrayBuffer])
      var i = 0
      while i < args.length do { mem(p + i) = (args(i) & 0xff).toShort; i += 1 }
      val r = ex.applyDynamic(fname)(p, args.length).asInstanceOf[Int]
      val m = mem
      def i32(o: Int) = (m(o) | (m(o + 1) << 8) | (m(o + 2) << 16) | (m(o + 3) << 24))
      val pos = i32(r)
      val len = i32(r + 4)
      Array.tabulate(len)(k => m(pos + k).toByte)

  // the browser build has no files: a program is the sources given to it
  def readBytes(path: String): Array[Byte] = throw new java.io.IOException(s"cannot read $path in the browser")
  def dirOf(path: String): String = "."
  def isDir(path: String): Boolean = false
  def join(dir: String, rel: String): String = rel
  def realPath(path: String): String = path
  def rnclFiles(dir: String): List[String] = Nil
