package rana.platform

import com.dylibso.chicory.runtime.Instance
import com.dylibso.chicory.wasm.Parser as WasmParser

/** A wasm extension module instantiated with Chicory, called in the passing format version 2:
  * argument bytes go to memory obtained with `alloc`, the function returns the offset of (offset, length) of the
  * result bytes; `dealloc`, if exported, releases both areas. */
final class ChicoryInstance(bytes: Array[Byte], compiled: Boolean = true) extends WasmInstance:
  private val module = WasmParser.parse(bytes)
  // compiled: Chicory translates the module to JVM bytecode when loading (the JIT then compiles it);
  // otherwise Chicory interprets it
  private val inst: Instance =
    val b = Instance.builder(module)
    if compiled then b.withMachineFactory(com.dylibso.chicory.compiler.MachineFactoryCompiler.compile(_)).build() else b.build()

  private val version: Int =
    try inst.`export`("ranuncula_abi_version").apply()(0).toInt
    catch case _: Exception => -1
  if version != 2 then throw new IllegalArgumentException(s"the module's passing format version is $version, not 2")

  def exports: Seq[String] =
    val sec = module.exportSection()
    (0 until sec.exportCount()).map(i => sec.getExport(i).name())

  def call(fname: String, args: Array[Byte]): Array[Byte] =
    val mem = inst.memory()
    val p = inst.`export`("alloc").apply(args.length.toLong)(0).toInt
    mem.write(p, args)
    val r = inst.`export`(fname).apply(p.toLong, args.length.toLong)(0).toInt
    val pos = mem.readInt(r)
    val len = mem.readInt(r + 4)
    val out = mem.readBytes(pos, len)
    if exports.contains("dealloc") then
      val d = inst.`export`("dealloc")
      d.apply(p.toLong, args.length.toLong)
      d.apply(pos.toLong, len.toLong)
    out
