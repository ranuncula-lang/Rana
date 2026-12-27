package rana

import com.dylibso.chicory.compiler.InterpreterFallback
import com.dylibso.chicory.compiler.internal.{ByteClassCollector, Compiler}

/** Build step: Chicory's translation of the standard regex extension (stdext/regex.wasm) to JVM classes, written as
  * class files under the folder given, so that they are classes of the jar like any other. The JVM version and the
  * native version (GraalVM Native Image, which cannot define classes while it runs) both make the machine of the
  * extension from them (rana.platform.StdRegex). usage: GenRegexClasses DIR */
object GenRegexClasses:
  val mainClass = "rana.stdext.RegexMachine"

  def main(args: Array[String]): Unit =
    val dir = java.nio.file.Paths.get(args(0))
    val bytes = java.util.Base64.getDecoder.decode(StdextRegex.base64)
    val module = com.dylibso.chicory.wasm.Parser.parse(bytes)
    val result = Compiler.builder(module).withClassName(mainClass).withInterpreterFallback(InterpreterFallback.SILENT)
      .withClassCollectorFactory(() => new ByteClassCollector()).build().compile()
    var total = 0L
    result.classBytes().forEach { (name, b) =>
      val f = dir.resolve(name.replace('.', '/') + ".class")
      java.nio.file.Files.createDirectories(f.getParent)
      java.nio.file.Files.write(f, b)
      total += b.length
    }
    val interp = result.interpretedFunctions()
    println(s"GenRegexClasses: ${result.classBytes().size} classes, $total bytes in $dir" +
      (if interp.isEmpty then "" else s"; ${interp.size} functions interpreted"))
