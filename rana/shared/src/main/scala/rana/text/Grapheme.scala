package rana.text

/** Grapheme clusters (extended grapheme clusters of Unicode Standard Annex #29, Unicode 18.0), from the tables in
  * UnicodeData. Shared by every build so that results do not depend on the host's Unicode version.
  * A port of the OCaml build's src/grapheme.ml. */
object Grapheme:
  private final val Other = 0
  private final val CR = 1
  private final val LF = 2
  private final val Control = 3
  private final val Extend = 4
  private final val ZWJ = 5
  private final val RI = 6
  private final val Prepend = 7
  private final val SpacingMark = 8
  private final val L = 9
  private final val V = 10
  private final val T = 11
  private final val LV = 12
  private final val LVT = 13

  /** binary search in an array of closed ranges [first, last] sorted ascending */
  def inRanges(tbl: Array[Int], cp: Int): Boolean =
    var lo = 0
    var hi = tbl.length / 2 - 1
    while lo <= hi do
      val mid = (lo + hi) >>> 1
      if cp < tbl(2 * mid) then hi = mid - 1
      else if cp > tbl(2 * mid + 1) then lo = mid + 1
      else return true
    false

  private def gcbOf(cp: Int): Int =
    import UnicodeData.*
    if cp < 0x7f then (if cp == 0xd then CR else if cp == 0xa then LF else if cp < 0x20 then Control else Other)
    else if inRanges(gcbControl, cp) then Control
    else if inRanges(gcbExtend, cp) then Extend
    else if inRanges(gcbZwj, cp) then ZWJ
    else if inRanges(gcbRegionalIndicator, cp) then RI
    else if inRanges(gcbPrepend, cp) then Prepend
    else if inRanges(gcbSpacingmark, cp) then SpacingMark
    else if inRanges(gcbL, cp) then L
    else if inRanges(gcbV, cp) then V
    else if inRanges(gcbT, cp) then T
    else if inRanges(gcbLv, cp) then LV
    else if inRanges(gcbLvt, cp) then LVT
    else Other

  private final val INone = 0
  private final val IConsonant = 1
  private final val IExtend = 2
  private final val ILinker = 3

  private def incbOf(cp: Int): Int =
    if cp < 0x300 then INone
    else if inRanges(UnicodeData.incbConsonant, cp) then IConsonant
    else if inRanges(UnicodeData.incbLinker, cp) then ILinker
    else if inRanges(UnicodeData.incbExtend, cp) then IExtend
    else INone

  private def isExtPict(cp: Int): Boolean = cp >= 0xa9 && inRanges(UnicodeData.extendedPictographic, cp)

  /** start offsets (UTF-16 indices) of the clusters, followed by s.length */
  def bounds(s: String): Array[Int] =
    val n = s.length
    if n == 0 then return Array(0)
    val out = scala.collection.mutable.ArrayBuilder.make[Int]
    out += 0
    var i = 0
    var prev = -1
    var inEp = false        // GB11: inside ExtPict Extend*
    var afterLinker = false // GB9c: after a Linker, followed only by InCB=Extend
    var riRun = 0           // GB12/13: number of RI just before
    var epZwj = false
    while i < n do
      val cp = s.codePointAt(i)
      val cur = gcbOf(cp)
      if prev >= 0 then
        val noBreak =
          if prev == CR && cur == LF then true // GB3
          else if prev == Control || prev == CR || prev == LF then false // GB4
          else if cur == Control || cur == CR || cur == LF then false // GB5
          else if prev == L && (cur == L || cur == V || cur == LV || cur == LVT) then true // GB6
          else if (prev == LV || prev == V) && (cur == V || cur == T) then true // GB7
          else if (prev == LVT || prev == T) && cur == T then true // GB8
          else if cur == Extend || cur == ZWJ then true // GB9
          else if cur == SpacingMark then true // GB9a
          else if prev == Prepend then true // GB9b
          else if afterLinker && incbOf(cp) == IConsonant then true // GB9c
          else if epZwj && isExtPict(cp) then true // GB11
          else if prev == RI && cur == RI && riRun % 2 == 1 then true // GB12, GB13
          else false // GB999
        if !noBreak then out += i
      // update the state with this code point
      val epBefore = inEp
      inEp = isExtPict(cp) || (cur == Extend && inEp)
      incbOf(cp) match
        case ILinker => afterLinker = true
        case IExtend => ()
        case _ => afterLinker = false
      riRun = if cur == RI then riRun + 1 else 0
      epZwj = cur == ZWJ && epBefore
      prev = cur
      i += Character.charCount(cp)
    out += n
    out.result()

  def clusters(s: String): Array[String] =
    val b = bounds(s)
    Array.tabulate(b.length - 1)(k => s.substring(b(k), b(k + 1)))

  /** the number of clusters; ASCII text is counted without building them */
  def length(s: String): Int =
    var i = 0
    var crlf = 0
    while i < s.length do
      val c = s.charAt(i)
      if c >= 0x80 then return bounds(s).length - 1
      if c == '\r' && i + 1 < s.length && s.charAt(i + 1) == '\n' then crlf += 1
      i += 1
    s.length - crlf
