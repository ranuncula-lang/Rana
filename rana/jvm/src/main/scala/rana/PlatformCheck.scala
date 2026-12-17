package rana

import rana.platform.{ChicoryInstance, Platform}
import java.nio.{ByteBuffer, ByteOrder}

/** Checks of the JVM platform layer: `rana.PlatformCheck graphemes FILE | regex FILE.wasm | https URL`. */
object PlatformCheck:
  def main(args: Array[String]): Unit =
    val ok = args.toList match
      case List("graphemes", file) =>
        val (pass, total, fails) = GraphemeCheck.run(Platform.readFile(file))
        println(s"GraphemeBreakTest (rana.text.Grapheme, Unicode ${rana.text.UnicodeData.unicodeVersion}, Java ${System.getProperty("java.version")}): $pass/$total passed")
        fails.take(10).foreach(f => println("  FAIL " + f))
        pass == total
      case List("regex", file) => regex(file, compiled = true)
      case List("regex-interp", file) => regex(file, compiled = false)
      case List("https", url) =>
        Platform.httpGet(url).now match
          case Some(Right(Right(body))) => println(s"GET $url: ${body.length} chars, starts with ${body.take(40).replace("\n", " ")}"); true
          case other => println(s"GET $url failed: $other"); false
      case _ => println("usage: PlatformCheck graphemes FILE | regex FILE.wasm | https URL"); false
    System.exit(if ok then 0 else 1)

  // passing format version 2: little-endian u32 lengths, Text as length and UTF-8 bytes
  private def texts(ts: String*): Array[Byte] =
    val bs = ts.map(_.getBytes("UTF-8"))
    val b = ByteBuffer.allocate(bs.map(_.length + 4).sum).order(ByteOrder.LITTLE_ENDIAN)
    bs.foreach { x => b.putInt(x.length); b.put(x) }
    b.array()

  private final class Reader(bytes: Array[Byte]):
    private val b = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
    def u32(): Int = b.getInt()
    def text(): String = { val n = u32(); val a = new Array[Byte](n); b.get(a); new String(a, "UTF-8") }
    def textList(): List[String] = if u32() == 0 then Nil else { val t = text(); t :: textList() }

  private def regex(file: String, compiled: Boolean): Boolean =
    val t0 = System.nanoTime()
    val w = new ChicoryInstance(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(file)), compiled)
    val t1 = System.nanoTime()
    println(f"loaded $file with Chicory (${if compiled then "compiled to bytecode" else "interpreter"}) in ${(t1 - t0) / 1e6}%.0f ms; exports: ${w.exports.filterNot(_.startsWith("__")).mkString(" ")}")
    val compiledOk = Reader(w.call("compile", texts("[a-z]+[0-9]"))).u32() == 0
    val bad = Reader(w.call("compile", texts("(unclosed")))
    val badMsg = if bad.u32() == 1 then bad.text().linesIterator.next() else "?"
    val m1 = Reader(w.call("matches", texts("^[0-9]+$", "12345"))).u32() == 0
    val m2 = Reader(w.call("matches", texts("^[0-9]+$", "12a45"))).u32() == 0
    val all = Reader(w.call("find_all", texts("[0-9]+", "a1 b22 c333 日本4444"))).textList()
    val rep = Reader(w.call("replace", texts("(\\w+)@(\\w+)", "$2 at $1", "rei@example"))).text()
    println(s"compile ok: $compiledOk; invalid pattern: $badMsg")
    println(s"matches: $m1 $m2; find_all: $all; replace: $rep")
    val t2 = System.nanoTime()
    var k = 0
    while k < 1000 do { w.call("matches", texts("^[a-z]+@[a-z]+\\.[a-z]+$", "user@example.org")); k += 1 }
    println(f"1000 calls of matches: ${(System.nanoTime() - t2) / 1e6}%.0f ms")
    compiledOk && !m2 && m1 && all == List("1", "22", "333", "4444") && rep == "example at rei"
