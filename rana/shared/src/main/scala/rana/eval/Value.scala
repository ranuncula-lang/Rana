package rana.eval

import rana.core.CtorInfo
import rana.ir.Code

/** Runtime values (weak head normal form). Num values are in Num.scala. */
abstract class Value

final class Text(val s: String) extends Value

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

/** Arms of a handler: operation keys, the arm functions (taking the operation's arguments and resume), and the
  * optional `pure` arm (null if absent). */
final class Handler(val keys: Array[String], val fns: Array[Thunk], val pure: Thunk):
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
final class Action(val key: String, val fails: Boolean, val run: (Machine, Array[Thunk]) => AnyRef)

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
