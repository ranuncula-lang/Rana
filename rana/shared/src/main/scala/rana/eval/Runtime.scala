package rana.eval

import rana.Diag
import rana.core.CtorInfo
import rana.platform.{Async, Platform}

/** Where standard output goes (replaced by tests and by the browser page). */
trait Output:
  def out(s: String): Unit
  def err(s: String): Unit
  /** bytes written by a wasm extension (WASI fd_write): decoded as UTF-8 here, written as they are by StdOutput */
  def outBytes(b: Array[Byte]): Unit = out(rana.text.TextFns.decodeLossy(b))
  def errBytes(b: Array[Byte]): Unit = err(rana.text.TextFns.decodeLossy(b))

object StdOutput extends Output:
  def out(s: String): Unit = Platform.stdout(s)
  def err(s: String): Unit = Platform.stderr(s)
  override def outBytes(b: Array[Byte]): Unit = Platform.stdoutBytes(b)
  override def errBytes(b: Array[Byte]): Unit = Platform.stderrBytes(b)

/** Io.exit: leaves the program with this exit code */
final class ExitCode(val code: Int) extends Exception(null, null, false, false)

/** Failure writing to standard output or standard error (exit code 3; silent on broken pipe) */
final class OutputFailed(val brokenPipe: Boolean, val stream: String, val msg: String) extends RuntimeException(msg, null, false, false)

/** State shared by the built-ins of one program: the prelude's constructors, the output, standard input and the
  * program's arguments. */
final class Runtime(val ctors: Map[String, CtorInfo], var output: Output):
  /** A78-1: a Fail left at the entry (its inspect form): `failed: ...` on standard error and exit code 1; a server
    * answers 500 instead (Server.Instance) */
  var entryFailed: String => Nothing = msg => { output.err("failed: " + msg + "\n"); throw new ExitCode(1) }
  /** the constructors of Json, looked up once (JsonFns) */
  var jsonCtors: AnyRef = null
  var steps: Long = 0
  /** the memory limit in bytes (reference "Recursion depth"); 0 for no limit */
  var maxMemory: Long = 0

  /** C1: a value of about `bytes` bytes about to be made at once fails with R0001 when it alone exceeds the limit */
  def checkAlloc(bytes: Double): Unit =
    if maxMemory > 0 && bytes > maxMemory.toDouble then Diag.runtimeCode("R0001", "out of memory")

  /** called every 65536 steps by the machine (depth: its stack depth). Over the limit: on the JVM after a collection;
    * in the browser 8 checks in a row (the heap cannot be collected on request). Where the heap cannot be measured
    * (a browser Worker), the use is estimated from the stack depth (512 bytes a frame), as in the OCaml browser build */
  def checkMemory(depth: Int): Unit =
    if maxMemory > 0 then
      val used = Platform.heapUsed()
      val over = if used < 0 then depth.toLong * 512 > maxMemory else used > maxMemory
      if !over then overCount = 0
      else if Platform.canCollect then
        Platform.collect()
        if Platform.heapUsed() > maxMemory then Diag.runtimeCode("R0001", "out of memory")
      else
        overCount += 1
        if overCount >= 8 then Diag.runtimeCode("R0001", "out of memory")
  private var overCount = 0
  /** one line of standard input including its \n, or None at the end */
  var readLine: () => Option[Array[Byte]] = () => Platform.readLine()
  var readAll: () => Array[Byte] = () => Platform.readAllBytes()
  var args: List[String] = Nil

  def ctor(n: String): CtorInfo = ctors.getOrElse(n, Diag.internal(s"the prelude does not define $n"))
  private def const(n: String): Con = new Con(ctor(n), Machine.NoArgs)
  private def con(n: String, fs: Value*): Con = new Con(ctor(n), fs.map(Thunk.done).toArray)
  val unit: Con = const("Unit")
  val trueV: Con = const("True")
  val falseV: Con = const("False")
  val nil: Con = const("Nil")
  val none: Con = const("None")
  private val orders = Array(const("Lt"), const("Eq"), const("Gt"))
  def bool(b: Boolean): Con = if b then trueV else falseV
  /** Lt, Eq or Gt for a comparison result */
  def order(c: Int): Con = orders(if c < 0 then 0 else if c > 0 then 2 else 1)
  private val consC = ctor("Cons")
  private val someC = ctor("Some")
  private val pairC = ctor("Pair")
  private val okC = ctor("Ok")
  private val errC = ctor("Err")
  def cons(h: Thunk, t: Thunk): Con = new Con(consC, Array(h, t))
  def some(x: Thunk): Con = new Con(someC, Array(x))
  def someV(x: Value): Con = some(Thunk.done(x))
  def pair(a: Thunk, b: Thunk): Con = new Con(pairC, Array(a, b))
  def ok(x: Value): Con = new Con(okC, Array(Thunk.done(x)))
  def okT(x: Thunk): Con = new Con(okC, Array(x))
  def errV(x: Value): Con = new Con(errC, Array(Thunk.done(x)))
  def ioError(msg: String): Con = con("IoError", new Text(msg))
  def error(name: String, fs: Value*): Con = con(name, fs*)
  def run(code: Int, out: String, err: String): Con = con("Run", Num.small(code), new Text(out), new Text(err))
  def maybeText(s: Option[String]): Con = s.fold(none)(x => someV(new Text(x)))
  def list(xs: Iterable[Value]): Value =
    xs.toSeq.reverseIterator.foldLeft(nil: Value)((t, h) => cons(Thunk.done(h), Thunk.done(t)))
  def listOf(xs: Iterable[Thunk]): Value =
    xs.toSeq.reverseIterator.foldLeft(nil: Value)((t, h) => cons(h, Thunk.done(t)))
  def texts(xs: Iterable[String]): Value = list(xs.map(new Text(_)))

  val resumePrim: PrimDef = new PrimDef("resume", 2, 0, (_, a) =>
    new IoResume(a(0).value.asInstanceOf[ResumptionV].r, a(1)))

  /** turn a platform result into a value, or a Pending the machine waits for */
  def fromAsync[A](r: Async[A])(f: A => Value): AnyRef = r.now match
    case Some(Right(a)) => f(a)
    case Some(Left(msg)) => Diag.runtime(msg)
    case None =>
      new Pending:
        def onDone(ok: Value => Unit, fail: String => Unit): Unit = r.onDone(a => ok(f(a)), fail)
