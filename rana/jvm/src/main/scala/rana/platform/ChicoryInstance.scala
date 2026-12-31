package rana.platform

import com.dylibso.chicory.runtime.{HostFunction, ImportValues, Instance, WasmFunctionHandle}
import com.dylibso.chicory.wasm.Parser as WasmParser
import com.dylibso.chicory.wasm.types.{ExternalType, FunctionImport, FunctionType, ValType}
import scala.jdk.CollectionConverters.*

/** A wasm extension module run with Chicory, called in the passing format version 2:
  * argument bytes go to memory obtained with `alloc`, the function returns the offset of (offset, length) of the
  * result bytes; `dealloc`, if exported, releases both areas.
  *
  * As in the OCaml rana (wasmhost): functions declared without Io, of a module without imports, get a fresh instance
  * per call; functions declared with Io, and every function of a module with imports, share one instance kept for the
  * whole run. `_initialize`, if exported, is called once on each new instance. Imports from wasi_snapshot_preview1
  * are Chicory's WASI 0.1 (preview1), set up as the OCaml rana sets up wasmtime: the arguments and environment of
  * the program, its standard input, output and error, and the current folder preopened as "." for reading and
  * writing. */
final class ChicoryInstance(bytes: Array[Byte], compiled: Boolean = !Platform.isNative, fresh: Boolean = true,
                            machine: Option[ChicoryInstance.Factory] = None) extends WasmInstance:
  private val (module, factory) = ChicoryInstance.prepared(bytes, compiled, machine)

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

  private var wasiArgs: Seq[String] = Nil
  private var wasiEnv: Seq[String] = Nil
  private var wasiOut: Array[Byte] => Unit = _ => ()
  private var wasiErr: Array[Byte] => Unit = _ => ()

  def setWasi(args: Seq[String], env: Seq[String], out: Array[Byte] => Unit, err: Array[Byte] => Unit): Unit =
    wasiArgs = args
    wasiEnv = env
    wasiOut = out
    wasiErr = err

  /** WASI for the kept instance (made when it is) */
  private def wasiFunctions(): Map[String, com.dylibso.chicory.runtime.HostFunction] =
    def stream(f: Array[Byte] => Unit): java.io.OutputStream = new java.io.OutputStream:
      def write(b: Int): Unit = f(Array(b.toByte))
      override def write(b: Array[Byte], off: Int, len: Int): Unit = f(java.util.Arrays.copyOfRange(b, off, off + len))
    val o = rana.platform.wasi.WasiOptions.builder()
      .withArguments(wasiArgs.asJava)
      .withStdin(Platform.stdinStream)
      .withStdout(stream(wasiOut))
      .withStderr(stream(wasiErr))
      .withDirectory(".", java.nio.file.Paths.get("."))
      .withThrowOnExit0(true)
    wasiEnv.foreach { kv =>
      val i = kv.indexOf('=')
      if i > 0 then o.withEnvironment(kv.substring(0, i), kv.substring(i + 1))
    }
    val w = rana.platform.wasi.WasiPreview1.builder().withOptions(o.build()).build()
    w.toHostFunctions().map(h => h.name() -> h).toMap

  private def typeOf(f: FunctionImport): FunctionType = module.typeSection().getType(f.typeIndex())

  /** imports: WASI 0.1; with `traps`, or for other modules, a function that traps when called */
  private def importValues(traps: Boolean): ImportValues =
    lazy val wasi = wasiFunctions()
    val fns = importList.map { f =>
      if !traps && f.module() == "wasi_snapshot_preview1" && wasi.contains(f.name()) then wasi(f.name())
      else
        val h: WasmFunctionHandle = new WasmFunctionHandle:
          def apply(i: Instance, a: Long*): Array[Long] =
            throw new com.dylibso.chicory.runtime.TrapException(s"the import ${f.module()}.${f.name()} is not provided")
        new HostFunction(f.module(), f.name(), typeOf(f), h): com.dylibso.chicory.runtime.ImportFunction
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

  /** one call at a time: the instance kept for Io calls (and the standard extension's) is shared by the requests
    * that rana serve runs at once */
  def call(fname: String, args: Array[Byte], io: Boolean): WasmOutcome = synchronized(callOne(fname, args, io))

  private def callOne(fname: String, args: Array[Byte], io: Boolean): WasmOutcome =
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
    case x: rana.platform.wasi.WasiExitException => Some(x.exitCode())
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

object ChicoryInstance:
  type Factory = java.util.function.Function[Instance, com.dylibso.chicory.runtime.Machine]

  // Parsing a module and translating it to JVM bytecode are done once per process for the same bytes (a program
  // loaded again, in the REPL, the language server or RANA_REPEAT); instances are still made per program.
  // compiled: Chicory translates the module to JVM bytecode (the JIT then compiles it); otherwise Chicory
  // interprets it. Functions too large for a JVM method are interpreted; Chicory would print a warning for each to
  // standard error, so it is silenced. The native version cannot define classes while it runs, so there `compiled`
  // is false for extern modules (Platform.isNative); the standard regex extension is translated at build time
  // (rana.GenRegexClasses) and comes as `machine` (StdRegex).
  private val done = new java.util.LinkedHashMap[String, (com.dylibso.chicory.wasm.WasmModule, Option[Factory])](16, 0.75f, true):
    override def removeEldestEntry(e: java.util.Map.Entry[String, (com.dylibso.chicory.wasm.WasmModule, Option[Factory])]): Boolean =
      size() > 16

  def prepared(bytes: Array[Byte], compiled: Boolean, machine: Option[Factory])
      : (com.dylibso.chicory.wasm.WasmModule, Option[Factory]) =
    val key = java.util.HexFormat.of().formatHex(java.security.MessageDigest.getInstance("SHA-256").digest(bytes)) +
      (if machine.isDefined then "m" else if compiled then "c" else "i")
    done.synchronized { Option(done.get(key)) }.getOrElse {
      val module = WasmParser.parse(bytes)
      val factory =
        if machine.isDefined then machine
        else if compiled then
          Some(com.dylibso.chicory.compiler.MachineFactoryCompiler.builder(module)
            .withInterpreterFallback(com.dylibso.chicory.compiler.InterpreterFallback.SILENT).compile())
        else None
      done.synchronized { done.put(key, (module, factory)) }
      (module, factory)
    }

/** The standard regex extension's machine: the classes rana.GenRegexClasses made at build time (in the jar, and in
  * the native image with the constructor listed for reflection in META-INF/native-image). None if they are not
  * there (a build without them), and the module is then translated or interpreted as an extern module is. */
object StdRegex:
  lazy val factory: Option[ChicoryInstance.Factory] =
    try
      val ctor = Class.forName("rana.stdext.RegexMachine").getConstructor(classOf[Instance])
      Some((i: Instance) => ctor.newInstance(i).asInstanceOf[com.dylibso.chicory.runtime.Machine])
    catch case _: ReflectiveOperationException | _: LinkageError => None
