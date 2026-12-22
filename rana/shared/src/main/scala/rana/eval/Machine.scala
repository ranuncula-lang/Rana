package rana.eval

import rana.Diag
import rana.ir.*

/** The evaluator: a machine with its own stack (an array that grows), so the depth of Ranuncula's non-tail
  * recursion is limited by memory, never by the host's call stack. Arguments are passed as thunks; a value computed
  * once is stored in its thunk and shared (call-by-need).
  *
  * Running `Eff` computations happens on the same stack (frames KExec, KEffThen, KHandle, KArm, KEffBase), so the
  * machine can stop at any host operation (a Pending) and be resumed later with its result: the browser build uses
  * this to wait for Promises without JSPI.
  *
  * Registers: `mode` says what to do next; `c`/`e` (code and environment) for EVAL, `v` for RET (a value goes to the
  * frame on top), `io` for EXEC (run a computation), `th` for FORCE (evaluate a thunk in tail position) and EFFRET
  * (a computation finished with this result). */
final class Machine(val rt: Runtime):
  import Machine.*

  private var stk = new Array[AnyRef](1024)
  private var sp = 0
  private var base = 0

  private var mode = 0
  private var c: Code = null
  private var e: Env = null
  private var v: Value = null
  private var io: Io = null
  private var th: Thunk = null

  /** the host operation the machine stopped at */
  var pending: Pending = null
  private var pendingAct: Action = null
  /** set from another thread to stop a timed-out request in `rana serve` */
  @volatile var cancelled: Boolean = false
  var timeoutSec: Int = 0

  inline private def push(f: AnyRef): Unit =
    if sp == stk.length then grow()
    stk(sp) = f
    sp += 1

  private def grow(): Unit =
    val n = stk.length
    val a = new Array[AnyRef](n + (n >> 1))
    System.arraycopy(stk, 0, a, 0, n)
    stk = a

  def stackDepth: Int = sp

  // ---------------- entry points ----------------

  /** Evaluate a thunk to weak head normal form. May be called from built-ins (nested run above the current frames). */
  def force(t: Thunk): Value =
    var x = t
    while x.ind != null do x = x.ind
    if x.value != null then x.value
    else
      th = x
      mode = FORCE
      nested()

  /** Apply a function value to arguments (nested run). */
  def apply(f: Value, args: Array[Thunk]): Value =
    if args.length == 0 then f
    else
      v = f
      pushApplyAndRet(args)
      nested()

  private def pushApplyAndRet(args: Array[Thunk]): Unit =
    // set registers so that the loop applies v to args
    c = null
    applyArgs = args
    mode = APPLY

  private var applyArgs: Array[Thunk] = null

  private def nested(): Value =
    val saved = base
    base = sp
    try
      val r = loop()
      if r eq Suspended then Diag.runtime("a host operation that finishes later was started inside a pure evaluation")
      r
    catch case ex: (Exception | StackOverflowError) =>
      unwind()
      throw ex
    finally base = saved

  /** Restore thunks that were being evaluated, so that a failure leaves them evaluable again. */
  private def unwind(): Unit =
    var k = sp - 1
    while k >= base do
      stk(k) match
        case u: KUpdate => u.th.code = u.code; u.th.env = u.env
        case _ =>
      stk(k) = null
      k -= 1
    sp = base

  /** Run a computation (an Eff value) at the bottom of the stack: Io operations go to the host.
    * Returns the result value, or Suspended when a host operation finishes later (see resume). */
  def runMain(comp: Thunk): Value =
    sp = 0
    base = 0
    push(KEffBase.io)
    push(KExec)
    th = comp
    mode = FORCE
    guarded()

  /** Continue after a Pending finished with a value. */
  def resume(result: Value): Value =
    val a = pendingAct
    pending = null
    pendingAct = null
    afterAct(a, result)
    guarded()

  /** Continue after a Pending failed: the failure becomes a runtime error. */
  def resumeFailure(msg: String): Nothing =
    pending = null
    unwind()
    Diag.runtime(msg)

  private def guarded(): Value =
    try loop()
    catch case ex: (Exception | StackOverflowError) =>
      unwind()
      throw ex

  // ---------------- the loop ----------------

  private def loop(): Value =
    while true do
      (mode: @annotation.switch) match
        case EVAL => evalStep()
        case FORCE => forceStep()
        case RET =>
          if sp == base then return v
          retStep()
        case APPLY => applyTo(v, applyArgs)
        case EXEC => execStep()
        case EFFRET => effRetStep()
        case STOP => return Suspended
    null

  private def lookup(d: Int, i: Int): Thunk =
    var env = e
    var k = d
    while k > 0 do { env = env.up; k -= 1 }
    env.vals(i)

  /** a thunk for code in environment env, without evaluating it */
  private def delay(code: Code, env: Env): Thunk = code match
    case r: Ref =>
      var en = env
      var k = r.depth
      while k > 0 do { en = en.up; k -= 1 }
      en.vals(r.idx)
    case g: Glob => g.th
    case l: Lit => l.th
    case l: Lam => Thunk.done(new Clo(l.arity, l.body, env, NoArgs))
    case _ => new Thunk(code, env, null)

  private def evalStep(): Unit =
    rt.steps += 1
    if (rt.steps & 0xfff) == 0 then
      if cancelled then Diag.runtimeCode("R0015", s"the request timed out after $timeoutSec seconds")
      if (rt.steps & 0xffff) == 0 then rt.checkMemory(sp)
    c match
      case r: Ref => th = lookup(r.depth, r.idx); mode = FORCE
      case a: App =>
        // a function already known (an evaluated global, or a built-in placed by the compiler): no frame for it
        val known = a.f match
          case g: Glob => g.th.value
          case l: Lit => l.v
          case _ => null
        known match
          case fv: (Clo | PrimV) =>
            val m = fv match
              case cl: Clo => cl.arity - cl.have.length
              case p: PrimV => p.prim.arity - p.have.length
            val n = a.args.length
            if n <= m then
              val args = new Array[Thunk](n)
              var i = 0
              while i < n do { args(i) = delay(a.args(i), e); i += 1 }
              applyTo(fv, args)
            else
              push(new KArgs(java.util.Arrays.copyOfRange(a.args, m, n).asInstanceOf[Array[Code]], e))
              val args = new Array[Thunk](m)
              var i = 0
              while i < m do { args(i) = delay(a.args(i), e); i += 1 }
              applyTo(fv, args)
          case _ =>
            push(new KArgs(a.args, e))
            c = a.f
      case l: Lit => v = l.v; mode = RET
      case g: Glob => th = g.th; mode = FORCE
      case s: Switch =>
        val t = quick(s.scrut)
        if t != null then switchOn(t, s, e)
        else
          push(new KSwitch(s, e))
          c = s.scrut
      case s: IfLit =>
        val t = quick(s.scrut)
        if t != null then ifLit(t, s, e)
        else
          push(new KIfLit(s, e))
          c = s.scrut
      case l: Lam => v = new Clo(l.arity, l.body, e, NoArgs); mode = RET
      case l: Let =>
        val n = l.rhss.length
        val vals = new Array[Thunk](n)
        val env = new Env(vals, e)
        var i = 0
        while i < n do
          vals(i) = l.rhss(i) match
            case r: Ref if r.depth == 0 => new Thunk(r, env, null) // refers to the group itself: stays lazy
            case code => delay(code, env)
          i += 1
        c = l.body
        e = env
      case m: MkCon =>
        val n = m.args.length
        val fs = new Array[Thunk](n)
        var i = 0
        while i < n do { fs(i) = delay(m.args(i), e); i += 1 }
        v = new Con(m.info, fs)
        mode = RET
      case h: MkHandle =>
        val fns = h.fns.map(delay(_, e))
        v = new IoHandle(delay(h.comp, e),
          new Handler(h.keys, fns, h.wraps, if h.pure == null then null else delay(h.pure, e), h.pureWrap))
        mode = RET
      case s: Select =>
        val t = quick(s.scrut)
        if t != null then select(t, s, e)
        else
          push(new KSelect(s, e))
          c = s.scrut
      case n: NoMatch => Diag.runtime(s"no arm of `case` matched the value (${n.where})")
      case d: Deferred => c = d.get

  /** the value of a variable or global if it is already evaluated, else null */
  private def quick(code: Code): Value = code match
    case r: Ref =>
      var t = lookup(r.depth, r.idx)
      while t.ind != null do t = t.ind
      t.value
    case g: Glob => g.th.value
    case _ => null

  private def switchOn(x: Value, s: Switch, env: Env): Unit = x match
    case k: Con =>
      if k.info.tag == s.tag then
        c = s.onMatch
        e = if s.nfields == 0 then env else new Env(k.fields, env)
      else
        c = s.onFail
        e = env
      mode = EVAL
    case _ => Diag.runtime(s"`case` expected a value built by a constructor but got ${Show.kind(x)}")

  /** case analysis on a sum type value: the arm of its constructor, applied to the fields */
  private def select(x: Value, s: Select, env: Env): Unit = x match
    case k: Con =>
      val arm = s.arms(k.info.tag)
      val n = k.fields.length
      arm match
        case l: Lam if l.arity == n && n > 0 =>
          c = l.body
          e = new Env(k.fields, env)
          mode = EVAL
        case _ =>
          if n > 0 then push(new KApply(k.fields.clone())) // a built-in may clear its argument array (Coll.take)
          c = arm
          e = env
          mode = EVAL
    case _ =>
      val n = s.arms.length
      val args = new Array[Thunk](n)
      var i = 0
      while i < n do { args(i) = delay(s.arms(i), env); i += 1 }
      applyTo(x, args)

  private def ifLit(x: Value, s: IfLit, env: Env): Unit =
    val eq = (x, s.lit) match
      case (a: Num, b: Num) => Num.equal(a, b)
      case (a: Text, b: Text) => a.s == b.s
      case (a: FloatV, b: FloatV) => a.v == b.v
      case _ => Diag.runtime(s"`case` compared ${Show.kind(x)} with a literal")
    c = if eq then s.onMatch else s.onFail
    e = env
    mode = EVAL

  private def forceStep(): Unit =
    var t = th
    while t.ind != null do t = t.ind
    if t.value != null then { v = t.value; mode = RET }
    else if t.code == null then Diag.runtimeCode("R0004", "the value requires its own result to be computed (infinite loop)")
    else
      val code = t.code
      val env = t.env
      // tail position: if the frame below updates another thunk, this thunk gets the same value
      if sp > base && stk(sp - 1).isInstanceOf[KUpdate] then
        t.ind = stk(sp - 1).asInstanceOf[KUpdate].th
        t.code = null
        t.env = null
      else
        push(new KUpdate(t, code, env))
        t.code = null
        t.env = null
      c = code
      e = env
      mode = EVAL

  private def retStep(): Unit =
    sp -= 1
    val f = stk(sp)
    stk(sp) = null
    f match
      case u: KUpdate => u.th.value = v
      case a: KApply => applyTo(v, a.args)
      case a: KArgs =>
        val n = a.args.length
        val args = new Array[Thunk](n)
        var i = 0
        while i < n do { args(i) = delay(a.args(i), a.env); i += 1 }
        applyTo(v, args)
      case p: KPrim => primFrom(p.prim, p.args, p.i + 1)
      case s: KSwitch => switchOn(v, s.sw, s.env)
      case s: KIfLit => ifLit(v, s.sw, s.env)
      case s: KSelect => select(v, s.sw, s.env)
      case KExec =>
        v match
          case x: Io => io = x; mode = EXEC
          case _ => Diag.runtime(s"tried to run ${Show.kind(v)} as a computation (Eff)")
      case KArmWrap => th = Thunk.done(v); mode = EFFRET
      case KArm =>
        // the value of a handler arm: a computation to run, or a plain value wrapped in pure
        v match
          case x: Io => io = x; mode = EXEC
          case _ => Diag.runtime(s"tried to run ${Show.kind(v)} as a computation (Eff)")
      case _ => Diag.internal(s"a value reached the frame $f")

  private def applyTo(f: Value, args: Array[Thunk]): Unit =
    if args.length == 0 then { v = f; mode = RET; return }
    f match
      case cl: Clo =>
        val nh = cl.have.length
        val total = nh + args.length
        if total < cl.arity then
          v = new Clo(cl.arity, cl.body, cl.env, concat(cl.have, args))
          mode = RET
        else
          val vals = new Array[Thunk](cl.arity)
          System.arraycopy(cl.have, 0, vals, 0, nh)
          val used = cl.arity - nh
          System.arraycopy(args, 0, vals, nh, used)
          if used < args.length then push(new KApply(java.util.Arrays.copyOfRange(args, used, args.length).asInstanceOf[Array[Thunk]]))
          c = cl.body
          e = new Env(vals, cl.env)
          mode = EVAL
      case p: PrimV =>
        val nh = p.have.length
        val total = nh + args.length
        val ar = p.prim.arity
        if total < ar then
          v = new PrimV(p.prim, concat(p.have, args))
          mode = RET
        else if total == ar then primFrom(p.prim, if nh == 0 then args else concat(p.have, args), 0)
        else
          val used = ar - nh
          push(new KApply(java.util.Arrays.copyOfRange(args, used, args.length).asInstanceOf[Array[Thunk]]))
          primFrom(p.prim, concat(p.have, java.util.Arrays.copyOfRange(args, 0, used).asInstanceOf[Array[Thunk]]), 0)
      case _ => Diag.runtimeCode("R0005", "tried to apply arguments to a value that is not a function")

  /** evaluate the strict arguments of a built-in from position i, then call it */
  private def primFrom(p: PrimDef, args: Array[Thunk], i0: Int): Unit =
    var i = i0
    val s = p.strict
    while i < args.length do
      if (s & (1 << i)) != 0 then
        var t = args(i)
        while t.ind != null do t = t.ind
        if t.value == null then
          push(new KPrim(p, args, i))
          th = t
          mode = FORCE
          return
        args(i) = t
      i += 1
    val r = p.fn(this, args)
    if r != null then { v = r; mode = RET }

  // ---- for built-ins that continue the machine themselves (fn returns null) ----

  /** continue by evaluating the thunk in tail position */
  def tailForce(t: Thunk): Value = { th = t; mode = FORCE; null }
  /** continue by applying f to args in tail position */
  def tailApply(f: Value, args: Array[Thunk]): Value = { applyTo(f, args); null }
  /** Eff.run: run a computation without effects, then continue with its result */
  def tailRunPure(comp: Thunk): Value =
    push(KEffBase.pure)
    push(KExec)
    th = comp
    mode = FORCE
    null

  // ---------------- running computations ----------------

  private def execStep(): Unit =
    rt.steps += 1
    if (rt.steps & 0xffff) == 0 then rt.checkMemory(sp)
    io match
      case p: IoPure => th = p.v; mode = EFFRET
      case t: IoThen =>
        push(new KEffThen(t.f))
        push(KExec)
        th = t.comp
        mode = FORCE
      case h: IoHandle =>
        push(new KHandle(h.h))
        push(KExec)
        th = h.comp
        mode = FORCE
      case o: IoOp =>
        if !invoke(o.key, o.args) then
          // A70 prototype: an operation the host does (Http.send in a server) when the program does not handle it
          val act = hostOps(o.key)
          if act == null then Diag.runtime(s"the operation `${o.key}` is not handled (no `handle` for it)")
          runAct(act, o.args)
      case a: IoAct =>
        if !invoke(a.act.key, a.args) then runAct(a.act, a.args)
      case a: IoAll =>
        val items = scala.collection.mutable.ArrayBuffer[Thunk]()
        var cur = force(a.list)
        while cur.asInstanceOf[Con].fields.length == 2 do
          val k = cur.asInstanceOf[Con]
          items += k.fields(0)
          cur = force(k.fields(1))
        nextAll(new KAll(items, 0, scala.collection.mutable.ArrayBuffer[Thunk]()))
      case r: IoResume =>
        if r.r.used then Diag.runtimeCode("R0009", "`resume` was used twice for the same operation (an operation can be resumed at most once)")
        r.r.used = true
        val fs = r.r.frames
        while sp + fs.length > stk.length do grow()
        System.arraycopy(fs, 0, stk, sp, fs.length)
        sp += fs.length
        th = r.v
        mode = EFFRET

  private def runAct(act: Action, args: Array[Thunk]): Unit =
    val b = effBase()
    if b == null || b.kind == 0 then Diag.internal(s"unhandled operation ${act.key}")
    if b.kind == 2 && !act.stdio then
      Diag.runtimeCode("R0010", s"Test.run-io: the operation `${act.key}` is not standard input or output (handle it with `handle`)")
    val r = act.run(this, args)
    r match
      case p: Pending =>
        pending = p
        pendingAct = act
        mode = STOP
      case x: Value => afterAct(act, x)
      case _ => Diag.internal("an action returned " + r)

  /** A70 prototype: the operations of effects that the host does when no `handle` takes them (null: none) */
  var hostOps: String => Action = _ => null

  private def nextAll(a: KAll): Unit =
    if a.i == a.items.length then { th = Thunk.done(rt.listOf(a.acc)); mode = EFFRET }
    else
      val t = a.items(a.i)
      a.i += 1
      push(a)
      push(KExec)
      th = t
      mode = FORCE

  /** Test.run-io and the like: run a computation above the current frames; `b` says which host operations may run */
  def runEff(comp: Thunk, b: KEffBase): Value =
    val saved = base
    base = sp
    push(b)
    push(KExec)
    th = comp
    mode = FORCE
    try
      val r = loop()
      if r eq Suspended then Diag.runtime("a host operation that finishes later was started inside Test.run-io")
      r
    catch case ex: (Exception | StackOverflowError) =>
      unwind()
      throw ex
    finally base = saved

  private def afterAct(a: Action, r: Value): Unit =
    if !a.fails then { th = Thunk.done(r); mode = EFFRET }
    else r match
      case k: Con if k.info.name == "Ok" => th = k.fields(0); mode = EFFRET
      case k: Con if k.info.name == "Err" =>
        if !invoke("Fail.fail", Array(k.fields(0))) then
          Diag.runtime(s"`${a.key}` failed: ${Show.display(this, force(k.fields(0)))}")
      case _ => Diag.internal(s"the action ${a.key} did not return a Result")

  /** the innermost KEffBase: which Io operations go to the host */
  private def effBase(): KEffBase =
    var k = sp - 1
    while k >= 0 do
      stk(k) match
        case b: KEffBase => return b
        case _ =>
      k -= 1
    null

  /** Find the innermost handler with an arm for key (not looking past the innermost KEffBase). If found, capture the
    * frames up to it as a resumption and call the arm with the arguments and resume. */
  private def invoke(key: String, args: Array[Thunk]): Boolean =
    var k = sp - 1
    while k >= 0 do
      stk(k) match
        case h: KHandle =>
          val j = h.h.find(key)
          if j >= 0 then
            val frames = java.util.Arrays.copyOfRange(stk, k, sp)
            java.util.Arrays.fill(stk, k, sp, null)
            sp = k
            val resume = new PrimV(rt.resumePrim, Array(Thunk.done(new ResumptionV(new Resumption(frames)))))
            val full = new Array[Thunk](args.length + 1)
            System.arraycopy(args, 0, full, 0, args.length)
            full(args.length) = Thunk.done(resume)
            push(if h.h.wraps(j) then KArmWrap else KArm)
            push(new KApply(full))
            th = h.h.fns(j)
            mode = FORCE
            return true
        case _: KEffBase => return false
        case _ =>
      k -= 1
    false

  private def effRetStep(): Unit =
    sp -= 1
    val f = stk(sp)
    stk(sp) = null
    f match
      case t: KEffThen =>
        push(KExec)
        push(new KApply(Array(th)))
        th = t.f
        mode = FORCE
      case h: KHandle =>
        if h.h.pure != null then
          push(if h.h.pureWrap then KArmWrap else KArm)
          push(new KApply(Array(th)))
          th = h.h.pure
          mode = FORCE
      case a: KAll =>
        a.acc += th
        nextAll(a)
      case _: KEffBase => mode = FORCE
      case _ => Diag.internal(s"a computation finished at the frame $f")

