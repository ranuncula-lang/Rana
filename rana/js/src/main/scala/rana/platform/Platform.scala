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
    def parseSmall(s: String) = js.BigInt(s)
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
    def pow(a: Big, k: Int) = a ** js.BigInt(k)
    def shiftLeft(a: Big, k: Int) = if k >= 0 then a << js.BigInt(k) else a >> js.BigInt(-k)
    def shiftRight(a: Big, k: Int) = if k >= 0 then a >> js.BigInt(k) else a << js.BigInt(-k)
    def lowestSetBit(a: Big) =
      val x = if a < zeroB then -a else a
      if x == zeroB then -1 else (x & (-x)).toString(2).length - 1
    def bitLength(a: Big) = { val x = if a < zeroB then -a else a; if x == zeroB then 0 else x.toString(2).length }
    def toDouble(a: Big) = js.Dynamic.global.Number(a).asInstanceOf[Double]
    def ofDouble(d: Double) = js.BigInt(d)
    def magnitudeLE(a: Big) =
      var x = if a < zeroB then -a else a
      val out = scala.collection.mutable.ArrayBuffer[Byte]()
      val b256 = js.BigInt(256)
      while x != zeroB do { out += (x % b256).toString().toInt.toByte; x = x / b256 }
      out.toArray
    def ofMagnitudeLE(bytes: Array[Byte]) =
      var x = zeroB
      var i = bytes.length - 1
      while i >= 0 do { x = x * js.BigInt(256) + js.BigInt(bytes(i) & 0xff); i -= 1 }
      x

  /** output goes to functions the page (or Node.js) sets; by default console */
  var outFn: js.Function1[String, Unit] = (s: String) => js.Dynamic.global.process.stdout.write(s)
  var errFn: js.Function1[String, Unit] = (s: String) => js.Dynamic.global.process.stderr.write(s)
  def stdout(s: String): Unit = outFn(s)
  def stderr(s: String): Unit = errFn(s)
  def flush(): Unit = ()
  def stdoutBytes(b: Array[Byte]): Unit = stdout(rana.text.TextFns.decodeLossy(b))
  def stderrBytes(b: Array[Byte]): Unit = stderr(rana.text.TextFns.decodeLossy(b))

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

  /** the name of this host in messages about what it cannot do (Workers sets it) */
  var hostName: String = "the browser version"

  /** Http.send with fetch (A72-4): the status, the headers and the body, or the text of NetworkError. Redirects are
    * the host's (fetch follows them). A browser gives no reason for a failed fetch, so the text says what is
    * likely. */
  def httpSend(method: String, url: String, headers: List[(String, String)], body: Array[Byte])
      : Async[Either[String, (Int, List[(String, String)], Array[Byte])]] =
    type R = Either[String, (Int, List[(String, String)], Array[Byte])]
    try
      val init = js.Dynamic.literal(method = method, redirect = "follow",
        headers = js.Array(headers.map((k, v) => js.Array(k, v))*))
      if body.nonEmpty && method != "GET" && method != "HEAD" then init.body = toU8(body)
      val p = js.Dynamic.global.fetch(url, init).asInstanceOf[js.Promise[js.Dynamic]]
        .`then`[R]({ (res: js.Dynamic) =>
          val hs = scala.collection.mutable.ListBuffer[(String, String)]()
          res.headers.forEach((v: String, k: String) => { hs += ((k, v)); () })
          res.arrayBuffer().asInstanceOf[js.Promise[js.typedarray.ArrayBuffer]].`then`[R]((ab: js.typedarray.ArrayBuffer) =>
            val u = new Uint8Array(ab)
            Right((res.status.asInstanceOf[Int], hs.toList, Array.tabulate(u.length)(i => u(i).toByte)))): js.Thenable[R] | R
        }, js.defined((e: Any) => (Left(fetchFailure(url, e)): js.Thenable[R] | R)))
      fromPromise(p)
    catch case js.JavaScriptException(e) => Async.ready(Left(fetchFailure(url, e)))

  private def fetchFailure(url: String, e: Any): String =
    val why = e match
      case d: js.Object if !js.isUndefined(d.asInstanceOf[js.Dynamic].message) => d.asInstanceOf[js.Dynamic].message.toString
      case x => String.valueOf(x)
    s"$url: the request failed ($why); the server may be unreachable, or may not allow requests from this page (CORS)"

  def sleep(ms: Long): Async[Unit] =
    fromPromise(new js.Promise[Unit]((resolve, _) => scala.scalajs.js.timers.setTimeout(ms.toDouble)(resolve(()))))

  /** wasm extensions run on the host's WebAssembly (synchronous compile; fine for small modules and in Node.js).
    * As in the OCaml browser build, modules with imports (WASI and others) are refused at load time. */
  /** a standard extension: the module the host compiled if it gave one (Workers cannot compile bytes) */
  def wasmLoadStd(name: String, bytes: => Array[Byte]): Either[String, WasmInstance] =
    WasmJs.hostModule(name) match
      case Some(r) => fromLoad(r)
      case None => wasmLoad(bytes)

  def wasmLoad(bytes: Array[Byte]): Either[String, WasmInstance] = fromLoad(WasmJs.load(toU8(bytes)))

  private def fromLoad(r: js.Array[Any]): Either[String, WasmInstance] =
    if r(0).asInstanceOf[Int] == 1 then Left(r(1).asInstanceOf[String])
    else
      val imports = r(2).asInstanceOf[js.Array[js.Array[String]]].toSeq.map(p => (p(0), p(1)))
      val exports = r(3).asInstanceOf[js.Array[String]].toSeq
      imports.headOption match
        case Some((mn, n)) => Left(s"the browser version cannot use modules with imports such as WASI (import: $mn.$n)")
        case None => Right(new JsWasm(r(1), imports, exports))

  private def toU8(bytes: Array[Byte]): Uint8Array =
    val u8 = new Uint8Array(bytes.length)
    bytes.indices.foreach(i => u8(i) = (bytes(i) & 0xff).toShort)
    u8

  private final class JsWasm(modl: Any, val imports: Seq[(String, String)], val exports: Seq[String]) extends WasmInstance:
    private val shared = js.Dynamic.literal(inst = null)
    def setWasi(args: Seq[String], env: Seq[String], out: Array[Byte] => Unit, err: Array[Byte] => Unit): Unit = ()
    def abiVersion: WasmAbi =
      val r = WasmJs.abi(modl)
      r(0).asInstanceOf[Int] match
        case 0 => WasmAbi.Version(r(1).asInstanceOf[Double].toInt)
        case 1 => WasmAbi.Missing
        case _ => WasmAbi.Trap(r(1).asInstanceOf[String])
    def call(fname: String, args: Array[Byte], io: Boolean): WasmOutcome =
      val r = WasmJs.call(modl, fname, toU8(args), io, shared)
      if r(0).asInstanceOf[Int] == 1 then WasmOutcome.Trap(r(1).asInstanceOf[String])
      else
        val u = r(1).asInstanceOf[Uint8Array]
        WasmOutcome.Done(Array.tabulate(u.length)(k => u(k).toByte))

  // the browser build has no files: a program is the sources given to it
  def readBytes(path: String): Array[Byte] = throw new java.io.IOException(s"cannot read $path in the browser")
  def dirOf(path: String): String = "."
  def isDir(path: String): Boolean = false
  /** as OCaml's Filename.concat (paths of `extern` start from ".", as in the OCaml browser build) */
  def join(dir: String, rel: String): String =
    if rel.startsWith("/") then rel else if dir.endsWith("/") then dir + rel else dir + "/" + rel

  /** module files given by the host (`provide`): the browser build reads no files */
  val provided = scala.collection.mutable.HashMap[String, Array[Byte]]()
  /** the snapshot of the checked prelude, compiled into the build as base64 (rana.PreludeSnap, made by sbt from
    * the JVM build's rana.GenPrelude) */
  def preludeSnapshot(): Option[Array[Byte]] = Some(java.util.Base64.getDecoder.decode(rana.PreludeSnap.base64))
  def readModule(path: String): Either[SysErr, Array[Byte]] =
    provided.get(path).toRight(SysErr.Other(s"$path: $hostName cannot read files"))
  def realPath(path: String): String = path
  def sourceFiles(dir: String): List[String] = Nil
  def oldSourceFiles(dir: String): List[String] = Nil

  // ---- host operations of Io: the browser build has no files, processes or standard input ----
  private def none[A](path: String): Either[SysErr, A] = Left(SysErr.Other(s"$path: not available in $hostName"))
  def readLine(): Option[Array[Byte]] = None
  def readAllBytes(): Array[Byte] = new Array[Byte](0)
  def readFileBytes(path: String): Either[SysErr, Array[Byte]] = none(path)
  def writeFileBytes(path: String, b: Array[Byte]): Either[SysErr, Unit] = none(path)
  def listDir(path: String): Either[SysErr, List[String]] = none(path)
  def globNames(path: String): Option[List[String]] = None
  def removeFile(path: String): Either[SysErr, Unit] = none(path)
  def makeDir(path: String): Either[SysErr, Unit] = none(path)
  def exists(path: String): Boolean = false
  def isFile(path: String): Boolean = false
  def isLink(path: String): Boolean = false
  def currentDir(): String = "/"
  def realPathOf(path: String): Either[SysErr, String] = none(path)
  def getenv(name: String): Option[String] = None
  def environment(): List[(String, String)] = Nil
  /** bytes of the JS heap in use (WasmGC objects are on it): process.memoryUsage().heapUsed on Node.js,
    * performance.memory.usedJSHeapSize on Chrome's main thread, -1 where neither exists (a Worker) */
  def heapUsed(): Long = heapFn().asInstanceOf[Double].toLong
  private lazy val heapFn = WasmJs.host("heap").getOrElse(js.eval("""(function () {
  const p = globalThis.process;
  if (p && p.memoryUsage) return p.memoryUsage().heapUsed;
  const m = globalThis.performance && globalThis.performance.memory;
  if (m && m.usedJSHeapSize) return m.usedJSHeapSize;
  return -1;
})""")).asInstanceOf[js.Function0[Any]]
  /** the heap cannot be collected on request: the limit must be exceeded several checks in a row */
  val canCollect = false
  def overLimitAfterCollect(limit: Long): Boolean = heapUsed() > limit
  def defaultMaxMemory(): Long = 0L
  def nowMs(): Double = js.Date.now()
  /** Io.utc-offset (A77-8): the browser's offset now, in minutes; Workers sets it to 0 */
  var fixedUtcOffset: Option[Int] = None
  def utcOffsetMinutes(): Int =
    fixedUtcOffset.getOrElse(Math.floor(-new js.Date().getTimezoneOffset()).toInt)
  def monotonicNs(): Long = (js.Dynamic.global.performance.now().asInstanceOf[Double] * 1e6).toLong
  /** crypto.getRandomValues (browsers, Node.js), as the OCaml browser build */
  def randomBytes(n: Int): Array[Byte] =
    val a = new scala.scalajs.js.typedarray.Uint8Array(n)
    js.Dynamic.global.crypto.getRandomValues(a)
    Array.tabulate(n)(i => a(i).toByte)
  def globSupported: Boolean = false
  def runProgram(prog: String, args: List[String], input: String): Either[SysErr, (Int, String, String)] = none(prog)

