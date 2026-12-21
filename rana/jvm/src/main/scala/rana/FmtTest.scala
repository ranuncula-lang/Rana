package rana

import rana.tools.{Doc, Fmt}

/** A port of the OCaml rana's tests/fmt_test.ml, run from tests:
  *  1. formatting tests/fmt/NAME.rana gives tests/fmt/NAME.expected;
  *  2. for every test source, example and the prelude, formatting keeps the syntax tree and is idempotent;
  *  3. the same for the code examples of docs/reference.typ (fragments that cannot be parsed are counted). */
object FmtTest:
  private var fails = 0
  private var total = 0
  private var skipped = 0

  private def report(ok: Boolean, name: String, msg: => String): Unit =
    total += 1
    if !ok then { fails += 1; println(s"FAIL $name: $msg") }

  private def read(f: String): String = new String(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(f)), "UTF-8")

  /** syntax trees compared with positions left out (they point into different sources) */
  private def sameTree(a: Any, b: Any): Boolean = (a, b) match
    case (_: Pos, _: Pos) => true
    case (x: rana.eval.Num, y: rana.eval.Num) => rana.eval.Num.equal(x, y)
    case (x: Double, y: Double) => java.lang.Double.compare(x, y) == 0
    case (x: Product, y: Product) =>
      x.getClass == y.getClass && x.productArity == y.productArity &&
        x.productIterator.zip(y.productIterator).forall(sameTree)
    case _ => a == b

  private def parse(internal: Boolean, name: String, text: String) = Doc.parse(name, text, internal)

  private def checkSource(name: String, text: String, internal: Boolean = false): Unit =
    val a = try Some(parse(internal, name, text)) catch case _: Diag.Error => None
    a match
      case None => skipped += 1; if System.getenv("FMT_SKIPS") != null then println("SKIP " + name) // tests of syntax errors are not formatted
      case Some(a) =>
        val out = Fmt.format(text)
        try report(sameTree(a, parse(internal, name, out)), name, "the syntax tree changed")
        catch case e: Diag.Error => report(false, name, "the formatted result cannot be parsed: " + e.render)
        report(Fmt.format(out) == out, name, "not idempotent")

  private def sources(d: String): List[String] =
    Option(new java.io.File(d).list()).map(_.toList).getOrElse(Nil).filter(_.endsWith(".rana")).map(d + "/" + _)

  def main(args: Array[String]): Unit =
    // 0. different syntax trees are judged different
    List(("main: 1,", "main: 2,"), ("main: f x y,", "main: f (x y),"), ("main: [1 2],", "main: Array.of [1 2],"),
      ("f: \\x. + x 1,", "f: \\x y. + x 1,")).foreach { (a, b) =>
      report(!sameTree(parse(false, "a", a), parse(false, "b", b)), s"$a / $b", "different syntax trees were judged the same")
    }
    // 1. expected results
    sources("fmt").map(f => f.stripPrefix("fmt/")).sorted.foreach { f =>
      val base = "fmt/" + f.stripSuffix(".rana")
      val want = read(base + ".expected")
      val got = Fmt.format(read(base + ".rana"))
      report(got == want, f + ".expected", s"\nexpected\n${want}actual\n$got")
    }
    // 2. syntax trees and idempotence
    val dirs = Option(new java.io.File("cases").listFiles()).map(_.toList).getOrElse(Nil).filter(_.isDirectory).map("cases/" + _.getName)
    val files = sources("cases") ++ dirs.flatMap(sources) ++ sources("fmt") ++ sources("../examples") ++ sources("../examples/sample")
    // a source that is not valid UTF-8 cannot be read (E0104), as in the OCaml rana's lexer; the version markers of the cases are filled in as CaseRunner does
    files.sorted.foreach { f =>
      try checkSource(f, CaseRunner.fillVersion(Driver.decode(f, java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(f)))))
      catch case _: Diag.Error => skipped += 1
    }
    checkSource("prelude.rana", PreludeSource.text, internal = true)
    // 3. code examples of the specification
    val blocks = scala.collection.mutable.ListBuffer[String]()
    var cur: Option[List[String]] = None
    read("../docs/reference.typ").split("\n", -1).foreach { l =>
      if l.startsWith("```") then
        cur match
          case None => cur = Some(Nil)
          case Some(ls) => blocks += ls.reverse.mkString("\n"); cur = None
      else cur = cur.map(l :: _)
    }
    val before = skipped
    blocks.zipWithIndex.foreach((b, i) => checkSource(s"reference.typ example ${i + 1}", b + "\n"))
    println(s"fmt: ${blocks.length} specification examples (${skipped - before} unparsable fragments skipped)")
    println(s"fmt: ${total - fails}/$total passed (${files.length + 1} sources)")
    System.exit(if fails > 0 then 1 else 0)
