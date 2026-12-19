package rana.eval

import rana.core.CtorInfo
import rana.ir.Code

/** Runtime values (weak head normal form). Num values are in Num.scala. */
abstract class Value

final class Text(val s: String) extends Value

/** A Regex: its (valid) pattern, and the number of its compiled pattern in the standard extension once it has been
  * used (-1 before). */
final class RegexV(val pat: String) extends Value:
  var id: Int = -1

/** A value built by a constructor. Fields are thunks (lazy fields). */
final class Con(val info: CtorInfo, val fields: Array[Thunk]) extends Value

/** A closure: `arity` parameters, of which `have` are already given (partial application). */
final class Clo(val arity: Int, val body: Code, val env: Env, val have: Array[Thunk]) extends Value

/** A built-in function, possibly partially applied. */
final class PrimV(val prim: PrimDef, val have: Array[Thunk]) extends Value

/** A continuation captured by an operation, wrapped as a value so that `resume` can be a built-in. */
final class ResumptionV(val r: Resumption) extends Value

/** A value of an opaque host object (a loaded wasm module, ...). */
final class HostV(val obj: AnyRef) extends Value

// ---- computations of type Eff (spec "Effects"). Values: building one does nothing ----
abstract class Io extends Value
final class IoPure(val v: Thunk) extends Io
final class IoThen(val comp: Thunk, val f: Thunk) extends Io
final class IoOp(val key: String, val args: Array[Thunk]) extends Io
final class IoAct(val act: Action, val args: Array[Thunk]) extends Io
final class IoHandle(val comp: Thunk, val h: Handler) extends Io
final class IoResume(val r: Resumption, val v: Thunk) extends Io
final class IoAll(val list: Thunk) extends Io

/** Arms of a handler: operation keys, the arm functions (taking the operation's arguments and resume), and the
  * optional `pure` arm (null if absent). */
final class Handler(val keys: Array[String], val fns: Array[Thunk], val wraps: Array[Boolean], val pure: Thunk,
                    val pureWrap: Boolean):
  def find(key: String): Int =
    var i = 0
    while i < keys.length do
      if keys(i) == key then return i
      i += 1
    -1

/** The frames from an operation up to and including its handler. Usable once (resume at most once). */
final class Resumption(val frames: Array[AnyRef]):
  var used = false

/** An operation of `Io` that the host performs. `run` returns a Value, or a Pending for an operation that finishes
  * later (browser: a Promise). With `fails`, the result is a `Result Error a` and `Err e` becomes `Fail.fail e`. */
final class Action(val key: String, val fails: Boolean, val run: (Machine, Array[Thunk]) => AnyRef, val stdio: Boolean = false)

/** A host operation that has not finished: the machine stops, and the host resumes it with the result. */
abstract class Pending:
  def onDone(ok: Value => Unit, fail: String => Unit): Unit

/** A built-in. `strict` is a bit set of the argument positions evaluated before `fn` is called.
  * `fn` returns the result, or null when it has set the machine's registers itself (it continues the machine). */
final class PrimDef(val name: String, val arity: Int, val strict: Int, val fn: (Machine, Array[Thunk]) => Value)

final class Env(val vals: Array[Thunk], val up: Env)

/** A delayed computation. States: value != null (done); code != null (not yet evaluated); ind != null (same value
  * as another thunk); all null (being evaluated). */
final class Thunk(var code: Code, var env: Env, var value: Value):
  var ind: Thunk = null

object Thunk:
  inline def done(v: Value): Thunk = new Thunk(null, null, v)

/** A Float (IEEE 754 binary64). */
final class FloatV(val v: Double) extends Value

object FloatV:
  /** the fewest digits that read back as x, in decimal form, or exponent form at 1e21 and above or below 1e-7
    * (reference "inspect format") */
  def repr(x0: Double): String =
    if x0.isNaN then "nan"
    else if x0.isInfinite then (if x0 > 0 then "inf" else "-inf")
    else if x0 < 0 || (x0 == 0 && 1 / x0 < 0) then "-" + repr(-x0)
    else if x0 == 0 then "0.0"
    else
      // the host's shortest form: Java "1.0E21" / "0.001" or JS "1e+21" / "0.001"
      val s = x0.toString
      val (mant, exp0) = s.indexWhere(c => c == 'e' || c == 'E') match
        case -1 => (s, 0)
        case k => (s.substring(0, k), s.substring(k + 1).stripPrefix("+").toInt)
      val dot = mant.indexOf('.')
      val (ip, fp) = if dot < 0 then (mant, "") else (mant.substring(0, dot), mant.substring(dot + 1))
      var digits = (ip + fp).dropWhile(_ == '0')
      val lead = (ip + fp).length - digits.length
      var exp = exp0 + ip.length - 1 - lead // exponent of the first significant digit
      digits = digits.reverse.dropWhile(_ == '0').reverse
      if digits.isEmpty then digits = "0"
      // the host keeps at least two digits (Java: 4.9E-324); try fewer digits that still read back as x, taking
      // the candidate closest to x (ties: even last digit)
      var shorter = true
      while shorter && digits.length > 1 do
        shorter = false
        val cut = BigInt(digits.substring(0, digits.length - 1))
        val e10 = exp - (digits.length - 2) // exponent of the last kept digit
        def back(c: BigInt) = c > 0 && s"${c}e$e10".toDouble == x0
        val cands = List(cut, cut + 1).filter(back)
        if cands.nonEmpty then
          val exact = BigDecimal(x0)
          def dist(c: BigInt) = (BigDecimal(c) * BigDecimal(10).pow(e10) - exact).abs
          val best = cands.reduce((a, b) => { val c = dist(a).compare(dist(b)); if c < 0 || (c == 0 && a % 2 == 0) then a else b })
          val ds = best.toString
          exp = e10 + ds.length - 1
          digits = ds.reverse.dropWhile(_ == '0').reverse
          shorter = true
      if x0 >= 1e21 || x0 < 1e-7 then
        val m = if digits.length == 1 then digits + ".0" else digits.head.toString + "." + digits.tail
        m + "e" + exp
      else if exp >= 0 then
        val intPart = if digits.length > exp + 1 then digits.substring(0, exp + 1) else digits + "0" * (exp + 1 - digits.length)
        val frac = if digits.length > exp + 1 then digits.substring(exp + 1) else "0"
        intPart + "." + frac
      else "0." + "0" * (-exp - 1) + digits

  def show(x: Double): String =
    if x.isNaN then "Float.nan" else if x == Double.PositiveInfinity then "Float.inf"
    else if x == Double.NegativeInfinity then "(~ Float.inf)" else repr(x) + "f"
