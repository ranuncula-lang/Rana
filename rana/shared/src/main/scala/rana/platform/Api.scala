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

/** An instantiated wasm extension module (reference "Extensions", passing format version 2). */
trait WasmInstance:
  def exports: Seq[String]
  /** call an exported function (i32 offset, i32 length) -> i32 with argument bytes; returns the result bytes */
  def call(fname: String, args: Array[Byte]): Array[Byte]

/** Operations on big integers that the platform provides (type Platform.Big). */
trait BigOps[B]:
  def ofLong(v: Long): B
  def parse(s: String): B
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
