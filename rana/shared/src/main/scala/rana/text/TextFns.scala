package rana.text

/** Bodies of the Text.* built-ins (reference "List of built-in functions"). Positions and lengths are counted in
  * graphemes; a match counts only if both its ends are grapheme boundaries. Strings are UTF-16 here, and a boundary
  * is never inside a surrogate pair, so searching by code units gives the same matches as searching by bytes. */
object TextFns:
  def isSpace(c: Char): Boolean = c == ' ' || c == '\t' || c == '\n' || c == '\r'

  /** compare by code point (the order of UTF-8 bytes) */
  def compare(a: String, b: String): Int =
    val n = math.min(a.length, b.length)
    var i = 0
    while i < n do
      val x = a.charAt(i)
      val y = b.charAt(i)
      if x != y then
        // surrogates (code points above U+FFFF) sort after every other code unit
        val sx = Character.isSurrogate(x)
        val sy = Character.isSurrogate(y)
        return if sx == sy then x - y else if sx then 1 else -1
      i += 1
    a.length - b.length

  /** whether each UTF-16 position is a grapheme boundary, and the number of graphemes before it */
  final class Bounds(s: String):
    val bounds = new Array[Boolean](s.length + 1)
    val index = new Array[Int](s.length + 1)
    locally {
      val b = Grapheme.bounds(s)
      var k = 0
      while k < b.length do
        bounds(b(k)) = true
        index(b(k)) = k
        k += 1
      bounds(0) = true
      bounds(s.length) = true
    }

  private def findBounded(b: Bounds, s: String, needle: String, from0: Int): Int =
    var from = from0
    while true do
      val i = s.indexOf(needle, from)
      if i < 0 then return -1
      if b.bounds(i) && b.bounds(i + needle.length) then return i
      from = i + 1
    -1

  private def splitBounded(needle: String, s: String): List[String] =
    val b = new Bounds(s)
    val out = List.newBuilder[String]
    var from = 0
    var i = findBounded(b, s, needle, 0)
    while i >= 0 do
      out += s.substring(from, i)
      from = i + needle.length
      i = findBounded(b, s, needle, from)
    out += s.substring(from)
    out.result()

  def graphemes(s: String): List[String] = Grapheme.clusters(s).toList

  def split(sep: String, s: String): List[String] =
    if s.isEmpty then List("") else if sep.isEmpty then graphemes(s) else splitBounded(sep, s)

  def lines(s: String): List[String] =
    val parts = s.split("\n", -1).toList
    val n = parts.length
    val ps = parts.zipWithIndex.map((p, i) => if i < n - 1 && p.nonEmpty && p.last == '\r' then p.dropRight(1) else p)
    if ps.nonEmpty && ps.last.isEmpty then ps.dropRight(1) else ps

  def words(s: String): List[String] =
    val out = List.newBuilder[String]
    val b = new StringBuilder
    s.foreach { c => if isSpace(c) then { if b.nonEmpty then { out += b.toString; b.clear() } } else b += c }
    if b.nonEmpty then out += b.toString
    out.result()

  def trimStart(s: String): String = s.dropWhile(isSpace)
  def trimEnd(s: String): String =
    var j = s.length
    while j > 0 && isSpace(s.charAt(j - 1)) do j -= 1
    s.substring(0, j)
  def trim(s: String): String = trimEnd(trimStart(s))

  private def lookup(tbl: Array[Int], cp: Int): Int =
    var lo = 0
    var hi = tbl.length / 2
    while lo < hi do
      val m = (lo + hi) / 2
      val k = tbl(2 * m)
      if k == cp then return tbl(2 * m + 1)
      else if k < cp then lo = m + 1
      else hi = m
    cp

  private def mapCps(tbl: Array[Int], s: String): String =
    val sb = new java.lang.StringBuilder(s.length)
    var i = 0
    while i < s.length do
      val cp = s.codePointAt(i)
      sb.appendCodePoint(lookup(tbl, cp))
      i += Character.charCount(cp)
    sb.toString

  def upper(s: String): String = mapCps(UnicodeData.upperMap, s)
  def lower(s: String): String = mapCps(UnicodeData.lowerMap, s)

  def startsWith(p: String, s: String): Boolean =
    s.startsWith(p) && (p.isEmpty || new Bounds(s).bounds(p.length))
  def endsWith(p: String, s: String): Boolean =
    s.endsWith(p) && (p.isEmpty || new Bounds(s).bounds(s.length - p.length))
  def contains(p: String, s: String): Boolean =
    p.isEmpty || (s.contains(p) && findBounded(new Bounds(s), s, p, 0) >= 0)
  def indexOf(p: String, s: String): Option[Int] =
    if p.isEmpty then Some(0)
    else if !s.contains(p) then None
    else
      val b = new Bounds(s)
      val i = findBounded(b, s, p, 0)
      if i < 0 then None else Some(b.index(i))
  def replace(from: String, to: String, s: String): String =
    if from.isEmpty then s else splitBounded(from, s).mkString(to)
  def reverse(s: String): String = Grapheme.clusters(s).reverse.mkString

  def nth(s: String, i: Int): Option[String] =
    val c = Grapheme.clusters(s)
    if i >= 0 && i < c.length then Some(c(i)) else None
  def slice(s: String, start: Int, stop: Int): Option[String] =
    val b = Grapheme.bounds(s)
    val n = b.length - 1
    if 0 <= start && start <= stop && stop <= n then Some(s.substring(b(start), b(stop))) else None

  def codePoints(s: String): List[Int] =
    val out = List.newBuilder[Int]
    var i = 0
    while i < s.length do
      val cp = s.codePointAt(i)
      out += cp
      i += Character.charCount(cp)
    out.result()

  private def padding(w: Int, fill: String, s: String): Option[String] =
    val len = Grapheme.length(s)
    if len >= w || fill.isEmpty then None
    else
      val gs = Grapheme.clusters(fill)
      val b = new StringBuilder
      var i = 0
      while i < w - len do { b ++= gs(i % gs.length); i += 1 }
      Some(b.toString)
  def padStart(w: Int, fill: String, s: String): String = padding(w, fill, s).map(_ + s).getOrElse(s)
  def padEnd(w: Int, fill: String, s: String): String = padding(w, fill, s).map(s + _).getOrElse(s)

  /** the UTF-8 bytes of a string */
  def utf8(s: String): Array[Byte] =
    val out = new java.io.ByteArrayOutputStream(s.length)
    var i = 0
    while i < s.length do
      val cp = s.codePointAt(i)
      if cp < 0x80 then out.write(cp)
      else if cp < 0x800 then { out.write(0xc0 | (cp >> 6)); out.write(0x80 | (cp & 0x3f)) }
      else if cp < 0x10000 then { out.write(0xe0 | (cp >> 12)); out.write(0x80 | ((cp >> 6) & 0x3f)); out.write(0x80 | (cp & 0x3f)) }
      else
        out.write(0xf0 | (cp >> 18)); out.write(0x80 | ((cp >> 12) & 0x3f))
        out.write(0x80 | ((cp >> 6) & 0x3f)); out.write(0x80 | (cp & 0x3f))
      i += Character.charCount(cp)
    out.toByteArray

  /** decode UTF-8, each maximal invalid subpart becoming U+FFFD (Unicode "U+FFFD substitution of maximal subparts") */
  def decodeLossy(b: Array[Byte]): String =
    val sb = new java.lang.StringBuilder(b.length)
    var i = 0
    val n = b.length
    def at(k: Int) = if k < n then b(k) & 0xff else -1
    while i < n do
      val c = b(i) & 0xff
      if c < 0x80 then { sb.append(c.toChar); i += 1 }
      else
        // the allowed range of the second byte and the length (Table 3-7)
        val (lo, hi, len) =
          if c >= 0xc2 && c <= 0xdf then (0x80, 0xbf, 2)
          else if c == 0xe0 then (0xa0, 0xbf, 3)
          else if (c >= 0xe1 && c <= 0xec) || c == 0xee || c == 0xef then (0x80, 0xbf, 3)
          else if c == 0xed then (0x80, 0x9f, 3)
          else if c == 0xf0 then (0x90, 0xbf, 4)
          else if c >= 0xf1 && c <= 0xf3 then (0x80, 0xbf, 4)
          else if c == 0xf4 then (0x80, 0x8f, 4)
          else (0, -1, 1)
        var k = 1
        var ok = len > 1
        if ok then
          val x = at(i + 1)
          if x < lo || x > hi then ok = false else k = 2
        while ok && k < len do
          val x = at(i + k)
          if x < 0x80 || x > 0xbf then ok = false else k += 1
        if ok then
          var cp = c & (0xff >> (len + 1))
          var j = 1
          while j < len do { cp = (cp << 6) | (b(i + j) & 0x3f); j += 1 }
          sb.appendCodePoint(cp)
        else sb.append('\uFFFD')
        i += k
    sb.toString

  /** decode UTF-8: Some only when the bytes are valid */
  def decodeUtf8(b: Array[Byte]): Option[String] =
    val sb = new java.lang.StringBuilder(b.length)
    var i = 0
    val n = b.length
    while i < n do
      val c = b(i) & 0xff
      def cont(k: Int): Int = if i + k < n && (b(i + k) & 0xc0) == 0x80 then b(i + k) & 0x3f else -1
      if c < 0x80 then { sb.append(c.toChar); i += 1 }
      else if c >= 0xc2 && c < 0xe0 then
        val x = cont(1)
        if x < 0 then return None
        sb.append(((c & 0x1f) << 6 | x).toChar); i += 2
      else if c >= 0xe0 && c < 0xf0 then
        val x = cont(1); val y = cont(2)
        if x < 0 || y < 0 then return None
        val cp = (c & 0x0f) << 12 | x << 6 | y
        if cp < 0x800 || (cp >= 0xd800 && cp < 0xe000) then return None
        sb.append(cp.toChar); i += 3
      else if c >= 0xf0 && c < 0xf5 then
        val x = cont(1); val y = cont(2); val z = cont(3)
        if x < 0 || y < 0 || z < 0 then return None
        val cp = (c & 0x07) << 18 | x << 12 | y << 6 | z
        if cp < 0x10000 || cp > 0x10ffff then return None
        sb.appendCodePoint(cp); i += 4
      else return None
    Some(sb.toString)

