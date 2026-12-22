package rana.platform

/** Interfaces of the platform layer. Each build (rana/jvm, rana/js) provides `object Platform` in this package
  * with the same members; shared code reaches the environment only through it. */

/** A result that may arrive later (browser: from a Promise). On the JVM it is always already there. */
abstract class Async[+A]:
  /** the result if it is already there */
  def now: Option[Either[String, A]]
  def onDone(ok: A => Unit, fail: String => Unit): Unit

object Async:
  def ready[A](a: A): Async[A] = Done(Right(a))
  def failed(msg: String): Async[Nothing] = Done(Left(msg))
  private final case class Done[A](r: Either[String, A]) extends Async[A]:
    def now = Some(r)
    def onDone(ok: A => Unit, fail: String => Unit): Unit = r.fold(fail, ok)

/** A loaded wasm extension module (reference "Extensions", passing format version 2). */
trait WasmInstance:
  /** imports as (module name, name) */
  def imports: Seq[(String, String)]
  /** names of exported functions */
  def exports: Seq[String]
  /** the result of ranuncula_abi_version : () -> i32, read on an instance made only for that */
  def abiVersion: WasmAbi
  /** arguments (with argv[0]) and environment variables ("name=value") for WASI, and where its standard output and
    * error go. Called before the first call */
  def setWasi(args: Seq[String], env: Seq[String], out: Array[Byte] => Unit, err: Array[Byte] => Unit): Unit
  /** call an exported function (i32 offset, i32 length) -> i32 with argument bytes. Functions declared with Io (and
    * every function of a module with imports) use one kept instance; others a fresh instance per call */
  def call(fname: String, args: Array[Byte], io: Boolean): WasmOutcome

enum WasmAbi:
  case Version(v: Int)
  case Missing
  case Trap(msg: String)

enum WasmOutcome:
  case Done(bytes: Array[Byte])
  case Trap(msg: String)
  case Exit(code: Int)

/** Operations on big integers that the platform provides (type Platform.Big). */
trait BigOps[B]:
  def ofLong(v: Long): B
  def parseSmall(s: String): B
  /** subquadratic decimal-to-BigInt conversion (divide and conquer for long strings) */
  def parse(s: String): B =
    if s.length <= 2000 then parseSmall(s)
    else
      val isNeg = s.nonEmpty && s.charAt(0) == '-'
      val start = if isNeg || (s.nonEmpty && s.charAt(0) == '+') then 1 else 0
      val len = s.length - start
      if len <= 2000 then parseSmall(s)
      else
        val pows = scala.collection.mutable.ArrayBuffer[B]()
        var p = pow10(1)
        var span = 1
        while span < len do
          pows += p
          if span * 2 < len then p = mul(p, p)
          span *= 2
        def go(lo: Int, hi: Int): B =
          val n = hi - lo
          if n <= 2000 then parseSmall(s.substring(lo, hi))
          else
            var k = 0
            var half = 1
            while half * 2 < n do { half *= 2; k += 1 }
            val mid = hi - half
            add(mul(go(lo, mid), pows(k)), go(mid, hi))
        val r = go(start, s.length)
        if isNeg then neg(r) else r
  def one: B
  def add(a: B, b: B): B
  def sub(a: B, b: B): B
  def mul(a: B, b: B): B
  def quot(a: B, b: B): B
  def rem(a: B, b: B): B
  def neg(a: B): B
  def gcd(a: B, b: B): B
  def compare(a: B, b: B): Int
  def signum(a: B): Int
  def isZero(a: B): Boolean = signum(a) == 0
  def isOne(a: B): Boolean
  def fitsLong(a: B): Boolean
  def toLong(a: B): Long
  def show(a: B): String
  def pow10(k: Int): B
  def pow(a: B, k: Int): B
  def shiftLeft(a: B, k: Int): B
  def shiftRight(a: B, k: Int): B
  /** index of the lowest set bit of |a|, or -1 if a == 0 */
  def lowestSetBit(a: B): Int
  /** bits of |a| (0 for 0) */
  def bitLength(a: B): Int
  /** the nearest double (ties to even) */
  def toDouble(a: B): Double
  /** an integral double, exactly */
  def ofDouble(d: Double): B
  /** bytes of |a|, least significant first, without trailing zero bytes */
  def magnitudeLE(a: B): Array[Byte]
  def ofMagnitudeLE(bytes: Array[Byte]): B

/** why a file system operation failed */
enum SysErr:
  case NotFound, Denied
  case Other(msg: String)
