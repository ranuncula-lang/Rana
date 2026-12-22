package rana.eval

import rana.{Diag, StdextRegex}
import rana.core.{CtorInfo, ExternSpec, XSumT, XTy}
import rana.platform.{Platform, WasmAbi, WasmInstance, WasmOutcome}
import rana.text.TextFns
import scala.collection.mutable

/** Passing values to wasm extensions and calling them (a port of Rana's extern.ml), and the standard extension
  * for regular expressions. Writing and reading use their own stacks, so long lists do not use the host stack. */
object Extern:
  import XTy.*

  /** the passing format version Rana supports (reference "Extensions" D55) */
  val abiSupported = 2

  // ---- writing ----
  private def u32(b: mutable.ArrayBuilder.ofByte, v: Int): Unit =
    var i = 0
    while i < 4 do { b += ((v >>> (8 * i)) & 0xff).toByte; i += 1 }

  def encode(m: Machine, vals: List[(Thunk, XTy)]): Array[Byte] =
    val b = new mutable.ArrayBuilder.ofByte
    var stack = vals
    while stack.nonEmpty do
      val (th, ty) = stack.head
      stack = stack.tail
      ty match
        case XNum =>
          // sign, magnitude of the numerator, denominator (reduced; 1 or more)
          val x = m.force(th) match
            case n: Num => n
            case _ => Diag.internal("not a Num")
          val num = Num.num(x)
          def mag(z: Platform.Big): Unit =
            val bs = Platform.big.magnitudeLE(z)
            u32(b, bs.length)
            b ++= bs
          b += (if Platform.big.signum(num) < 0 then 1 else 0).toByte
          mag(num)
          mag(Num.den(x))
        case XFloat =>
          m.force(th) match
            case f: FloatV =>
              val x = java.lang.Double.doubleToRawLongBits(f.v)
              var i = 0
              while i < 8 do { b += ((x >>> (8 * i)) & 0xff).toByte; i += 1 }
            case _ => Diag.internal("not a Float")
        case XText =>
          m.force(th) match
            case t: Text => val bs = TextFns.utf8(t.s); u32(b, bs.length); b ++= bs
            case _ => Diag.internal("not a Text")
        case XBytes =>
          m.force(th) match
            case x: BytesV => u32(b, x.b.length); b ++= x.b
            case _ => Diag.internal("not a Bytes")
        case XSum(s) =>
          m.force(th) match
            case c: Con =>
              val k = c.info.tag
              u32(b, k)
              stack = c.fields.toList.zip(s.ctors(k)) ++ stack
            case _ => Diag.internal("a sum type value is not a constructor")
    b.result()

  // ---- reading ----
  final class Mismatch extends Exception(null, null, false, false)

  def decode(ty: XTy, bytes: Array[Byte]): Value =
    var pos = 0
    val n = bytes.length
    def need(k: Long): Unit = if k < 0 || pos + k > n then throw new Mismatch
    def u32(): Long =
      need(4)
      var v = 0L
      var i = 3
      while i >= 0 do { v = (v << 8) | (bytes(pos + i) & 0xff); i -= 1 }
      pos += 4
      v
    def take(len: Long): Array[Byte] =
      need(len)
      val r = java.util.Arrays.copyOfRange(bytes, pos, pos + len.toInt)
      pos += len.toInt
      r
    // a constructor being built: its info, field types not yet read, fields read (reversed)
    final class Frame(val info: CtorInfo, var rest: List[XTy], var acc: List[Thunk])
    var frames: List[Frame] = Nil
    var result: Value = null
    def deliver(v0: Value): Unit =
      var v = v0
      var go = true
      while go do
        frames match
          case Nil => result = v; go = false
          case f :: up =>
            f.acc = Thunk.done(v) :: f.acc
            if f.rest.isEmpty then
              frames = up
              v = new Con(f.info, f.acc.reverse.toArray)
            else go = false
    var cur = ty
    while result == null do
      cur match
        case XNum =>
          need(1)
          val c = bytes(pos)
          if c != 0 && c != 1 then throw new Mismatch
          pos += 1
          val num = Platform.big.ofMagnitudeLE(take(u32()))
          val den = Platform.big.ofMagnitudeLE(take(u32()))
          if Platform.big.isZero(den) then throw new Mismatch
          deliver(Num.make(if c == 1 then Platform.big.neg(num) else num, den))
        case XFloat =>
          need(8)
          var x = 0L
          var i = 7
          while i >= 0 do { x = (x << 8) | (bytes(pos + i) & 0xff); i -= 1 }
          pos += 8
          deliver(new FloatV(java.lang.Double.longBitsToDouble(x)))
        case XText =>
          TextFns.decodeUtf8(take(u32())) match
            case Some(s) => deliver(new Text(s))
            case None => throw new Mismatch
        case XBytes => deliver(new BytesV(take(u32())))
        case XSum(s) =>
          val k = u32()
          if k >= s.ctors.length then throw new Mismatch
          s.ctors(k.toInt) match
            case Nil => deliver(new Con(s.infos(k.toInt), Machine.NoArgs))
            case fts => frames = new Frame(s.infos(k.toInt), fts, Nil) :: frames
      if result == null then
        frames match
          case f :: _ if f.rest.nonEmpty => cur = f.rest.head; f.rest = f.rest.tail
          case _ => throw new Mismatch
    if pos != n then throw new Mismatch
    result

  // ---- calling modules ----
  /** instances whose WASI arguments, environment and output are set (on their first call) */
  private val wasiSet = java.util.Collections.newSetFromMap(new java.util.IdentityHashMap[WasmInstance, java.lang.Boolean]())

  /** arguments and environment variables as io.args and io.env see them (N41): argv[0] is the module path as written */
  private def prepare(rt: Runtime, w: WasmInstance, shown: String): Unit =
    if !wasiSet.contains(w) then
      wasiSet.add(w)
      val env = Platform.environment().collect { case (k, v) if Platform.getenv(k).contains(v) => s"$k=$v" }
      w.setWasi(shown :: rt.args, env, b => rt.output.outBytes(b), b => rt.output.errBytes(b))

  def callModule(m: Machine, rt: Runtime, w: WasmInstance, shown: String, io: Boolean, what: String, fname: String,
                 args: List[(Thunk, XTy)], ret: XTy): Value =
    val bytes = encode(m, args)
    prepare(rt, w, shown)
    w.call(fname, bytes, io) match
      case WasmOutcome.Done(out) =>
        try decode(ret, out)
        catch
          case _: Mismatch | _: IndexOutOfBoundsException =>
            Diag.runtimeCode("R0007", s"the bytes returned by the wasm function $what do not match the declared type")
      case WasmOutcome.Trap(msg) => Diag.runtimeCode("R0008", s"the wasm function $what trapped: $msg")
      case WasmOutcome.Exit(c) => throw new ExitCode(if c >= 0 && c <= 255 then c else 1)

  /** the value of a function declared with `extern`: called once all arguments are there (if it returns Io, when that
    * Io runs) */
  def externValue(rt: Runtime, x: ExternSpec): Value = externValue(rt, x.module, x.shown, x.what, x.fname, x.args, x.ret, x.io)

  def externValue(rt: Runtime, w: WasmInstance, shown: String, what: String, fname: String, argTys: List[XTy], ret: XTy,
                  io: Boolean): Value =
    def run(m: Machine, a: Array[Thunk]): Value = callModule(m, rt, w, shown, io, what, fname, a.toList.zip(argTys), ret)
    if io then
      val act = new Action(what, false, (m, a) => run(m, a))
      if argTys.isEmpty then new IoAct(act, Machine.NoArgs)
      else new PrimV(new PrimDef(what, argTys.length, 0, (_, a) => new IoAct(act, a)), Machine.NoArgs)
    else new PrimV(new PrimDef(what, argTys.length, 0, (m, a) => run(m, a)), Machine.NoArgs)

  // ---- loading modules: each file once per program ----
  private val modules = mutable.HashMap[String, WasmInstance]()
  /** the folder relative module paths start from (the program's folder) */
  var baseDir: String = "."

  def reset(): Unit =
    modules.clear()
    wasiSet.clear()

  def checkAbi(shown: String, w: WasmInstance): Either[(String, String), Unit] = w.abiVersion match
    case WasmAbi.Version(v) if v == abiSupported => Right(())
    case WasmAbi.Version(v) =>
      Left(("E0701", s"the module `$shown` uses ABI version $v (ranuncula_abi_version); Rana supports $abiSupported"))
    case WasmAbi.Missing =>
      Left(("E0702", s"the module `$shown` does not export ranuncula_abi_version : () -> i32, which returns its ABI version"))
    case WasmAbi.Trap(e) => Left(("E0703", s"cannot call ranuncula_abi_version of the module `$shown`: $e"))

  /** load a module file: (code, message) on failure */
  def loadModule(shown: String, path: String): Either[(String, String), WasmInstance] =
    modules.get(path) match
      case Some(w) => Right(w)
      case None =>
        Platform.readModule(path) match
          case Left(_) => Left(("E0704", s"cannot read the module file `$shown`"))
          case Right(bytes) =>
            Platform.wasmLoad(bytes) match
              case Left(e) => Left(("E0705", s"cannot load the module file `$shown` as wasm: $e"))
              case Right(w) =>
                checkAbi(shown, w).map { _ => modules(path) = w; w }

  // ---- the standard extension: regular expressions (reference "Regular expressions") ----
  private lazy val regexModule: WasmInstance =
    Platform.wasmLoadStd("stdext/regex", java.util.Base64.getDecoder.decode(StdextRegex.base64)) match
      case Right(w) => checkAbi("regex", w).fold(e => Diag.internal(e._2), _ => w)
      case Left(e) => Diag.internal("cannot load the standard extension regex: " + e)

  private def textArgs(ts: String*): Array[Byte] =
    val b = new mutable.ArrayBuilder.ofByte
    ts.foreach { t => val bs = TextFns.utf8(t); u32(b, bs.length); b ++= bs }
    b.result()

  // Compiled patterns (answer to P3). The standard extension keeps one instance (it is called as with Io), compiles
  // a pattern once and gives it a number; a Regex value keeps that number (RegexV.id), and the same pattern text
  // always gets the same number. Results do not depend on this state.
  private val patternIds = mutable.HashMap[String, Int]()

  private def regexCall(fname: String, bytes: Array[Byte]): Array[Byte] =
    regexModule.call(fname, bytes, true) match
      case WasmOutcome.Done(out) => out
      case WasmOutcome.Trap(msg) => Diag.runtimeCode("R0008", s"the wasm function regex.$fname trapped: $msg")
      case WasmOutcome.Exit(_) => Diag.internal("the standard extension exited")

  /** the number of the compiled pattern, or a description if the pattern is invalid */
  def patternId(pat: String): Either[String, Int] = synchronized {
    patternIds.get(pat) match
      case Some(i) => Right(i)
      case None =>
        // Result Num Text: ok is tag 0 followed by a Num (sign byte, magnitude, denominator 1)
        val out = regexCall("new_pattern", textArgs(pat))
        val bb = java.nio.ByteBuffer.wrap(out).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        try
          if bb.getInt(0) == 0 then
            val k = bb.getInt(5)
            var id = 0
            var i = 0
            while i < k do { id |= (out(9 + i) & 0xff) << (8 * i); i += 1 }
            patternIds(pat) = id
            Right(id)
          else
            val n = bb.getInt(4)
            Left(TextFns.decodeLossy(out.slice(8, 8 + n)))
        catch case _: IndexOutOfBoundsException =>
          Diag.runtimeCode("R0007", "the bytes returned by the wasm function regex.new_pattern do not match the declared type")
  }

  /** a description if the pattern is invalid (also the syntax-stage check of regex literals, which compiles the
    * pattern for later use) */
  def regexError(pat: String): Option[String] = patternId(pat).left.toOption

  // passing types of prelude types; with rt == null the constructors are placeholders (only the tag is read)
  private def info(rt: Runtime, name: String, tag: Int, arity: Int): CtorInfo =
    if rt == null then CtorInfo(name, "", tag, arity) else rt.ctors.getOrElse(name, Diag.internal(s"the prelude does not define $name"))
  private def sum(rt: Runtime, name: String, ctors: (String, List[XTy])*): XSumT =
    val s = new XSumT(name)
    s.ctors = ctors.map(_._2).toArray
    s.infos = ctors.zipWithIndex.map { case ((c, fs), i) => info(rt, c, i, fs.length) }.toArray
    s
  private def unitSum(rt: Runtime) = sum(rt, "Unit", "Unit" -> Nil)
  private def resultSum(rt: Runtime, a: XTy, e: XTy) = sum(rt, "Result", "Ok" -> List(a), "Err" -> List(e))

  /** the Regex built-ins, calling the standard extension */
  def regexPrims(rt: Runtime): List[(String, Int, (Machine, Array[Thunk]) => Value)] =
    val xBool = XSum(sum(rt, "Bool", "True" -> Nil, "False" -> Nil))
    def xMaybe(t: XTy) = XSum(sum(rt, "Maybe", "None" -> Nil, "Some" -> List(t)))
    def xList(t: XTy) =
      val s = new XSumT("List")
      s.ctors = Array(Nil, List(t, XSum(s)))
      s.infos = Array(info(rt, "Nil", 0, 0), info(rt, "Cons", 1, 2))
      XSum(s)
    val xPair = XSum(sum(rt, "Pair", "Pair" -> List(XText, XText)))
    // the pattern goes as the raw u32 number of its compiled pattern, the other arguments as Text
    def std(m: Machine, fname: String, a: Array[Thunk], ret: XTy): Value =
      val r = m.force(a(0)) match
        case r: RegexV => r
        case _ => Diag.internal("not a Regex")
      if r.id < 0 then r.id = patternId(r.pat).fold(e => Diag.internal(s"an invalid pattern in a Regex: $e"), i => i)
      val b = new mutable.ArrayBuilder.ofByte
      u32(b, r.id)
      b ++= encode(m, a.toList.tail.map(t => (t, XText)))
      val out = synchronized { regexCall(fname + "_id", b.result()) }
      rt.checkAlloc(out.length.toDouble)
      try decode(ret, out)
      catch
        case _: Mismatch | _: IndexOutOfBoundsException =>
          Diag.runtimeCode("R0007", s"the bytes returned by the wasm function regex.${fname}_id do not match the declared type")
    def txt(m: Machine, t: Thunk): String = m.force(t) match
      case x: Text => x.s
      case _ => Diag.internal("not a Text")
    List(
      ("Regex.compile", 1, (m, a) =>
        val pat = txt(m, a(0))
        patternId(pat) match
          case Right(id) => val r = new RegexV(pat); r.id = id; rt.ok(r)
          case Left(msg) => rt.errV(rt.error("InvalidRegex", new Text(msg)))),
      ("Regex.matches?", 2, (m, a) => std(m, "matches", a, xBool)),
      ("Regex.find", 2, (m, a) => std(m, "find", a, xMaybe(XText))),
      ("Regex.find-all", 2, (m, a) => std(m, "find_all", a, xList(XText))),
      ("Regex.groups", 2, (m, a) => std(m, "groups", a, xMaybe(xList(xMaybe(XText))))),
      // the extension returns pairs sorted by name; the implementation turns them into Map Text Text (D43)
      ("Regex.named-groups", 2, (m, a) =>
        std(m, "named_groups", a, xMaybe(xList(xPair))) match
          case c: Con if c.info.tag == 1 =>
            val items = mutable.ArrayBuffer[(Thunk, Thunk)]()
            var l = m.force(c.fields(0))
            while l.isInstanceOf[Con] && l.asInstanceOf[Con].info.tag == 1 do
              val cell = l.asInstanceOf[Con]
              val p = m.force(cell.fields(0)).asInstanceOf[Con]
              items += ((p.fields(0), p.fields(1)))
              l = m.force(cell.fields(1))
            rt.someV(new TreeV(Coll.ofSorted(items.toIndexedSeq)))
          case _ => rt.none),
      ("Regex.replace", 3, (m, a) => std(m, "replace", a, XText)),
      ("Regex.split", 2, (m, a) => std(m, "split", a, xList(XText)))
    )