/** Bodies of Path.* (reference "Paths"): pure functions on strings; `/` separates parts. */
object PathFns:
  def absolute(p: String): Boolean = p.nonEmpty && p(0) == '/'
  def parts(p: String): List[String] = p.split("/", -1).toList.filter(x => x.nonEmpty && x != ".")
  def join(a: String, b: String): String =
    if absolute(b) || a.isEmpty then b else if a.last == '/' then a + b else a + "/" + b
  def split(p: String): List[String] = (if absolute(p) then List("/") else Nil) ++ parts(p)
  def joinAll(l: List[String]): String = l.foldLeft("")(join)
  private def build(abs: Boolean, ps: List[String]) = (if abs then "/" else "") + ps.mkString("/")
  def parent(p: String): Option[String] = parts(p) match
    case Nil => None
    case List(_) => if absolute(p) then Some("/") else None
    case ps => Some(build(absolute(p), ps.init))
  def name(p: String): Option[String] = parts(p) match
    case Nil => None
    case ps => if ps.last == ".." then None else Some(ps.last)
  private def extOf(n: String): Option[String] =
    val k = n.lastIndexOf('.')
    if k > 0 && k < n.length - 1 then Some(n.substring(k + 1)) else None
  def extension(p: String): Option[String] = name(p).flatMap(extOf)
  private def stemOf(n: String) = extOf(n) match
    case Some(e) => n.substring(0, n.length - e.length - 1)
    case None => n
  def stem(p: String): Option[String] = name(p).map(stemOf)
  def withName(n: String, p: String): String = name(p) match
    case None => p
    case Some(_) => parent(p) match
      case Some(q) => join(q, n)
      case None => n
  def withStem(s: String, p: String): String = name(p) match
    case None => p
    case Some(n) => withName(extOf(n).map(e => s + "." + e).getOrElse(s), p)
  def withExtension(e0: String, p: String): String =
    val e = if e0.nonEmpty && e0(0) == '.' then e0.substring(1) else e0
    name(p) match
      case None => p
      case Some(n) => withName(if e.isEmpty then stemOf(n) else stemOf(n) + "." + e, p)
  private def normalParts(p: String): (Boolean, List[String]) =
    val abs = absolute(p)
    val st = parts(p).foldLeft(List.empty[String]) { (st, x) =>
      x match
        case ".." => st match
          case y :: r if y != ".." => r
          case _ => if abs then st else ".." :: st
        case x => x :: st
    }
    (abs, st.reverse)
  def normalize(p: String): String = normalParts(p) match
    case (true, ps) => build(true, ps)
    case (false, Nil) => "."
    case (false, ps) => build(false, ps)
  def relativeTo(base: String, p: String): Option[String] =
    val (ab, bs) = normalParts(base)
    val (ap, ps) = normalParts(p)
    if ab != ap then None
    else
      def strip(a: List[String], b: List[String]): Option[List[String]] = (a, b) match
        case (Nil, rest) => Some(rest)
        case (x :: a2, y :: b2) if x == y => strip(a2, b2)
        case _ => None
      strip(bs, ps) match
        case Some(Nil) => Some(".")
        case Some(rest) => Some(rest.mkString("/"))
        case None => None
  def under(base: String, p: String): Boolean = relativeTo(base, p).isDefined

  def segMatch(pat: String, s: String): Boolean =
    (s.isEmpty || s(0) != '.' || (pat.nonEmpty && pat(0) == '.')) && {
      val n = pat.length
      val m = s.length
      var i = 0; var j = 0; var star = -1; var mark = 0
      var result = 0
      while result == 0 do
        if j < m && i < n && pat(i) != '*' && pat(i) == s(j) then { i += 1; j += 1 }
        else if i < n && pat(i) == '*' then { star = i; mark = j; i += 1 }
        else if j < m && star >= 0 then { i = star + 1; mark += 1; j = mark }
        else if j < m then result = 2
        else
          while i < n && pat(i) == '*' do i += 1
          result = if i == n then 1 else 2
      result == 1
    }

  /** io.glob: Left(folder) if the folder of the fixed part cannot be read */
  def glob(pattern: String, listDir: String => Option[List[String]], isDir: String => Boolean, isLink: String => Boolean,
           exists: String => Boolean): Either[String, List[String]] =
    val abs = absolute(pattern)
    val (fixedSegs, rest) = parts(pattern).span(s => !s.contains('*'))
    val base = build(abs, fixedSegs)
    def fs(d: String) = if d.isEmpty then "." else d
    if rest.isEmpty then Right(if base.nonEmpty && exists(base) then List(base) else Nil)
    else listDir(fs(base)) match
      case None => Left(fs(base))
      case Some(_) =>
        val results = scala.collection.mutable.HashSet[String]()
        val seen = scala.collection.mutable.HashSet[(String, Int)]()
        def names(d: String) = listDir(fs(d)).getOrElse(Nil)
        def walk(dir: String, segs: List[String]): Unit =
          if seen.add((dir, segs.length)) then
            segs match
              case Nil => if dir.nonEmpty then results += dir
              case List("**") =>
                if dir.nonEmpty then results += dir
                names(dir).foreach { n =>
                  if n(0) != '.' then
                    val p = join(dir, n)
                    if isDir(p) && !isLink(p) then walk(p, segs) else results += p
                }
              case "**" :: r =>
                walk(dir, r)
                names(dir).foreach { n => val p = join(dir, n); if n(0) != '.' && isDir(p) && !isLink(p) then walk(p, segs) }
              case s :: r if s.contains('*') =>
                names(dir).foreach { n =>
                  if segMatch(s, n) then
                    val p = join(dir, n)
                    if r.isEmpty then walk(p, Nil) else if isDir(p) then walk(p, r)
                }
              case s :: r =>
                val p = join(dir, s)
                if r.isEmpty then (if exists(p) then walk(p, Nil)) else if isDir(p) then walk(p, r)
        walk(base, rest)
        Right(results.toList.sortWith((a, b) => TextFns.compare(a, b) < 0))

