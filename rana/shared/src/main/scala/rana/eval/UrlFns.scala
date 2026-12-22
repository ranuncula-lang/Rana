package rana.eval

import rana.text.TextFns

/** URLs (A76): reading a URI reference of RFC 3986 into `Url.Url` and writing it back, and percent-encoding.
  * Nothing is normalized beyond what A76 asks: the scheme and the host are lower-cased, the path and the fragment
  * stay encoded, the query is decoded (+ is a space; bytes that are not UTF-8 become U+FFFD). Characters outside
  * ASCII are read as their UTF-8 bytes percent-encoded (N163), except in the host, where they are InvalidUrl (N165). */
object UrlFns:
  final class Bad(val msg: String) extends Exception(msg, null, false, false)
  private def bad(msg: String): Nothing = throw new Bad(msg)

  private def isAlpha(c: Char) = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
  private def isDigit(c: Char) = c >= '0' && c <= '9'
  private def isHex(c: Char) = isDigit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  def isUnreserved(c: Char): Boolean = isAlpha(c) || isDigit(c) || c == '-' || c == '.' || c == '_' || c == '~'
  private def isSubDelim(c: Char) = "!$&'()*+,;=".indexOf(c) >= 0
  private def isPchar(c: Char) = isUnreserved(c) || isSubDelim(c) || c == ':' || c == '@'

  /** a character in a message: 'x', or U+XXXX for one that cannot be seen */
  private def what(s: String, i: Int): String =
    val c = s.codePointAt(i)
    if c <= 0x20 || c == 0x7f || (c >= 0x80 && c <= 0x9f) then f"U+$c%04X" else s"'${new String(Character.toChars(c))}'"

  /** checks that s has only the characters `ok` allows and percent-encodings of two hexadecimal digits */
  private def check(s: String, where: String, ok: Char => Boolean): Unit =
    var i = 0
    while i < s.length do
      val c = s.charAt(i)
      if c == '%' then
        if i + 2 < s.length && isHex(s.charAt(i + 1)) && isHex(s.charAt(i + 2)) then i += 3
        else bad(s"invalid percent-encoding ${Prims.quoteText(s.substring(i, math.min(i + 3, s.length)))} in the $where")
      else if ok(c) then i += 1
      else bad(s"the character ${what(s, i)} cannot be in the $where")

  /** %XX as bytes, other characters as their UTF-8; the bytes must be UTF-8, or with `lossy` each invalid part
    * becomes U+FFFD (the query of Url.parse, N163) */
  def decode(s: String, plus: Boolean, lossy: Boolean = false): String =
    val out = new java.io.ByteArrayOutputStream(s.length)
    var i = 0
    while i < s.length do
      val c = s.charAt(i)
      if c == '%' then
        if i + 2 < s.length && isHex(s.charAt(i + 1)) && isHex(s.charAt(i + 2)) then
          out.write(Character.digit(s.charAt(i + 1), 16) * 16 + Character.digit(s.charAt(i + 2), 16))
          i += 3
        else bad(s"invalid percent-encoding ${Prims.quoteText(s.substring(i, math.min(i + 3, s.length)))}")
      else if plus && c == '+' then { out.write(' '); i += 1 }
      else if c < 0x80 then { out.write(c); i += 1 }
      else
        val n = Character.charCount(s.codePointAt(i))
        out.write(TextFns.utf8(s.substring(i, i + n)))
        i += n
    if lossy then TextFns.decodeLossy(out.toByteArray)
    else TextFns.decodeUtf8(out.toByteArray).getOrElse(bad(s"the decoded bytes of ${Prims.quoteText(s)} are not UTF-8"))

  private val hexDigits = "0123456789ABCDEF"
  /** the UTF-8 bytes of the characters that `keep` does not allow as %XX */
  def encodeWith(s: String, keep: Char => Boolean): String =
    val b = new java.lang.StringBuilder(s.length)
    var i = 0
    while i < s.length do
      val c = s.charAt(i)
      if c < 0x80 && keep(c) then { b.append(c); i += 1 }
      else
        val n = Character.charCount(s.codePointAt(i))
        TextFns.utf8(s.substring(i, i + n)).foreach { x => b.append('%').append(hexDigits((x >> 4) & 15)).append(hexDigits(x & 15)) }
        i += n
    b.toString

  /** the characters outside ASCII as %XX of their UTF-8 bytes (Url.parse accepts them so, N163) */
  private def encodeNonAscii(s: String): String =
    if s.forall(_ < 0x80) then s else encodeWith(s, _ => true)

  /** the part after the scheme with the characters outside ASCII percent-encoded; such a character in the
    * authority is InvalidUrl, since Rana does not convert names to punycode (N165) */
  private def asciiOutsideHost(rest: String): String =
    if rest.startsWith("//") then
      val end = rest.indexWhere(c => c == '/' || c == '?' || c == '#', 2) match { case -1 => rest.length; case k => k }
      val auth = rest.substring(2, end)
      if auth.exists(_ >= 0x80) then
        val c = auth.lastIndexOf(':')
        val (host, port) = if c > auth.lastIndexOf(']') then (auth.substring(0, c), Some(auth.substring(c + 1))) else (auth, None)
        if host.exists(_ >= 0x80) then
          bad(s"the host ${Prims.quoteText(host)} has characters outside ASCII: write it in punycode (xn--...)")
        port.foreach(p => bad(s"the port ${Prims.quoteText(p)} is not a number"))
    encodeNonAscii(rest)

  /** Url.encode: all but the unreserved characters */
  def encode(s: String): String = encodeWith(s, isUnreserved)

  /** the host lower-cased, the hexadecimal digits of its percent-encodings upper-cased */
  private def lowerHost(h: String): String =
    val b = new java.lang.StringBuilder(h.length)
    var i = 0
    while i < h.length do
      val c = h.charAt(i)
      if c == '%' && i + 2 < h.length then
        b.append('%').append(h.charAt(i + 1).toUpper).append(h.charAt(i + 2).toUpper); i += 3
      else { b.append(if c >= 'A' && c <= 'Z' then (c + 32).toChar else c); i += 1 }
    b.toString

  // ---------------- IP literals ----------------

  private def decOctet(s: String): Boolean =
    s.nonEmpty && s.length <= 3 && s.forall(isDigit) && (s.length == 1 || s(0) != '0') && s.toInt <= 255
  private def ipv4(s: String): Boolean =
    val ps = s.split("\\.", -1)
    ps.length == 4 && ps.forall(decOctet)
  private def h16(s: String): Boolean = s.nonEmpty && s.length <= 4 && s.forall(isHex)

  /** IPv6address of RFC 3986 (the last 32 bits may be an IPv4 address) */
  private def ipv6(s: String): Boolean =
    def groups(part: String): Option[Int] = // the number of 16-bit pieces, or None
      if part.isEmpty then Some(0)
      else
        val gs = part.split(":", -1).toList
        val (init, last) = (gs.init, gs.last)
        if !init.forall(h16) then None
        else if h16(last) then Some(gs.length)
        else if ipv4(last) then Some(init.length + 2)
        else None
    val k = s.indexOf("::")
    if k < 0 then groups(s).contains(8)
    else
      val (a, b) = (s.substring(0, k), s.substring(k + 2))
      if b.contains("::") then false
      else
        // an IPv4 address may only end the address
        val aOk = a.isEmpty || a.split(":", -1).forall(h16)
        (aOk, groups(a), groups(b)) match
          case (true, Some(x), Some(y)) => x + y <= 7
          case _ => false

  /** IPvFuture: "v" 1*HEXDIG "." 1*( unreserved / sub-delims / ":" ) */
  private def ipvFuture(s: String): Boolean =
    val dot = s.indexOf('.')
    s.length > 3 && (s(0) == 'v' || s(0) == 'V') && dot > 1 && s.substring(1, dot).forall(isHex) &&
      dot + 1 < s.length && s.substring(dot + 1).forall(c => isUnreserved(c) || isSubDelim(c) || c == ':')

  // ---------------- reading ----------------

  final case class Parts(scheme: String, host: String, port: Option[String], path: String,
      query: List[(String, String)], fragment: Option[String])

  def parse(s: String): Parts =
    // the scheme: what comes before the first ':' if no '/', '?' or '#' comes before it
    val colon = s.indexOf(':')
    val firstDelim = s.indexWhere(c => c == '/' || c == '?' || c == '#')
    val (scheme, rest) =
      if colon >= 0 && (firstDelim < 0 || colon < firstDelim) then
        val sc = s.substring(0, colon)
        if sc.isEmpty then bad("a URL cannot start with ':'")
        if !isAlpha(sc(0)) || !sc.forall(c => isAlpha(c) || isDigit(c) || c == '+' || c == '-' || c == '.') then
          bad(s"invalid scheme ${Prims.quoteText(sc)}")
        (sc.toLowerCase, asciiOutsideHost(s.substring(colon + 1)))
      else ("", asciiOutsideHost(s))
    val hash = rest.indexOf('#')
    val (beforeHash, fragment) = if hash < 0 then (rest, None) else (rest.substring(0, hash), Some(rest.substring(hash + 1)))
    val qm = beforeHash.indexOf('?')
    val (hier, query) = if qm < 0 then (beforeHash, None) else (beforeHash.substring(0, qm), Some(beforeHash.substring(qm + 1)))
    val (host, port, path) =
      if hier.startsWith("//") then
        val end = hier.indexOf('/', 2) match { case -1 => hier.length; case k => k }
        val (h, p) = authority(hier.substring(2, end))
        (h, p, hier.substring(end))
      else ("", None, hier)
    check(path, "path", c => isPchar(c) || c == '/')
    query.foreach(check(_, "query", c => isPchar(c) || c == '/' || c == '?'))
    fragment.foreach(check(_, "fragment", c => isPchar(c) || c == '/' || c == '?'))
    val pairs = query.toList.flatMap(_.split("&", -1).toList).filter(_.nonEmpty).map { kv =>
      kv.indexOf('=') match
        case -1 => (decode(kv, true, true), "")
        case k => (decode(kv.substring(0, k), true, true), decode(kv.substring(k + 1), true, true))
    }
    Parts(scheme, host, port, path, pairs, fragment)

  /** the host and the digits of the port */
  private def authority(a: String): (String, Option[String]) =
    if a.contains('@') then bad("user information (user@host) is not supported")
    val (host, portPart) =
      if a.startsWith("[") then
        val close = a.indexOf(']')
        if close < 0 then bad(s"the IP literal ${Prims.quoteText(a)} is not closed with ']'")
        val lit = a.substring(1, close)
        if !(ipv6(lit) || ipvFuture(lit)) then bad(s"invalid IP literal ${Prims.quoteText(a.substring(0, close + 1))}")
        val after = a.substring(close + 1)
        if after.nonEmpty && after(0) != ':' then bad(s"the character ${what(after, 0)} cannot follow an IP literal")
        (a.substring(0, close + 1), if after.isEmpty then None else Some(after.substring(1)))
      else
        a.lastIndexOf(':') match
          case -1 => (a, None)
          case k => (a.substring(0, k), Some(a.substring(k + 1)))
    if !host.startsWith("[") then check(host, "host", c => isUnreserved(c) || isSubDelim(c))
    portPart.foreach(p => if !p.forall(isDigit) then bad(s"the port ${Prims.quoteText(p)} is not a number"))
    (lowerHost(host), portPart.filter(_.nonEmpty))

  // ---------------- writing ----------------

  /** percent-encode characters not allowed in a reg-name host, keeping valid %XX sequences */
  private def encodeHost(host: String): String =
    if host.startsWith("[") && host.endsWith("]") && {
      val lit = host.substring(1, host.length - 1)
      ipv6(lit) || ipvFuture(lit)
    } then host
    else
      val b = new java.lang.StringBuilder(host.length)
      var i = 0
      while i < host.length do
        val c = host.charAt(i)
        if c == '%' && i + 2 < host.length && isHex(host.charAt(i + 1)) && isHex(host.charAt(i + 2)) then
          b.append('%').append(host.charAt(i + 1)).append(host.charAt(i + 2))
          i += 3
        else if c < 0x80 && (isUnreserved(c) || isSubDelim(c)) then
          b.append(c); i += 1
        else
          val n = Character.charCount(host.codePointAt(i))
          TextFns.utf8(host.substring(i, i + n)).foreach { x =>
            b.append('%').append(hexDigits((x >> 4) & 15)).append(hexDigits(x & 15))
          }
          i += n
      b.toString

  /** percent-encode characters not allowed in a scheme */
  private def encodeScheme(scheme: String): String =
    if scheme.isEmpty then ""
    else if isAlpha(scheme(0)) && scheme.forall(c => isAlpha(c) || isDigit(c) || c == '+' || c == '-' || c == '.') then scheme
    else encodeWith(scheme, c => isAlpha(c) || isDigit(c) || c == '+' || c == '-' || c == '.')

  def write(scheme: String, host: String, port: Option[String], path: String, query: List[(String, String)],
      fragment: Option[String]): String =
    val b = new java.lang.StringBuilder
    if scheme.nonEmpty then b.append(encodeScheme(scheme)).append(':')
    val auth = host.nonEmpty || port.isDefined
    val pathOut = encodeWith(path, c => isPchar(c) || c == '/' || c == '%')
    if auth then
      b.append("//").append(encodeHost(host))
      port.foreach(p => b.append(':').append(p))
      if pathOut.nonEmpty && pathOut(0) != '/' then b.append('/')
    else if pathOut.startsWith("//") then b.append("//") // an empty authority, so the path is not read as one
    else if scheme.isEmpty && { val seg = pathOut.takeWhile(_ != '/'); seg.contains(':') } then b.append("./")
    b.append(pathOut)
    if query.nonEmpty then
      b.append('?')
      b.append(query.map((k, v) => encode(k) + "=" + encode(v)).mkString("&"))
    fragment.foreach(f => b.append('#').append(encodeWith(f, c => isPchar(c) || c == '/' || c == '?' || c == '%')))
    b.toString

  /** Url.segments: the parts of a path between '/', the empty ones left out, each decoded (one that cannot be
    * decoded stays as it is) */
  def segments(path: String): List[String] =
    path.split("/", -1).toList.filter(_.nonEmpty).map(seg => try decode(seg, false) catch case _: Bad => seg)
