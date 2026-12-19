package rana

/** A source text, held as code points. Offsets count code points; columns are 1-based code point counts (as in the
  * reference "Diagnostics"). */
final class Source(val name: String, val text: String):
  lazy val cps: Array[Int] = Cp.array(text)
  lazy val lineStarts: Array[Int] =
    val b = scala.collection.mutable.ArrayBuffer(0)
    var i = 0
    while i < cps.length do
      if cps(i) == '\n' then b += i + 1
      i += 1
    b.toArray

  /** line (1-based) and the offset where it starts */
  def lineOf(off: Int): (Int, Int) =
    var lo = 0
    var hi = lineStarts.length - 1
    while lo < hi do
      val mid = (lo + hi + 1) / 2
      if lineStarts(mid) <= off then lo = mid else hi = mid - 1
    (lo + 1, lineStarts(lo))

  def lineText(ln: Int): String =
    val start = lineStarts(ln - 1)
    var stop = start
    while stop < cps.length && cps(stop) != '\n' do stop += 1
    Cp.slice(cps, start, stop)

  def slice(a: Int, b: Int): String = Cp.slice(cps, a, b)

/** A position: a source and a code point offset in it. */
final case class Pos(src: Source, off: Int):
  def line: Int = src.lineOf(off)._1
  def col: Int = { val (_, s) = src.lineOf(off); off - s + 1 }
  override def toString = s"${src.name}:$line:$col"

object Pos:
  val none: Pos = Pos(new Source("<none>", ""), 0)
