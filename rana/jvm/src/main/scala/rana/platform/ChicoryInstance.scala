package rana.platform

import com.dylibso.chicory.runtime.{HostFunction, ImportValues, Instance, WasmFunctionHandle}
import com.dylibso.chicory.wasm.Parser as WasmParser
import com.dylibso.chicory.wasm.types.{ExternalType, FunctionImport, FunctionType, ValType}
import java.nio.charset.StandardCharsets.UTF_8
import scala.jdk.CollectionConverters.*

/** A wasm extension module run with Chicory, called in the passing format version 2:
  * argument bytes go to memory obtained with `alloc`, the function returns the offset of (offset, length) of the
  * result bytes; `dealloc`, if exported, releases both areas.
  *
  * As in the OCaml rana (wasmhost): functions declared without Io, of a module without imports, get a fresh instance
  * per call; functions declared with Io, and every function of a module with imports, share one instance kept for the
  * whole run. `_initialize`, if exported, is called once on each new instance. Imports from wasi_snapshot_preview1
  * are provided by [[Wasi]]. */
final class ChicoryInstance(bytes: Array[Byte], compiled: Boolean = true, fresh: Boolean = true,
                            cache: com.dylibso.chicory.compiler.Cache = ChicoryCache.bundled) extends WasmInstance:
  private val module = WasmParser.parse(bytes)
  // compiled: Chicory translates the module to JVM bytecode once, at load time (the JIT then compiles it);
  // otherwise Chicory interprets it. The translation is shared by every instance of the module. Functions too large
  // for a JVM method are interpreted; Chicory would print a warning for each to standard error, so it is silenced.
  // The translation of the standard regex extension comes from the build (ChicoryCache).
  private val factory =
    if compiled then
      Some(com.dylibso.chicory.compiler.MachineFactoryCompiler.builder(module)
        .withInterpreterFallback(com.dylibso.chicory.compiler.InterpreterFallback.SILENT).withCache(cache).compile())
    else None

  private val importList: Seq[FunctionImport] =
    val sec = module.importSection()
    (0 until sec.importCount()).map(sec.getImport).collect { case f: FunctionImport => f }
  private val allImports: Seq[(String, String)] =
    val sec = module.importSection()
    (0 until sec.importCount()).map(i => (sec.getImport(i).module(), sec.getImport(i).name()))

  def imports: Seq[(String, String)] = allImports

  val exports: Seq[String] =
    val sec = module.exportSection()
    (0 until sec.exportCount()).map(sec.getExport).filter(_.exportType() == ExternalType.FUNCTION).map(_.name())

  private val wasi = new Wasi

  def setWasi(args: Seq[String], env: Seq[String], out: Array[Byte] => Unit, err: Array[Byte] => Unit): Unit =
    wasi.args = args.map(_.getBytes(UTF_8))
    wasi.env = env.map(_.getBytes(UTF_8))
    wasi.out = out
    wasi.err = err

  private def typeOf(f: FunctionImport): FunctionType = module.typeSection().getType(f.typeIndex())

  /** imports: WASI from [[Wasi]]; with `traps`, any import is a function that traps when called */
  private def importValues(traps: Boolean): ImportValues =
    val fns = importList.map { f =>
      val t = typeOf(f)
      val h: WasmFunctionHandle =
        if !traps && f.module() == "wasi_snapshot_preview1" then wasi.handle(f.name(), t)
        else Wasi.fn((_, _) => throw new com.dylibso.chicory.runtime.TrapException(s"the import ${f.module()}.${f.name()} is not provided"))
      new HostFunction(f.module(), f.name(), t, h): com.dylibso.chicory.runtime.ImportFunction
    }
    ImportValues.builder().withFunctions(fns.asJava).build()

  private def instantiate(traps: Boolean = false): Instance =
    val b = Instance.builder(module).withStart(false).withImportValues(importValues(traps))
    factory.foreach(f => b.withMachineFactory(f))
    b.build()

  private def initialize(inst: Instance): Unit =
    if exports.contains("_initialize") then inst.`export`("_initialize").apply()

  private var kept: Instance = null
  private def keptInstance: Instance =
    if kept == null then
      val i = instantiate()
      initialize(i)
      kept = i
    kept

  def abiVersion: WasmAbi =
    val sec = module.exportSection()
    val exp = (0 until sec.exportCount()).map(sec.getExport)
      .find(e => e.name() == "ranuncula_abi_version" && e.exportType() == ExternalType.FUNCTION)
    exp match
      case None => WasmAbi.Missing
      case Some(e) =>
        val t = module.typeSection().getType(funcTypeIndex(e.index().toInt))
        if !t.params().isEmpty || t.returns().asScala.toList != List(ValType.I32) then WasmAbi.Missing
        else
          try WasmAbi.Version(instantiate(traps = true).`export`("ranuncula_abi_version").apply()(0).toInt)
          catch case scala.util.control.NonFatal(e) => WasmAbi.Trap(describe(e))

  /** the type index of the function with this index (imported functions come first) */
  private def funcTypeIndex(idx: Int): Int =
    if idx < importList.size then importList(idx).typeIndex()
    else module.functionSection().getFunctionType(idx - importList.size)

  private def describe(e: Throwable): String = Option(e.getMessage).filter(_.nonEmpty).getOrElse(e.getClass.getSimpleName)

  private val hasDealloc = exports.contains("dealloc")

  def call(fname: String, args: Array[Byte], io: Boolean): WasmOutcome =
    try
      val inst =
        if io || importList.nonEmpty then keptInstance
        else { val i = instantiate(); initialize(i); i }
      WasmOutcome.Done(callIn(inst, fname, args))
    catch
      case scala.util.control.NonFatal(e) =>
        exitIn(e) match
          case Some(c) => WasmOutcome.Exit(c)
          case None => WasmOutcome.Trap(describe(e))

  private def exitIn(e: Throwable): Option[Int] = e match
    case null => None
    case Wasi.Exit(c) => Some(c)
    case _ => if e.getCause eq e then None else exitIn(e.getCause)

  private final class Fail(msg: String) extends RuntimeException(msg)

  private def callIn(inst: Instance, fname: String, args: Array[Byte]): Array[Byte] =
    if !exports.contains("alloc") then throw new Fail("the module does not export alloc : (i32) -> i32")
    if !exports.contains(fname) then throw new Fail(s"the module does not export the function $fname : (i32, i32) -> i32")
    val mem = try inst.memory() catch case _: RuntimeException => null
    if mem == null then throw new Fail("the module does not export memory")
    val p = inst.`export`("alloc").apply(args.length.toLong)(0).toInt
    try mem.write(p, args) catch case _: RuntimeException => throw new Fail("the argument location is outside the memory")
    val r = inst.`export`(fname).apply(p.toLong, args.length.toLong)(0).toInt
    val (pos, len) =
      try (mem.readInt(r), mem.readInt(r + 4))
      catch case _: RuntimeException => throw new Fail("the result location is outside the memory")
    val out =
      try mem.readBytes(pos, len)
      catch case _: RuntimeException => throw new Fail("the result bytes are outside the memory")
    if hasDealloc then
      val d = inst.`export`("dealloc")
      d.apply(p.toLong, args.length.toLong)
      d.apply(pos.toLong, len.toLong)
    out

  // ---- for measurements (rana.PlatformCheck) ----
  private def measured: Instance = if fresh then { val i = instantiate(); initialize(i); i } else keptInstance
  /** a call without arguments */
  def rawCall(fname: String): Long = measured.`export`(fname).apply()(0)
  /** passing argument bytes alone */
  def allocWrite(args: Array[Byte]): Unit =
    val inst = measured
    val p = inst.`export`("alloc").apply(args.length.toLong)(0).toInt
    inst.memory().write(p, args)
  /** a call that returns the result bytes or throws */
  def call(fname: String, args: Array[Byte]): Array[Byte] = callIn(measured, fname, args)

