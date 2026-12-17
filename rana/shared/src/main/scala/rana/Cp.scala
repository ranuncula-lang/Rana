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
