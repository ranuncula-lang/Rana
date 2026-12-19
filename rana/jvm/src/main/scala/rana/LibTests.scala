package rana

import rana.tools.Highlight

/** Ports of the OCaml rana's tests that call the library directly, run from ranuncula/tests:
  * `large` (tests/large_test.ml: stack use must not grow with the size of the input) and `tokenize`
  * (tests/tokenize_test.ml: Highlight against tests/tokenize_cases.txt). */
object LibTests:
  private var fails = 0

  private def report(name: String, ok: Boolean, detail: String): Unit =
    if ok then println(s"ok   $name ($detail)")
    else { fails += 1; println(s"FAIL $name: $detail") }

  private val quiet = new rana.eval.Output { def out(s: String) = (); def err(s: String) = () }

  private def run(src: String, mode: Driver.Mode = Driver.Mode.Run): (Either[String, String], String) =
    val t0 = System.nanoTime()
    val r =
      try Right(Driver.runSources(List(("main.rncl", src)), quiet, ".", mode).text)
      catch
        case e: Diag.Error => Left(e.msg)
        case e: Diag.Runtime => Left(e.render)
        case _: StackOverflowError => Left("the host stack overflowed")
    (r, f"${(System.nanoTime() - t0) / 1e6}%.0fms")

  private def large(): Unit =
    val head = "project {\n  entry: Main.main,\n},\n"
    val n = 100000
    var src = head + (0 until n).map(i => s"f$i: \\x. + x 1, ; note \uD83D\uDE00\n").mkString + "main: f0 1,\n"
    val t0 = System.nanoTime()
    val toks = Highlight.tokenize(src)
    report("tokenize 100,000 lines", toks.length == 10 * n + 13, f"${toks.length} tokens, ${(System.nanoTime() - t0) / 1e6}%.0fms")
    run(src, Driver.Mode.Check) match
      case (Right(out), t) => report("check 100,000 lines", out.endsWith(": Num"), t)
      case (Left(m), _) => report("check 100,000 lines", false, m)
    run(src) match
      case (Right(out), t) => report("run 100,000 lines", out == "2", t)
      case (Left(m), _) => report("run 100,000 lines", false, m)
    val xs = (0 until n).mkString(" ")
    src = s"${head}xs: [$xs],\nys: Array.of [$xs],\nsum: \\(l List Num) (k Num). strict k (case l\n  | [] -> k\n  | [x ..r] -> sum r (+ k x)),\nmain: [(sum xs 0) (length ys)],\n"
    run(src) match
      case (Right(out), t) => report("[ ] and Array.of with 100,000 elements", out == "[4999950000 100000]", s"$out, $t")
      case (Left(m), _) => report("[ ] and Array.of with 100,000 elements", false, m)
    src = head + (0 until 20000).map(i => s"N$i: {\n  v: $i,\n},\n").mkString + "main: N19999.v,\n"
    run(src) match
      case (Right(out), t) => report("20,000 namespaces", out == "19999", t)
      case (Left(m), _) => report("20,000 namespaces", false, m)
    src = head + "main: length \"" + ("あ" * n) + "\",\n"
    run(src) match
      case (Right(out), t) => report("string of 100,000 characters", out == "100000", t)
      case (Left(m), _) => report("string of 100,000 characters", false, m)
    src = head + "inc: \\(x Num). + x 1,\nmain: 0 " + List.fill(n)("|> inc").mkString(" ") + ",\n"
    run(src, Driver.Mode.Check) match
      case (Left(m), _) => report("|> chain of length 100,000 gives the limit diagnostic", m == Driver.nestingLimitMsg, m)
      case (Right(_), _) => report("|> chain of length 100,000 gives the limit diagnostic", true, "checked")
    src = head + "main: " + ("(+ 1 " * n) + "0" + (")" * n) + ",\n"
    run(src, Driver.Mode.Check) match
      case (Left(m), _) => report("brackets nested 100,000 deep give the limit diagnostic", m == Driver.nestingLimitMsg, m)
      case (Right(_), _) => report("brackets nested 100,000 deep give the limit diagnostic", true, "checked")
    val m = 1000000
    List(
      ("length", "length xs", "1000000"),
      ("map", "length (map (\\(x Num). + x 1) xs)", "1000000"),
      ("fold", "fold (\\(a Num) (b Num). + a b) 0 xs", "500000500000"),
      ("List.sum", "List.sum xs", "500000500000"),
      ("reverse", "length (reverse xs)", "1000000"),
      ("List.sort", "List.head (List.sort (reverse xs))", "Some 1"),
      ("List.fold-right", "length (List.fold-right (\\(x Num) (r List Num). Cons x r) [] xs)", "1000000"),
      ("List.iterate and List.take", "List.sum (List.take 1000000 (List.iterate (\\(x Num). + x 1) 1))", "500000500000")
    ).foreach { (name, e, want) =>
      run(s"${head}xs: List.range 1 $m,\nmain: $e,\n") match
        case (Right(out), t) => report(s"1,000,000 elements: $name", out == want, s"$out, $t")
        case (Left(msg), _) => report(s"1,000,000 elements: $name", false, msg)
    }
    println(if fails > 0 then s"large inputs: $fails failed" else "large inputs: all passed")

  private def tokenize(): Unit =
    val lines = new String(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get("tokenize_cases.txt")), "UTF-8").split("\n", -1).toList
    var total = 0
    def go(ls: List[String]): Unit = ls match
      case name :: src0 :: rest if name.startsWith("== ") =>
        val (want, rest1) = rest.span(l => l.nonEmpty && !l.startsWith("== "))
        val src = src0.replace("<BOM>", "\uFEFF")
        val cps = Cp.array(src)
        val got = Highlight.tokenizeCps(cps).map((a, b, k) => k + "\t" + new String(cps, a, b - a))
        total += 1
        if got == want then println(s"ok   $name")
        else
          fails += 1
          println(s"FAIL $name\n  expected ${want.mkString(" | ")}\n  actual ${got.mkString(" | ")}")
        go(rest1)
      case _ :: rest => go(rest)
      case Nil =>
    go(lines)
    println(s"tokenize: ${total - fails}/$total passed")

  /** checks of this implementation's own shortcuts: they must agree with what they stand for */
  private def internal(): Unit =
    // the lexer's ASCII part of the invisible characters (Lexer.isInvisible)
    val ascii = (0 until 0x80).filter(c => rana.text.Grapheme.inRanges(rana.text.UnicodeData.invisible, c))
    report("invisible ASCII characters", ascii == ((0 to 0x20) :+ 0x7f), ascii.map(c => f"$c%02x").mkString(" "))
    // the snapshot of the checked prelude is there and matches this prelude
    val snap = rana.platform.Platform.preludeSnapshot()
    report("prelude snapshot", snap.exists(b => rana.check.Snapshot.read(b, PreludeSource.text, () => Driver.preludeSource).isDefined),
      snap.fold("missing")(b => s"${b.length} bytes"))
    // programs give the same results with and without the snapshot, and with and without the simplifier
    val dir = new java.io.File("../../tests/programs")
    val files = Option(dir.listFiles()).toList.flatten.filter(_.getName.endsWith(".rncl")).sortBy(_.getName)
    def out(f: java.io.File, snapshot: Boolean, opt: Boolean): String =
      Driver.useSnapshot = snapshot
      Driver.optimize = opt
      val buf = new StringBuilder
      val o = new rana.eval.Output { def out(s: String) = buf ++= s; def err(s: String) = buf ++= s }
      try buf ++= Driver.runSources(List((f.getPath, new String(java.nio.file.Files.readAllBytes(f.toPath), "UTF-8"))), o, f.getParent,
        setup = rt => { rt.readLine = () => None; rt.readAll = () => Array.emptyByteArray }).text
      catch
        case e: Diag.Error => buf ++= e.render
        case e: Diag.Runtime => buf ++= e.render
        case e: rana.eval.ExitCode => buf ++= s"[exit ${e.code}]"
      finally { Driver.useSnapshot = true; Driver.optimize = true }
      buf.toString
    files.foreach { f =>
      val a = out(f, true, true)
      val b = out(f, false, true)
      val c = out(f, true, false)
      val same = b == a && c == a
      report(s"snapshot and simplifier: ${f.getName}", same,
        if same then s"${a.length} characters" else s"with both: ${a.take(200)}\nno snapshot: ${b.take(200)}\nno simplifier: ${c.take(200)}")
    }

  def main(args: Array[String]): Unit =
    args.headOption match
      case Some("large") => large()
      case Some("tokenize") => tokenize()
      case Some("internal") => internal()
      case _ => println("usage: LibTests large|tokenize|internal")
    System.exit(if fails > 0 then 1 else 0)