/** xoshiro256** and SplitMix64 (reference "Random numbers"); a Seed is 32 bytes (four little-endian 64-bit values). */
object Xoshiro:
  private def rotl(x: Long, k: Int) = (x << k) | (x >>> (64 - k))
  private def splitmix(x: Array[Long]): Long =
    x(0) += 0x9e3779b97f4a7c15L
    var z = x(0)
    z = (z ^ (z >>> 30)) * 0xbf58476d1ce4e5b9L
    z = (z ^ (z >>> 27)) * 0x94d049bb133111ebL
    z ^ (z >>> 31)
  /** from n mod 2^64 */
  def seedOf(low64: Long): Array[Long] =
    val x = Array(low64)
    Array.fill(4)(splitmix(x))
  def next(s0: Array[Long]): (Long, Array[Long]) =
    val s = s0.clone()
    val result = rotl(s(1) * 5, 7) * 9
    val t = s(1) << 17
    s(2) ^= s(0); s(3) ^= s(1); s(1) ^= s(2); s(0) ^= s(3); s(2) ^= t
    s(3) = rotl(s(3), 45)
    (result, s)
  def float(s: Array[Long]): (Double, Array[Long]) =
    val (v, s2) = next(s)
    ((v >>> 11).toDouble / 9007199254740992.0, s2)
  def toBytes(s: Array[Long]): Array[Byte] =
    val b = new Array[Byte](32)
    for i <- 0 until 4; k <- 0 until 8 do b(8 * i + k) = (s(i) >>> (8 * k)).toByte
    b
  def ofBytes(b: Array[Byte]): Array[Long] =
    Array.tabulate(4)(i => (0 until 8).foldLeft(0L)((acc, k) => acc | ((b(8 * i + k) & 0xffL) << (8 * k))))
