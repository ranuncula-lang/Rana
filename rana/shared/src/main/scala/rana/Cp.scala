package rana

/** Code point helpers (String.codePoints is not available in Scala.js). */
object Cp:
  def array(s: String): Array[Int] =
    val out = new Array[Int](s.codePointCount(0, s.length))
    var i = 0
    var k = 0
    while i < s.length do
      val c = s.codePointAt(i)
      out(k) = c
      k += 1
      i += Character.charCount(c)
    out

  inline def foreach(s: String)(inline f: Int => Unit): Unit =
    var i = 0
    while i < s.length do
      val c = s.codePointAt(i)
      f(c)
      i += Character.charCount(c)

  def slice(cps: Array[Int], a: Int, b: Int): String =
    val sb = new java.lang.StringBuilder
    var i = a
    while i < b do { sb.appendCodePoint(cps(i)); i += 1 }
    sb.toString

  def str(c: Int): String = new String(Character.toChars(c))

  /** Decode UTF-8. Left: the offset of the first byte that is not part of valid UTF-8. */
  def decodeUtf8(b: Array[Byte]): Either[Int, String] =
    val sb = new java.lang.StringBuilder(b.length)
    var i = 0
    val n = b.length
    while i < n do
      val c0 = b(i) & 0xff
      if c0 < 0x80 then { sb.append(c0.toChar); i += 1 }
      else
        val (len, min) =
          if c0 >= 0xc2 && c0 <= 0xdf then (2, 0x80)
          else if c0 >= 0xe0 && c0 <= 0xef then (3, 0x800)
          else if c0 >= 0xf0 && c0 <= 0xf4 then (4, 0x10000)
          else return Left(i)
        if i + len > n then return Left(i)
        var cp = c0 & (0xff >> (len + 1))
        var k = 1
        while k < len do
          val c = b(i + k) & 0xff
          if (c & 0xc0) != 0x80 then return Left(i)
          cp = (cp << 6) | (c & 0x3f)
          k += 1
        if cp < min || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) then return Left(i)
        sb.appendCodePoint(cp)
        i += len
    Right(sb.toString)
