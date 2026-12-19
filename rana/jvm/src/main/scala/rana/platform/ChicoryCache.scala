package rana.platform

import com.dylibso.chicory.compiler.Cache
import java.nio.charset.StandardCharsets.UTF_8

/** Chicory's translation of wasm modules to JVM classes, saved at build time (rana.GenRegexCache) for the standard
  * regex extension, so that loading it does not translate it again. Format of the resource /rana/stdext-regex.chicory
  * and of the file the build writes: u32 length of the key, the key (Chicory's hash of the module, UTF-8), the
  * translation. Another module, or another version of Chicory, gives another key and is translated as before. */
object ChicoryCache:
  val resource = "/rana/stdext-regex.chicory"

  private lazy val saved: Option[(String, Array[Byte])] =
    Option(getClass.getResourceAsStream(resource)).flatMap { in =>
      try
        val b = in.readAllBytes()
        val n = java.nio.ByteBuffer.wrap(b).getInt(0)
        Some((new String(b, 4, n, UTF_8), b.drop(4 + n)))
      catch case _: Exception => None
      finally in.close()
    }

  /** reads the saved translation; translations of other modules are not kept */
  val bundled: Cache = new Cache:
    def get(key: String): Array[Byte] = saved.collect { case (k, v) if k == key => v }.orNull
    def putIfAbsent(key: String, value: Array[Byte]): Unit = ()

  /** a cache that writes the translation to `out` (the build step) */
  def writingTo(out: java.nio.file.Path): Cache = new Cache:
    def get(key: String): Array[Byte] = null
    def putIfAbsent(key: String, value: Array[Byte]): Unit =
      val k = key.getBytes(UTF_8)
      val bb = java.nio.ByteBuffer.allocate(4 + k.length + value.length)
      bb.putInt(k.length).put(k).put(value)
      Option(out.getParent).foreach(java.nio.file.Files.createDirectories(_))
      java.nio.file.Files.write(out, bb.array())
