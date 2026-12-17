package rana.platform

import com.dylibso.chicory.runtime.Instance
import com.dylibso.chicory.wasm.Parser as WasmParser

/** A wasm extension module instantiated with Chicory, called in the passing format version 2:
  * argument bytes go to memory obtained with `alloc`, the function returns the offset of (offset, length) of the
  * result bytes; `dealloc`, if exported, releases both areas. */
final class ChicoryInstance(bytes: Array[Byte], compiled: Boolean = true, fresh: Boolean = true) extends WasmInstance:
  private val module = WasmParser.parse(bytes)
  // compiled: Chicory translates the module to JVM bytecode once, at load time (the JIT then compiles it);
  // otherwise Chicory interprets it. The translation is shared by every instance of the module.
  private val factory =
    if compiled then Some(com.dylibso.chicory.compiler.MachineFactoryCompiler.compile(module)) else None
  private def instantiate(): Instance =
    val b = Instance.builder(module)
    factory.foreach(f => b.withMachineFactory(f))
    b.build()

  // fresh: every call starts from the freshly loaded state (reference "Extensions": functions declared without Io);
  // otherwise one instance is kept (functions declared with Io)
  private var kept: Instance = null
  private def inst: Instance =
    if fresh then instantiate()
    else
      if kept == null then kept = instantiate()
      kept

  private val version: Int =
    try inst.`export`("ranuncula_abi_version").apply()(0).toInt
    catch case _: Exception => -1
  if version != 2 then throw new IllegalArgumentException(s"the module's passing format version is $version, not 2")

  def exports: Seq[String] =
    val sec = module.exportSection()
    (0 until sec.exportCount()).map(i => sec.getExport(i).name())

  /** for measurements: a call without arguments, and passing argument bytes alone */
  def rawCall(fname: String): Long = inst.`export`(fname).apply()(0)
  def allocWrite(args: Array[Byte]): Unit =
    val inst = this.inst
    val p = inst.`export`("alloc").apply(args.length.toLong)(0).toInt
    inst.memory().write(p, args)

  private lazy val hasDealloc = exports.contains("dealloc")

  def call(fname: String, args: Array[Byte]): Array[Byte] =
    val inst = this.inst
    val mem = inst.memory()
    val p = inst.`export`("alloc").apply(args.length.toLong)(0).toInt
    mem.write(p, args)
    val r = inst.`export`(fname).apply(p.toLong, args.length.toLong)(0).toInt
    val pos = mem.readInt(r)
    val len = mem.readInt(r + 4)
    val out = mem.readBytes(pos, len)
    if hasDealloc then
      val d = inst.`export`("dealloc")
      d.apply(p.toLong, args.length.toLong)
      d.apply(pos.toLong, len.toLong)
    out
