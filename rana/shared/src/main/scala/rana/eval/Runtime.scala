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

/** State shared by the built-ins of one program: the prelude's constructors and the output. */
final class Runtime(val ctors: Map[String, CtorInfo], val output: Output):
  var steps: Long = 0

  private def ctor(n: String): CtorInfo = ctors.getOrElse(n, Diag.internal(s"the prelude does not define $n"))
  private def const(n: String): Con = new Con(ctor(n), Machine.NoArgs)
  val unit: Con = const("Unit")
  val trueV: Con = const("True")
  val falseV: Con = const("False")
  val nil: Con = const("Nil")
  val none: Con = const("None")
  def bool(b: Boolean): Con = if b then trueV else falseV
  def cons(h: Thunk, t: Thunk): Con = new Con(ctor("Cons"), Array(h, t))
  def some(x: Thunk): Con = new Con(ctor("Some"), Array(x))
  def pair(a: Thunk, b: Thunk): Con = new Con(ctor("Pair"), Array(a, b))
  def ok(x: Value): Con = new Con(ctor("Ok"), Array(Thunk.done(x)))
  def errV(x: Value): Con = new Con(ctor("Err"), Array(Thunk.done(x)))
  def ioError(msg: String): Con = new Con(ctor("IoError"), Array(Thunk.done(new Text(msg))))
  def list(xs: Iterable[Value]): Value =
    xs.toSeq.reverseIterator.foldLeft(nil: Value)((t, h) => cons(Thunk.done(h), Thunk.done(t)))

  val resumePrim: PrimDef = new PrimDef("resume", 2, 0, (_, a) =>
    new IoResume(a(0).value.asInstanceOf[ResumptionV].r, a(1)))

  /** turn a platform result into a value, or a Pending the machine waits for */
  def fromAsync[A](r: Async[A])(f: A => Value): AnyRef = r.now match
    case Some(Right(a)) => f(a)
    case Some(Left(msg)) => Diag.runtime(msg)
    case None =>
      new Pending:
        def onDone(ok: Value => Unit, fail: String => Unit): Unit = r.onDone(a => ok(f(a)), fail)
