package rana.eval

import rana.Diag
import rana.core.CtorInfo
import rana.platform.{Async, Platform}

/** Where standard output goes (replaced by tests and by the browser page). */
trait Output:
  def out(s: String): Unit
  def err(s: String): Unit

object StdOutput extends Output:
  def out(s: String): Unit = Platform.stdout(s)
  def err(s: String): Unit = Platform.stderr(s)

/** Io.exit: leaves the program with this exit code */
final class ExitCode(val code: Int) extends Exception(null, null, false, false)

/** State shared by the built-ins of one program: the prelude's constructors, the output, standard input and the
  * program's arguments. */
final class Runtime(val ctors: Map[String, CtorInfo], var output: Output):
  var steps: Long = 0
  /** the memory limit in bytes (reference "Recursion depth"); 0 for no limit */
  var maxMemory: Long = 0

  /** C1: a value of about `bytes` bytes about to be made at once fails with R0001 when it alone exceeds the limit */
  def checkAlloc(bytes: Double): Unit =
    if maxMemory > 0 && bytes > maxMemory.toDouble then Diag.runtimeCode("R0001", "out of memory")

  /** called now and then by the machine: the heap in use over the limit (after a collection) fails with R0001 */
  def checkMemory(): Unit =
    if maxMemory > 0 then
      val used = Platform.heapUsed()
      if used > maxMemory && { Platform.collect(); Platform.heapUsed() > maxMemory } then
        Diag.runtimeCode("R0001", "out of memory")
  /** one line of standard input including its \n, or None at the end */
  var readLine: () => Option[Array[Byte]] = () => Platform.readLine()
  var readAll: () => Array[Byte] = () => Platform.readAllBytes()
  var args: List[String] = Nil

  private def ctor(n: String): CtorInfo = ctors.getOrElse(n, Diag.internal(s"the prelude does not define $n"))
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
  def cons(h: Thunk, t: Thunk): Con = new Con(ctor("Cons"), Array(h, t))
  def some(x: Thunk): Con = new Con(ctor("Some"), Array(x))
  def someV(x: Value): Con = some(Thunk.done(x))
  def pair(a: Thunk, b: Thunk): Con = new Con(ctor("Pair"), Array(a, b))
  def ok(x: Value): Con = new Con(ctor("Ok"), Array(Thunk.done(x)))
  def okT(x: Thunk): Con = new Con(ctor("Ok"), Array(x))
  def errV(x: Value): Con = new Con(ctor("Err"), Array(Thunk.done(x)))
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
