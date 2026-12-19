package rana

/** Build step: write Chicory's translation of the standard regex extension (rana.platform.ChicoryCache) to the file
  * given. usage: GenRegexCache FILE */
object GenRegexCache:
  def main(args: Array[String]): Unit =
    val f = java.nio.file.Paths.get(args(0))
    val bytes = java.util.Base64.getDecoder.decode(StdextRegex.base64)
    new rana.platform.ChicoryInstance(bytes, cache = rana.platform.ChicoryCache.writingTo(f))
    println(s"GenRegexCache: ${java.nio.file.Files.size(f)} bytes in $f")