/** The WASI 0.1 (preview1) functions given to extensions: arguments, environment variables, writing to standard
  * output and error, and proc_exit. Any other WASI function returns ENOSYS. */
final class Wasi:
  var args: Seq[Array[Byte]] = Nil
  var env: Seq[Array[Byte]] = Nil
  var out: Array[Byte] => Unit = _ => ()
  var err: Array[Byte] => Unit = _ => ()

  private val ESUCCESS = 0L
  private val EBADF = 8L
  private val ENOSYS = 52L

  private def sizes(items: Seq[Array[Byte]], inst: Instance, a: Array[Long]): Array[Long] =
    val m = inst.memory()
    m.writeI32(a(0).toInt, items.size)
    m.writeI32(a(1).toInt, items.map(_.length + 1).sum)
    Array(ESUCCESS)

  private def fill(items: Seq[Array[Byte]], inst: Instance, a: Array[Long]): Array[Long] =
    val m = inst.memory()
    var ptrs = a(0).toInt
    var buf = a(1).toInt
    items.foreach { b =>
      m.writeI32(ptrs, buf)
      m.write(buf, b)
      m.writeByte(buf + b.length, 0)
      ptrs += 4
      buf += b.length + 1
    }
    Array(ESUCCESS)

  def handle(name: String, t: FunctionType): WasmFunctionHandle = Wasi.fn((name match
    case "args_sizes_get" => (inst, a) => sizes(args, inst, a)
    case "args_get" => (inst, a) => fill(args, inst, a)
    case "environ_sizes_get" => (inst, a) => sizes(env, inst, a)
    case "environ_get" => (inst, a) => fill(env, inst, a)
    case "fd_write" => (inst, a) =>
      val m = inst.memory()
      val fd = a(0).toInt
      if fd != 1 && fd != 2 then Array(EBADF)
      else
        var iov = a(1).toInt
        var n = 0
        var k = 0
        while k < a(2).toInt do
          val base = m.readInt(iov)
          val len = m.readInt(iov + 4)
          val bytes = m.readBytes(base, len)
          if fd == 1 then out(bytes) else err(bytes)
          n += len
          iov += 8
          k += 1
        m.writeI32(a(3).toInt, n)
        Array(ESUCCESS)
    case "proc_exit" => (_, a) => throw Wasi.Exit(a(0).toInt)
    case _ => (_, _) => if t.returns().isEmpty then Array() else Array(ENOSYS)): (Instance, Array[Long]) => Array[Long])

object Wasi:
  def fn(f: (Instance, Array[Long]) => Array[Long]): WasmFunctionHandle = new WasmFunctionHandle:
    def apply(i: Instance, a: Long*): Array[Long] = f(i, a.toArray)
  /** proc_exit: ends the program with this code */
  final case class Exit(code: Int) extends RuntimeException(s"proc_exit $code", null, false, false)
