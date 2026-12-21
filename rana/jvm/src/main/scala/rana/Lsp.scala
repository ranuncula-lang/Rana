package rana

import rana.check.{Checker, Record, RefTarget, Ty, Types}
import rana.platform.Platform
import rana.syntax.Lexer
import rana.tools.{Doc, Fmt}
import scala.collection.mutable
import scala.util.control.NonFatal

/** `rana lsp`: a Language Server Protocol server over standard input and output (a port of the OCaml rana's
  * bin/lsp.ml; a tool, outside the reference).
  *
  * Features: diagnostics (the code is the diagnostic's code), hover (type and `;;;` docs), go to definition,
  * completion, formatting (as rana fmt), and a quickfix for E0119.
  *  - If the folder of the opened file holds two or more sources that `rana <folder>` reads and the file is one of
  *    them, every source of the folder is checked as one program; otherwise the file alone.
  *  - Open documents use their unsaved content.
  *  - No checking while input keeps coming: a check runs when no input arrives for `--delay` seconds.
  * Positions are UTF-8 code units if the client offers utf-8 in positionEncodings, otherwise UTF-16 code units. */
object Lsp:
  private final class Quit(val code: Int) extends Exception(null, null, false, false)

  // ---- sending and receiving (Content-Length framing) ----
  private var buf = new Array[Byte](65536)
  private var bstart = 0
  private var bstop = 0
  private var scanned = 0
  private var inEof = false
  private val chunks = new java.util.concurrent.LinkedBlockingQueue[Array[Byte]]()

  private def startReader(): Unit =
    val t = new Thread(() => {
      val in = System.in
      val b = new Array[Byte](65536)
      var go = true
      while go do
        val n = try in.read(b) catch case _: java.io.IOException => -1
        if n < 0 then { chunks.put(new Array[Byte](0)); go = false }
        else if n > 0 then chunks.put(java.util.Arrays.copyOf(b, n))
    })
    t.setDaemon(true)
    t.start()

  private def append(chunk: Array[Byte]): Unit =
    val n = chunk.length
    if bstop + n > buf.length then
      val live = bstop - bstart
      val nb = if live + n <= buf.length / 2 then buf else new Array[Byte](math.max(65536, 2 * (live + n)))
      System.arraycopy(buf, bstart, nb, 0, live)
      scanned = math.max(0, scanned - bstart)
      bstart = 0
      bstop = live
      buf = nb
    System.arraycopy(chunk, 0, buf, bstop, n)
    bstop += n

  /** wait up to timeout seconds (forever if negative) and take what is available; true if something was read */
  private def fill(timeout: Double): Boolean =
    val c =
      if timeout < 0 then chunks.take()
      else chunks.poll((timeout * 1e6).toLong, java.util.concurrent.TimeUnit.MICROSECONDS)
    if c == null then false
    else if c.isEmpty then { inEof = true; false }
    else { append(c); true }

  /** one message from the buffer if one is complete: Right(body), or Left(reason) for headers without a valid
    * Content-Length (the headers are dropped) */
  private def takeMessage(): Option[Either[String, String]] =
    val b = buf
    var i = math.max(bstart, scanned)
    var h = -1
    while h < 0 && i + 3 < bstop do
      if b(i) == '\r' && b(i + 1) == '\n' && b(i + 2) == '\r' && b(i + 3) == '\n' then h = i else i += 1
    if h < 0 then
      scanned = math.max(bstart, bstop - 3)
      None
    else
      scanned = h
      val headers = new String(b, bstart, h - bstart, java.nio.charset.StandardCharsets.ISO_8859_1).split("\n", -1).toList
      val len = headers.collectFirst(Function.unlift { (l: String) =>
        l.indexOf(':') match
          case k if k >= 0 && l.substring(0, k).trim.toLowerCase == "content-length" =>
            val v = l.substring(k + 1).trim
            Some(if v.nonEmpty && v.forall(c => c >= '0' && c <= '9') then v.toIntOption else None)
          case _ => None
      })
      len match
        case None | Some(None) =>
          bstart = h + 4
          scanned = bstart
          Some(Left("missing or invalid Content-Length"))
        case Some(Some(n)) =>
          if bstop - (h + 4) < n then None
          else
            val body = Driver.decodeLossy(java.util.Arrays.copyOfRange(b, h + 4, h + 4 + n))
            bstart = h + 4 + n
            scanned = bstart
            Some(Right(body))

  private val stdout = new java.io.BufferedOutputStream(new java.io.FileOutputStream(java.io.FileDescriptor.out))

  private def send(v: Json): Unit =
    val body = v.toString.getBytes(java.nio.charset.StandardCharsets.UTF_8)
    stdout.write(s"Content-Length: ${body.length}\r\n\r\n".getBytes(java.nio.charset.StandardCharsets.US_ASCII))
    stdout.write(body)
    stdout.flush()

  import Json.{Arr, Obj, Str}
  private def JInt(v: Int) = Json.Num(v.toLong)

  private def respond(id: Json, result: Json): Unit =
    send(Obj(List("jsonrpc" -> Str("2.0"), "id" -> id, "result" -> result)))
  private def respondError(id: Json, code: Int, msg: String): Unit =
    send(Obj(List("jsonrpc" -> Str("2.0"), "id" -> id, "error" -> Obj(List("code" -> JInt(code), "message" -> Str(msg))))))
  private def notify(meth: String, params: Json): Unit =
    send(Obj(List("jsonrpc" -> Str("2.0"), "method" -> Str(meth), "params" -> params)))

  // ---- URIs and paths ----
  private def uriToPath(uri: String): String =
    val s = if uri.startsWith("file://") then uri.substring(7) else uri
    val sb = s.getBytes(java.nio.charset.StandardCharsets.UTF_8)
    val out = new java.io.ByteArrayOutputStream
    var i = 0
    while i < sb.length do
      if sb(i) == '%' && i + 2 < sb.length then
        val h = new String(sb, i + 1, 2, java.nio.charset.StandardCharsets.ISO_8859_1)
        try { out.write(Integer.parseInt(h, 16)); i += 2 } catch case _: NumberFormatException => out.write('%')
      else out.write(sb(i))
      i += 1
    Driver.decodeLossy(out.toByteArray)

  private def pathToUri(p: String): String =
    val b = new java.lang.StringBuilder("file://")
    p.getBytes(java.nio.charset.StandardCharsets.UTF_8).foreach { x =>
      val c = (x & 0xff).toChar
      if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || "/-_.~".indexOf(c) >= 0 then b.append(c)
      else b.append(f"%%${x & 0xff}%02X")
    }
    b.toString

  /** the path made absolute, without `.` and `..` */
  private def normalize(p0: String): String =
    val p = if p0.startsWith("/") then p0 else System.getProperty("user.dir") + "/" + p0
    val parts = p.split("/", -1).foldLeft(List.empty[String]) { (acc, s) =>
      s match
        case "" | "." => acc
        case ".." => if acc.isEmpty then Nil else acc.tail
        case s => s :: acc
    }
    "/" + parts.reverse.mkString("/")

  private def basename(p: String): String = p.lastIndexOf('/') match { case -1 => p; case k => p.substring(k + 1) }

  // ---- positions (code point offsets, and lines with columns in the negotiated encoding) ----
  private var utf8 = false

  private def colWidth(c: Int): Int =
    if utf8 then (if c < 0x80 then 1 else if c < 0x800 then 2 else if c < 0x10000 then 3 else 4)
    else if c >= 0x10000 then 2 else 1

  private def positionOf(t: Array[Int], off0: Int): Json =
    val off = math.max(0, math.min(off0, t.length))
    var line = 0
    var start = 0
    var i = 0
    while i < off do { if t(i) == '\n' then { line += 1; start = i + 1 }; i += 1 }
    var col = 0
    i = start
    while i < off do { col += colWidth(t(i)); i += 1 }
    Obj(List("line" -> JInt(line), "character" -> JInt(col)))

  private def offsetOf(t: Array[Int], line: Long, character: Long): Int =
    val n = t.length
    var i = 0
    var l = 0L
    while l < line && i < n do { if t(i) == '\n' then l += 1; i += 1 }
    var col = 0L
    while col < character && i < n && t(i) != '\n' do { col += colWidth(t(i)); i += 1 }
    i

  private def delim(t: Array[Int], i: Int) = Lexer.isDelimChar(t(i))

  /** the range of the name token (a run of non-delimiter characters) containing off */
  private def tokenAt(t: Array[Int], off0: Int): Option[(Int, Int)] =
    val n = t.length
    if n == 0 then None
    else
      val off = math.min(off0, n)
      var a = off
      while a > 0 && !delim(t, a - 1) do a -= 1
      var b = off
      while b < n && !delim(t, b) do b += 1
      if a == b then None else Some((a, b))

  private def range(t: Array[Int], a: Int, b: Int): Json = Obj(List("start" -> positionOf(t, a), "end" -> positionOf(t, b)))

  private def tokenRange(t: Array[Int], off: Int): Json =
    val e = tokenAt(t, off) match
      case Some((_, e)) if e > off => e
      case _ => math.min(t.length, off + 1)
    range(t, off, e)

  // ---- documents and check results ----
  private enum Target:
    case Local(path: String, off: Int)
    case Global(full: String)
    case Prelude

  private final case class UnitInfo(
      files: List[(String, String, String)],            // source name, path, content
      refs: List[(String, Int, String, Target, Ty)],     // path, offset, written name, target, type (latest first)
      locals: List[(String, Int, String, Ty)],           // path, offset, name, type (latest first)
      defs: List[(String, String, Int)],                 // full name, path, offset (written order)
      report: List[(String, String)])                    // full name, type

  private val docs = mutable.HashMap[String, String]()
  private val dirty = mutable.LinkedHashSet[String]()
  private val units = mutable.HashMap[String, UnitInfo]()
  private val published = mutable.HashMap[String, List[String]]()

  private def readText(path: String): String =
    docs.getOrElse(path, try Driver.decodeLossy(Platform.readBytes(path)) catch case NonFatal(_) => "")

  /** the sources checked with path: (program folder or None, source names and paths) */
  private def unitOf(path: String): (Option[String], List[(String, String)]) =
    val dir = Platform.dirOf(path)
    val files = try Platform.sourceFiles(dir) catch case NonFatal(_) => Nil
    if files.length >= 2 && files.map(normalize).contains(path) then (Some(dir), files.map(f => (basename(f), normalize(f))))
    else (None, List((basename(path), path)))

  private def diagnostic(text: String, kind: Diag.Kind, code: String, msg: String, off: Int): Json =
    Obj(List(
      "range" -> tokenRange(Cp.array(text), off),
      "severity" -> JInt(if kind == Diag.Kind.Warning then 2 else 1),
      "code" -> Str(code),
      "source" -> Str("rana"),
      "message" -> Str(kind.text + ": " + Diag.safe(msg, keepTab = false))))

  private def check(path: String): Unit =
    val t0 = System.nanoTime()
    val diags = mutable.LinkedHashMap[String, mutable.ListBuffer[Json]]()
    def add(p: String, d: Json) = diags.getOrElseUpdate(p, mutable.ListBuffer()) += d
    val (dir, names) = unitOf(path)
    val files0 = names.map((n, p) => (n, p, readText(p)))
    Driver.readLibFile = f => docs.get(normalize(f))
    Record.clear()
    Record.on = true
    val base = dir.getOrElse(Platform.dirOf(path))
    val outcome: Either[Diag.Error, Driver.Loaded] =
      try Right(Driver.load(files0.map((n, _, t) => (n, t)), base, Driver.Mode.Check))
      catch
        case e: Diag.Error => Left(e)
        case _: StackOverflowError | _: OutOfMemoryError => Left(new Diag.Error(Diag.Kind.Run, "R0001", "out of memory", None))
        case NonFatal(e) => Left(new Diag.Error(Diag.Kind.Run, "R0999", s"internal error: $e", None))
    Record.on = false
    // the files of the folders of `libs` are part of the unit: their diagnostics and names are reported too (A60)
    val files = files0 ++ Driver.lastLibFiles.flatMap { n =>
      val p = normalize(n)
      if files0.exists(_._2 == p) then None else Some((n, p, readText(p)))
    }
    def place(pos: Pos): Option[(String, String, Int)] = files.find(_._1 == pos.src.name).map((_, p, t) => (p, t, pos.off))
    val warnings = outcome match
      case Right(l) => l.warnings
      case Left(e) => e.warnings
    warnings.foreach(w => place(w.pos).foreach((p, t, off) => add(p, diagnostic(t, Diag.Kind.Warning, w.code, w.msg, off))))
    outcome match
      case Right(_) =>
      case Left(e) =>
        def withRelated(d: Json): Json = (d, e.related) match
          case (Obj(fields), rel) if rel.nonEmpty =>
            val infos = rel.flatMap((q, note) => place(q).map { (qp, qt, qoff) =>
              Obj(List(
                "location" -> Obj(List("uri" -> Str(pathToUri(qp)), "range" -> tokenRange(Cp.array(qt), qoff))),
                "message" -> Str(Diag.safe(note, keepTab = false))))
            })
            Obj(fields :+ ("relatedInformation" -> Arr(infos)))
          case (d, _) => d
        e.pos.flatMap(place) match
          case Some((p, t, off)) => add(p, withRelated(diagnostic(t, e.kind, e.code, e.msg, off)))
          case None => add(path, diagnostic(readText(path), e.kind, e.code, e.msg, 0))
    // name records (if nothing could be read because of a syntax error, keep the previous result)
    if Record.defs.nonEmpty || Record.refs.nonEmpty then
      def tr(pos: Pos) = place(pos).map((p, _, off) => (p, off))
      val now = Option(Record.last).map(_.report.toList).getOrElse(Nil)
      val info = UnitInfo(
        files,
        Record.refs.toList.reverse.flatMap { (pos, n, tg, t) =>
          val target = tg match
            case RefTarget.TLocal(lp) => tr(lp).map((p, o) => Target.Local(p, o))
            case RefTarget.TGlobal(f) => Some(Target.Global(f))
            case RefTarget.TPrelude(_) => Some(Target.Prelude)
          (tr(pos), target) match
            case (Some((p, off)), Some(tg)) => Some((p, off, n, tg, t))
            case _ => None
        },
        Record.locals.toList.reverse.flatMap((pos, n, t) => tr(pos).map((p, off) => (p, off, n, t))),
        Record.defs.toList.flatMap((n, pos) => tr(pos).map((p, off) => (n, p, off))),
        // a check that stopped at an error has types only for what was checked before it; keep the previous types of the others
        (outcome, units.get(path)) match
          case (Left(_), Some(old)) => now ++ old.report.filter((n, _) => !now.exists(_._1 == n))
          case _ => now)
      files.foreach((_, p, _) => units(p) = info)
    Record.clear()
    val targets = files.map(_._2)
    // publish to every file of the unit (empty for files without diagnostics), and clear files no longer in it
    published.getOrElse(path, Nil).foreach { p =>
      if !targets.contains(p) then notify("textDocument/publishDiagnostics", Obj(List("uri" -> Str(pathToUri(p)), "diagnostics" -> Arr(Nil))))
    }
    published(path) = targets
    targets.foreach { p =>
      notify("textDocument/publishDiagnostics",
        Obj(List("uri" -> Str(pathToUri(p)), "diagnostics" -> Arr(diags.get(p).map(_.toList).getOrElse(Nil)))))
    }
    if System.getenv("RANA_LSP_LOG") != null then
      System.err.println(f"rana lsp: checked $path in ${(System.nanoTime() - t0) / 1e6}%.0f ms")

  private def checkDirty(): Unit =
    val ps = dirty.toList.sorted
    dirty.clear()
    ps.foreach(check)

  // ---- initial-environment names ----
  private lazy val preludeChecker: Checker =
    Record.clear()
    Record.on = true
    try Driver.load(List(("<lsp>", "main: 0,\n")), ".", Driver.Mode.Check) finally Record.on = false
    val c = Record.last
    Record.clear()
    c

  private lazy val preludeIndex: Map[String, List[String]] =
    val cps = Cp.array(PreludeSource.text)
    val m = mutable.LinkedHashMap[String, List[String]]()
    Doc.itemDefs(Nil, Doc.parse("prelude.rana", PreludeSource.text, true)).foreach { (_, n, off, _) =>
      if !m.contains(n) then m(n) = Doc.docAbove(cps, off)
    }
    m.toMap

  private lazy val preludeNames: List[String] =
    val h = mutable.HashSet[String]()
    if preludeChecker != null && preludeChecker.preludeGlobals != null then h ++= preludeChecker.preludeGlobals.keys
    h ++= rana.check.PrimSigs.generated.keys
    h.filter(n => !(n.isEmpty || n(0) == '#' || n(0) == '_')).toList.sorted

  private def preludeType(name: String): Option[String] =
    val c = preludeChecker
    if c == null then None
    else c.preludeType(name).orElse(
      rana.check.PrimSigs.generated.get(name).map((sig, _) => Types.show(c.primType(name, sig))))

  /** the name shown for a binding inside an expression: names given by sugar (starting with #) become the token
    * at that position */
  private def localName(p: String, o: Int, n: String): Option[String] =
    if n.isEmpty || n(0) != '#' then Some(n)
    else
      val t = Cp.array(readText(p))
      tokenAt(t, o) match
        case Some((a, b)) if a == o && t(a) != '#' && t(a) != '%' => Some(new String(t, a, b - a))
        case _ => None

  // ---- hover and definition ----
  private enum Found:
    case FLocal(n: String, o: Int, p: String, t: Ty)
    case FGlobal(full: String)
    case FPrelude(n: String)

  /** names given by sugar (except #root. and #prelude., which restate a written name) */
  private def generated(n: String): Boolean =
    def pre(p: String) = n.length > p.length && n.startsWith(p)
    n.nonEmpty && n(0) == '#' && !(pre("#root.") || pre("#prelude."))

  /** what the token at off refers to: 1. a reference whose written name is the token, 2. a binding inside an
    * expression at that position, 3. a namespace name defined there, 4. a reference to a name not given by sugar */
  private def lookup(path: String, off: Int): Option[(UnitInfo, Found)] =
    val text = Cp.array(readText(path))
    (units.get(path), tokenAt(text, off)) match
      case (Some(u), Some((a, b))) =>
        val tok = new String(text, a, b - a)
        val here = u.refs.filter((p, o, _, _, _) => p == path && o == a)
        def ofRef(r: (String, Int, String, Target, Ty)): Found = r match
          case (_, _, n, Target.Local(lp, lo), t) => Found.FLocal(n, lo, lp, t)
          case (_, _, _, Target.Global(full), _) => Found.FGlobal(full)
          case (_, _, n, Target.Prelude, _) => Found.FPrelude(n)
        here.find(_._3 == tok) match
          case Some(r) => Some((u, ofRef(r)))
          case None =>
            u.locals.find((p, o, n, _) => p == path && o == a && localName(p, o, n).contains(tok)) match
              case Some((p, o, n, t)) => Some((u, Found.FLocal(n, o, p, t)))
              case None =>
                u.defs.find((_, p, o) => p == path && o == a) match
                  case Some((full, _, _)) => Some((u, Found.FGlobal(full)))
                  case None => here.find(r => !generated(r._3)).map(r => (u, ofRef(r)))
      case _ => None

  private def codeBlock(lines: List[String]) = "```rana\n" + lines.mkString("\n") + "\n```"

  private def hover(path: String, off: Int): Json =
    lookup(path, off) match
      case None => Json.Null
      case Some((u, f)) =>
        val (sig, ds) = f match
          case Found.FLocal(n, o, p, t) => (List(localName(p, o, n).getOrElse(n) + ": " + Types.show(t)), Nil)
          case Found.FGlobal(full) =>
            val ts = u.report.collect { case (n, t) if n == full => s"$full: $t" }
            val d = u.defs.find(_._1 == full) match
              case Some((_, p, o)) => Doc.docAbove(Cp.array(readText(p)), o)
              case None => Nil
            (if ts.isEmpty then List(full) else ts, d)
          case Found.FPrelude(n) =>
            (List(preludeType(n).map(t => s"$n: $t").getOrElse(n)), preludeIndex.getOrElse(n, Nil))
        val value = codeBlock(sig) + (if ds.isEmpty then "" else "\n\n" + ds.mkString("\n"))
        Obj(List("contents" -> Obj(List("kind" -> Str("markdown"), "value" -> Str(value)))))

  private def location(p: String, off: Int): Json =
    Obj(List("uri" -> Str(pathToUri(p)), "range" -> tokenRange(Cp.array(readText(p)), off)))

  private def definition(path: String, off: Int): Json =
    lookup(path, off) match
      case Some((_, Found.FLocal(_, o, p, _))) => location(p, o)
      case Some((u, Found.FGlobal(full))) => u.defs.find(_._1 == full) match
        case Some((_, p, o)) => location(p, o)
        case None => Json.Null
      case _ => Json.Null

  // ---- completion ----

  /** pairs (alias, namespace) of namespace aliases `Alias: Full.Name,` in the text (A50) */
  private def aliases(text: String): List[(String, String)] =
    def isUpperFull(s: String) =
      s.nonEmpty && s.split("\\.", -1).forall(w => w.nonEmpty && w(0) >= 'A' && w(0) <= 'Z' &&
        w.forall(c => c == '-' || c == '_' || c == '?' || c == '!' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')))
    def dropComment(l: String) = l.indexOf(';') match { case -1 => l; case k => l.substring(0, k) }
    text.split("\n", -1).toList.flatMap { l =>
      dropComment(l).map(c => if c == '{' || c == '}' || c == '\t' || c == '\r' then ',' else c).split(",", -1).toList.flatMap { piece =>
        piece.indexOf(':') match
          case -1 => None
          case k =>
            val a = piece.substring(0, k).trim
            val t = piece.substring(k + 1).trim
            if isUpperFull(a) && !a.contains('.') && isUpperFull(t) then Some((a, t)) else None
      }
    }

  private val kindFunction = 3
  private val kindVariable = 6
  private val kindModule = 9

  private def completion(path: String, off0: Int): Json =
    val textS = readText(path)
    val text = Cp.array(textS)
    val off = math.min(off0, text.length)
    var a = off
    while a > 0 && !delim(text, a - 1) do a -= 1
    val prefix = new String(text, a, off - a)
    val editRange = range(text, a, off)
    def item(label: String, kind: Int, detail: Option[String]) =
      Obj(List("label" -> Str(label), "kind" -> JInt(kind),
        "textEdit" -> Obj(List("range" -> editRange, "newText" -> Str(label)))) ++ detail.map(d => "detail" -> Str(d)))
    val u = units.get(path)
    def reportType(full: String) = u.flatMap(_.report.collectFirst { case (n, t) if n == full => t })
    val userDefs = u.map(_.defs.filter((n, _, _) => n.nonEmpty && n(0) != '#')).getOrElse(Nil)
    // the top-level definition containing the cursor (the last definition in the same file before the cursor)
    val enclosing = userDefs.foldLeft(Option.empty[(String, Int)]) { case (acc, (n, p, o)) =>
      if p == path && o <= off0 then (acc match { case Some((_, o2)) if o2 > o => acc; case _ => Some((n, o)) }) else acc
    }
    val curPath = enclosing match
      case Some((n, _)) => n.split("\\.", -1).toList.dropRight(1)
      case None => List("main")
    val seen = mutable.HashSet[String]()
    val items = mutable.ListBuffer[Json]()
    def add(label: String, kind: Int, detail: Option[String] = None) =
      if !seen(label) then { seen += label; items += item(label, kind, detail) }
    def last(n: String) = n.lastIndexOf('.') match { case -1 => n; case k => n.substring(k + 1) }
    val initial = preludeNames.filter { n => val l = last(n); l.isEmpty || l(0) != '_' }
    def isLam(t: String) = t.startsWith("->")
    def kindOf(t: Option[String]) = t match { case Some(t) if isLam(t) => kindFunction; case _ => kindVariable }
    prefix.lastIndexOf('.') match
      case k if k >= 0 =>
        // names inside namespaces: the full name, or the name as seen from the current namespace
        val q = prefix.substring(0, k + 1)
        def starts(s: String) = s.length > q.length && s.startsWith(q)
        initial.foreach(n => if starts(n) then { val t = preludeType(n); add(n, kindOf(t), t) })
        // namespace aliases: search with the alias replaced by the namespace's full name, shown in the alias form
        val first = q.indexOf('.') match { case -1 => q; case j => q.substring(0, j) }
        aliases(textS).foreach { (alias, target) =>
          if alias == first then
            val tq = target + q.substring(alias.length)
            def swap(n: String) = alias + n.substring(target.length)
            def tstarts(s: String) = s.length > tq.length && s.startsWith(tq)
            initial.foreach(n => if tstarts(n) then { val t = preludeType(n); add(swap(n), kindOf(t), t) })
            userDefs.foreach((full, _, _) => if tstarts(full) then { val t = reportType(full); add(swap(full), kindOf(t), t) })
        }
        userDefs.foreach { (full, _, _) =>
          val segs = full.split("\\.", -1).toList
          def rels(l: List[String]): List[String] = l match { case Nil => Nil; case _ :: r => l.mkString(".") :: rels(r) }
          rels(segs).foreach(r => if starts(r) then { val t = reportType(full); add(r, kindOf(t), t) })
        }
      case _ =>
        u.foreach { u =>
          val start = enclosing.map(_._2).getOrElse(0)
          u.locals.foreach { (p, o, n, t) =>
            if p == path && o >= start && o < off0 then localName(p, o, n).foreach(n => add(n, kindVariable, Some(Types.show(t))))
          }
        }
        userDefs.foreach { (full, _, _) =>
          val segs = full.split("\\.", -1).toList
          def drop(pre: List[String], l: List[String]): List[String] = (pre, l) match
            case (x :: pr, y :: r) if x == y => drop(pr, r)
            case _ => l
          val ns = segs.dropRight(1)
          if curPath.startsWith(ns) then { val t = reportType(full); add(segs.last, kindOf(t), t) }
          else drop(curPath, segs) match
            case first :: _ :: _ => add(first, kindModule)
            case _ =>
        }
        initial.foreach { n =>
          n.indexOf('.') match
            case -1 => val t = preludeType(n); add(n, kindOf(t), t)
            case k => add(n.substring(0, k), kindModule)
        }
    Obj(List("isIncomplete" -> Json.Bool(false), "items" -> Arr(items.toList)))

  // ---- formatting ----
  private def formatting(path: String): Json =
    val text = readText(path)
    try
      Driver.parseCheck(path, text)
      val out = Fmt.format(text)
      if out == text then Arr(Nil)
      else Arr(List(Obj(List("range" -> range(Cp.array(text), 0, Cp.array(text).length), "newText" -> Str(out)))))
    catch case _: Diag.Error => Json.Null

  // ---- code actions: a quickfix for E0119 (a missing `,`): insert `,` where the diagnostic starts ----
  private def codeActions(params: Json): Json =
    val uri = params.path("textDocument", "uri")
    val ds = params.path("context", "diagnostics") match { case Arr(l) => l; case _ => Nil }
    Arr(ds.flatMap { d =>
      if d.member("code") != Str("E0119") then None
      else
        val start = d.path("range", "start")
        val edit = Obj(List("range" -> Obj(List("start" -> start, "end" -> start)), "newText" -> Str(",")))
        val key = uri.str.getOrElse("")
        Some(Obj(List(
          "title" -> Str("Insert `,`"),
          "kind" -> Str("quickfix"),
          "diagnostics" -> Arr(List(d)),
          "isPreferred" -> Json.Bool(true),
          "edit" -> Obj(List("changes" -> Obj(List(key -> Arr(List(edit)))))))))
    })

  // ---- message handling ----
  private var delay = 0.3
  private var shutdown = false

  private def textDocPath(params: Json): String = normalize(uriToPath(params.path("textDocument", "uri").str.getOrElse("")))

  private def posOf(params: Json): (String, Int) =
    val path = textDocPath(params)
    val l = params.path("position", "line").int.getOrElse(0L)
    val c = params.path("position", "character").int.getOrElse(0L)
    (path, offsetOf(Cp.array(readText(path)), l, c))

  private def capabilities(): Json =
    Obj(List(
      "capabilities" -> Obj(List(
        "positionEncoding" -> Str(if utf8 then "utf-8" else "utf-16"),
        "textDocumentSync" -> Obj(List("openClose" -> Json.Bool(true), "change" -> JInt(1), "save" -> Json.Bool(true))),
        "hoverProvider" -> Json.Bool(true),
        "definitionProvider" -> Json.Bool(true),
        "completionProvider" -> Obj(List("triggerCharacters" -> Arr(List(Str("."))))),
        "documentFormattingProvider" -> Json.Bool(true),
        "codeActionProvider" -> Obj(List("codeActionKinds" -> Arr(List(Str("quickfix"))))))),
      "serverInfo" -> Obj(List("name" -> Str("rana"), "version" -> Str(Driver.version)))))

  private def handle(msg: Json): Unit =
    val id = msg.member("id")
    val meth = msg.member("method").str.getOrElse("")
    val params = msg.member("params")
    val isRequest = id != Json.Null
    meth match
      case "initialize" =>
        val offered = params.path("capabilities", "general", "positionEncodings") match
          case Arr(l) => l.flatMap(_.str)
          case _ => Nil
        utf8 = offered.contains("utf-8")
        respond(id, capabilities())
      case "initialized" =>
      case "shutdown" => shutdown = true; respond(id, Json.Null)
      case "exit" => throw new Quit(if shutdown then 0 else 1)
      case "textDocument/didOpen" =>
        val p = textDocPath(params)
        docs(p) = params.path("textDocument", "text").str.getOrElse("")
        dirty -= p
        check(p)
      case "textDocument/didChange" =>
        val p = textDocPath(params)
        params.member("contentChanges") match
          case Arr(changes) if changes.nonEmpty =>
            changes.last.member("text").str.foreach { t => docs(p) = t; dirty += p }
          case _ =>
      case "textDocument/didSave" => dirty += textDocPath(params)
      case "textDocument/didClose" =>
        val p = textDocPath(params)
        docs -= p
        dirty -= p
      case "textDocument/hover" => checkDirty(); val (p, off) = posOf(params); respond(id, hover(p, off))
      case "textDocument/definition" => checkDirty(); val (p, off) = posOf(params); respond(id, definition(p, off))
      case "textDocument/completion" => checkDirty(); val (p, off) = posOf(params); respond(id, completion(p, off))
      case "textDocument/formatting" => respond(id, formatting(textDocPath(params)))
      case "textDocument/codeAction" => respond(id, codeActions(params))
      case _ => if isRequest then respondError(id, -32601, "method not found: " + meth)

  def main(args: List[String]): Int =
    args match
      case "--delay" :: v :: _ => v.toDoubleOption.foreach(delay = _)
      case _ =>
    startReader()
    try
      while true do
        takeMessage() match
          case Some(Left(m)) => respondError(Json.Null, -32700, "parse error: " + m)
          case Some(Right(body)) =>
            // no message stops the server: a body that cannot be read is -32700, a failure while handling it -32603
            val parsed =
              try Right(Json.parse(body))
              catch
                case e: Json.ParseError => Left("parse error: " + e.getMessage)
                case _: StackOverflowError | _: OutOfMemoryError => Left("parse error: nested too deeply")
                case NonFatal(e) => Left("parse error: " + e)
            parsed match
              case Left(m) => respondError(Json.Null, -32700, m)
              case Right(msg) =>
                try handle(msg)
                catch
                  case q: Quit => throw q
                  case e @ (NonFatal(_) | _: StackOverflowError) =>
                    Record.on = false
                    val id = try msg.member("id") catch case NonFatal(_) => Json.Null
                    try if id != Json.Null then respondError(id, -32603, e.toString) catch case NonFatal(_) => ()
          case None =>
            if inEof then throw new Quit(if shutdown then 0 else 1)
            // documents waiting to be checked: wait `delay` seconds for more input; if none comes, check
            if dirty.nonEmpty then { if !fill(delay) && !inEof then checkDirty() }
            else fill(-1)
      0
    catch case q: Quit => { stdout.flush(); q.code }