object Machine:
  final val EVAL = 0
  final val RET = 1
  final val FORCE = 2
  final val APPLY = 3
  final val EXEC = 4
  final val EFFRET = 5
  final val STOP = 6

  val NoArgs: Array[Thunk] = new Array[Thunk](0)

  /** returned by runMain/resume when the machine stopped at a Pending */
  object Suspended extends Value

  final class KUpdate(val th: Thunk, val code: Code, val env: Env)
  final class KApply(val args: Array[Thunk])
  final class KArgs(val args: Array[Code], val env: Env)
  final class KPrim(val prim: PrimDef, val args: Array[Thunk], val i: Int)
  final class KSwitch(val sw: Switch, val env: Env)
  final class KIfLit(val sw: IfLit, val env: Env)
  object KExec
  object KArm
  object KArmWrap
  final class KSelect(val sw: Select, val env: Env)
  final class KAll(val items: scala.collection.mutable.ArrayBuffer[Thunk], var i: Int,
                   val acc: scala.collection.mutable.ArrayBuffer[Thunk])
  final class KEffThen(val f: Thunk)
  final class KHandle(val h: Handler)
  /** kind: 0 no host operations (Eff.run), 1 all (the entry), 2 standard input and output only (Test.run-io) */
  final class KEffBase(val kind: Int)
  object KEffBase:
    val io = new KEffBase(1)
    val pure = new KEffBase(0)
    val stdio = new KEffBase(2)

  def concat(a: Array[Thunk], b: Array[Thunk]): Array[Thunk] =
    val r = new Array[Thunk](a.length + b.length)
    System.arraycopy(a, 0, r, 0, a.length)
    System.arraycopy(b, 0, r, a.length, b.length)
    r
