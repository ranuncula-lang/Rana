package rana

import rana.eval.*
import rana.ir.*

/** Developer tool: the intermediate code of the globals of a program whose names contain a given text.
  * usage: DumpIr FILE TEXT */
object DumpIr:
  def main(args: Array[String]): Unit =
    val f = args(0)
    val l = Driver.load(List((f, Platform0.read(f))), ".")
    val rt = new Runtime(l.program.preludeCtors, StdOutput)
    val g = new Compile(if System.getenv("RANA_NO_OPT") != null then l.program else Opt.run(l.program), new Prims.Table(rt).get).run()
    g.toList.sortBy(_._1).foreach { (k, t) =>
      if k.contains(args(1)) && t.code != null then println(s"$k = ${Code.show(t.code)}")
    }

private object Platform0:
  def read(f: String) = new String(java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(f)), "UTF-8")

/** Developer check: binder ids that occur more than once in a program. usage: DupIds FILE */
object DupIds:
  import rana.core.*
  def main(args: Array[String]): Unit =
    val f = args(0)
    val l = Driver.load(List((f, Platform0.read(f))), ".")
    val seen = scala.collection.mutable.HashMap[Int, String]()
    var dups = 0
    def bind(i: Int, k: String): Unit =
      if seen.contains(i) then { dups += 1; if dups < 10 then println(s"id $i in ${seen(i)} and $k") } else seen(i) = k
    def pat(p: CPat, k: String): Unit = p match
      case CPat.Var(id) => bind(id, k)
      case CPat.Con(_, ps) => ps.foreach(pat(_, k))
      case CPat.View(fn, q) => go(fn, k); pat(q, k)
      case _ =>
    def go(c: Core, k: String): Unit = c match
      case Core.Lam(ps, b) => ps.foreach(bind(_, k)); go(b, k)
      case Core.App(fn, as, _) => go(fn, k); as.foreach(go(_, k))
      case Core.Let(bs, b) => bs.foreach((i, r) => { bind(i, k); go(r, k) }); go(b, k)
      case Core.Case(s, arms, _) => go(s, k); arms.foreach(a => { pat(a.pat, k); a.guard.foreach(go(_, k)); go(a.body, k) })
      case Core.Handle(cm, ops, pu, _) => go(cm, k); ops.foreach(o => go(o._2, k)); pu.foreach(p => go(p._1, k))
      case Core.Match(s, arms, _) => go(s, k); arms.foreach(go(_, k))
      case Core.Hole(h) => if h.target != null then go(h.target, k)
      case _ =>
    l.program.defs.foreach { case (k, GlobalDef.Value(b, _)) => go(b, k); case _ => }
    println(s"$dups duplicate binders, ${seen.size} binders")

/** Developer tool: the core code of globals (after Opt unless RANA_NO_OPT). usage: DumpCore FILE TEXT */
object DumpCore:
  import rana.core.*
  def show(c: Core): String = c match
    case Core.Local(id, _) => s"v$id"
    case Core.Global(k, _) => k
    case Core.Prim(n, _) => "#" + n
    case Core.Lit(v) => v.toString.take(10)
    case Core.Con(i, _) => i.name
    case Core.Lam(ps, b) => s"(\\${ps.map("v" + _).mkString(" ")}. ${show(b)})"
    case Core.App(f, as, _) => (f :: as).map(show).mkString("(", " ", ")")
    case Core.Let(bs, b) => s"(let ${bs.map((i, r) => s"v$i = ${show(r)}").mkString("; ")} in ${show(b)})"
    case Core.Case(s, arms, _) => s"(case ${show(s)} ${arms.map(a => s"| ${a.pat} -> ${show(a.body)}").mkString(" ")})"
    case Core.Match(s, arms, _) => s"(match ${show(s)} ${arms.map(show).mkString(" | ")})"
    case Core.Handle(cm, ops, _, _) => s"(handle ${show(cm)} ${ops.map(o => o._1 + "=" + show(o._2)).mkString(" ")})"
    case Core.Hole(h) => if h.target == null then "?" else "?" + show(h.target)
    case Core.Perform(k, _) => "perform " + k
  def main(args: Array[String]): Unit =
    if System.getenv("RANA_NO_SNAPSHOT") != null then Driver.useSnapshot = false
    val l = Driver.load(List((args(0), Platform0.read(args(0)))), ".")
    val p = if System.getenv("RANA_NO_OPT") != null then l.program else Opt.run(l.program)
    p.defs.foreach { case (k, GlobalDef.Value(b, _)) if k.contains(args(1)) => println(s"$k = ${show(b)}"); case _ => }

/** Developer check: the time to build the table of built-ins, three times in one process */
object PrimTime:
  def main(args: Array[String]): Unit =
    val rt = new Runtime(Driver.load(List(("x.rana", "project { entry: Main.main, },\nmain: Io.println \"hi\",")), ".").program.preludeCtors, StdOutput)
    for _ <- 1 to 3 do
      val t = System.nanoTime(); val pt = new Prims.Table(rt); List("Num.add", "#List.fold", "Io.println").foreach(pt.get); println((System.nanoTime() - t) / 1e6)

/** Developer check: the ASCII code points in UnicodeData.invisible, and the time of a first tokenize */
object InvisibleAscii:
  def main(args: Array[String]): Unit =
    val t0 = System.nanoTime()
    rana.syntax.Lexer.tokenize(new Source("x", "main: Io.println \"hello\",\n"))
    val t1 = System.nanoTime()
    rana.syntax.Lexer.tokenize(new Source("x", "main: Io.println \"hello\",\n"))
    val t2 = System.nanoTime()
    println(s"first ${(t1 - t0) / 1e6} ms, second ${(t2 - t1) / 1e6} ms")
    println((0 until 0x80).filter(c => rana.text.Grapheme.inRanges(rana.text.UnicodeData.invisible, c)).map(c => f"$c%02x").mkString(" "))