/** The JS side of wasm extensions (as the OCaml browser build's wasm.ml): positions and lengths are computed in JS. */
private object WasmJs:
  /** A70 prototype: a host where code cannot be made from strings (Workers) gives these helpers, and the modules it
    * compiled, as globalThis.__ranaHost = { load, call, abi, heap, modules: { "stdext/regex": WebAssembly.Module } } */
  def host(k: String): Option[js.Dynamic] =
    val h = js.Dynamic.global.globalThis.__ranaHost
    if js.isUndefined(h) || h == null then None
    else { val f = h.selectDynamic(k); if js.isUndefined(f) || f == null then None else Some(f) }
  /** a module the host compiled, as `load` gives it, or None */
  def hostModule(name: String): Option[js.Array[Any]] =
    host("modules").flatMap { ms =>
      val m = ms.selectDynamic(name)
      if js.isUndefined(m) || m == null then None else Some(host("describe").get.apply(m).asInstanceOf[js.Array[Any]])
    }
  private lazy val loadF = host("load").getOrElse(js.eval("""(function (bytes) {
  try {
    const m = new WebAssembly.Module(bytes);
    const imports = WebAssembly.Module.imports(m).map((d) => [d.module, d.name]);
    const exports = WebAssembly.Module.exports(m).filter((d) => d.kind === "function").map((d) => d.name);
    return [0, m, imports, exports];
  } catch (e) { return [1, String((e && e.message) || e)]; }
})""")).asInstanceOf[js.Function1[Any, js.Array[Any]]]
  private lazy val callF = host("call").getOrElse(js.eval("""(function (m, fname, args, io, shared) {
  try {
    let ex;
    if (io && shared.inst) ex = shared.inst;
    else {
      ex = new WebAssembly.Instance(m, {}).exports;
      if (typeof ex._initialize === "function") ex._initialize();
      if (io) shared.inst = ex;
    }
    if (typeof ex.alloc !== "function") return [1, "the module does not export alloc : (i32) -> i32"];
    if (typeof ex[fname] !== "function") return [1, "the module does not export the function " + fname + " : (i32, i32) -> i32"];
    const p = ex.alloc(args.length) >>> 0;
    new Uint8Array(ex.memory.buffer).set(args, p);
    const r = ex[fname](p, args.length) >>> 0;
    const buf = ex.memory.buffer;
    if (r + 8 > buf.byteLength) return [1, "the result location is outside the memory"];
    const dv = new DataView(buf);
    const pos = dv.getUint32(r, true), len = dv.getUint32(r + 4, true);
    if (pos + len > buf.byteLength) return [1, "the result bytes are outside the memory"];
    const out = new Uint8Array(buf, pos, len).slice();
    if (typeof ex.dealloc === "function") { ex.dealloc(p, args.length); ex.dealloc(pos, len); }
    return [0, out];
  } catch (e) { return [1, String((e && e.message) || e)]; }
})""")).asInstanceOf[js.Function5[Any, String, Any, Boolean, Any, js.Array[Any]]]
  private lazy val abiF = host("abi").getOrElse(js.eval("""(function (m) {
  try {
    const ex = new WebAssembly.Instance(m, {}).exports;
    const f = ex.ranuncula_abi_version;
    if (typeof f !== "function" || f.length !== 0) return [1];
    const v = f();
    if (typeof v !== "number") return [1];
    return [0, v];
  } catch (e) { return [2, String((e && e.message) || e)]; }
})""")).asInstanceOf[js.Function1[Any, js.Array[Any]]]
  def load(u8: Uint8Array): js.Array[Any] = loadF(u8)
  def call(m: Any, fname: String, args: Uint8Array, io: Boolean, shared: Any): js.Array[Any] = callF(m, fname, args, io, shared)
  def abi(m: Any): js.Array[Any] = abiF(m)
