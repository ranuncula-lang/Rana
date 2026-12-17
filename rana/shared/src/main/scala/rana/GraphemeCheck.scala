package rana

import rana.text.Grapheme

/** Checks the grapheme splitting (rana.text.Grapheme) against Unicode's GraphemeBreakTest.txt
  * (the same data as the OCaml build's tests/grapheme_test.ml). Returns (passed, total, first failures). */
object GraphemeCheck:
  def run(data: String): (Int, Int, List[String]) =
    var total = 0
    var failed = 0
    val fails = List.newBuilder[String]
    data.split("\n").zipWithIndex.foreach { (line, ln) =>
      val body = line.indexOf('#') match
        case -1 => line
        case i => line.substring(0, i)
      val toks = body.trim.split(" ").filter(_.nonEmpty).toList
      if toks.nonEmpty then
        total += 1
        val want = List.newBuilder[String]
        val cur = new java.lang.StringBuilder
        toks.foreach {
          case "÷" => if cur.length > 0 then { want += cur.toString; cur.setLength(0) }
          case "×" => ()
          case h => cur.appendCodePoint(Integer.parseInt(h, 16))
        }
        if cur.length > 0 then want += cur.toString
        val w = want.result()
        val got = Grapheme.clusters(w.mkString).toList
        if got != w then
          failed += 1
          if failed <= 20 then fails += s"line ${ln + 1}: ${line.trim}"
    }
    (total - failed, total, fails.result())
