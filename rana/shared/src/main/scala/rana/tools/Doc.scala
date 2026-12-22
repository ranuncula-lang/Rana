package rana.tools

import rana.{Cp, Diag, Driver, PreludeSource, Source}
import rana.check.PrimSigs
import rana.platform.Platform
import rana.syntax.{Item, Lexer, Parser, TypeNames}
import scala.collection.mutable

/** `rana doc` (a port of the OCaml rana's bin/tools.ml): the `;;;` comments written on the lines right before a
  * definition, with its name and type, as Markdown. `--prelude` documents the prelude (without internal `#` names)
  * and the built-in functions. Private names starting with `_` are left out unless `withPrivate`. */
object Doc:
  /** the `;;;` lines right before the line of offset off (only when off is the first token of its line, or follows
    * `type` or `alias`) */
  def docAbove(cps: Array[Int], off: Int): List[String] =
    def str(a: Int, z: Int) = new String(cps, a, math.max(0, z - a))
    def lastNl(from: Int): Int = { var k = from; while k >= 0 && cps(k) != '\n' do k -= 1; k }
    val lineStart = if off > 0 then lastNl(off - 1) + 1 else 0
    val before = str(lineStart, off).trim
    if !(before == "" || before == "type" || before == "alias") then Nil
    else
      def go(stop: Int, acc: List[String]): List[String] =
        if stop <= 0 then acc
        else
          val a = if stop >= 2 then lastNl(stop - 2) + 1 else 0
          val l = str(a, stop - 1).trim
          if l.startsWith(";;;") then
            val body = l.substring(3)
            go(a, (if body.startsWith(" ") then body.substring(1) else body) :: acc)
          else acc
      go(lineStart, Nil)

  /** (namespaces, name, offset, constructor names if a type). Loose bindings are in `loose` */
  def itemDefs(loose: List[String], items: List[Item]): List[(List[String], String, Int, Option[List[String]])] =
    val out = mutable.ListBuffer[(List[String], String, Int, Option[List[String]])]()
    def go(path: List[String], it: Item): Unit = it match
      case Item.IValue(n, p, _, _) => out += ((path, n, p.off, None))
      case Item.IAnn(n, p, _, _, _) => out += ((path, n, p.off, None))
      case Item.IImpl(n, p, _, _) => out += ((path, n, p.off, None))
      case Item.IType(d) => out += ((path, d.name, d.pos.off, Some(d.ctors.map(_.name))))
      case Item.IAlias(n, p, _, _, _) => out += ((path, n, p.off, Some(Nil)))
      case Item.INs(n, _, items) => items.foreach(go(path ++ n.split('.').toList, _))
      case _ =>
    items.foreach {
      case i: Item.INs => go(Nil, i)
      case i => go(loose, i)
    }
    out.toList

  def parse(name: String, text: String, internal: Boolean): List[Item] =
    val toks = Lexer.tokenize(new Source(name, text), internal)
    val types = new TypeNames
    types.collect(toks)
    Parser.parseSource(toks, types, internal)

  /** the Markdown for the sources (or the prelude); throws Diag.Error */
  def apply(sources: List[(String, String)], baseDir: String, prelude: Boolean, withPrivate: Boolean): String =
    val srcs = if prelude then List(("prelude.rana", PreludeSource.text)) else sources
    val loaded =
      if prelude then Driver.load(List(("<doc>", "main: 0,\n")), baseDir, Driver.Mode.Check)
      else Driver.load(srcs, baseDir, Driver.Mode.Check)
    def types(full: String): List[String] =
      if prelude then loaded.preludeType(full).toList else loaded.report.filter(_._1 == full).map(_._2)
    val libSources =
      if prelude then Nil
      else loaded.libFiles.map(f => (f, try Driver.decode(f, Platform.readBytes(f)) catch case _: Exception => ""))
    val single = srcs.length == 1
    val out = new java.lang.StringBuilder
    (srcs ++ libSources).foreach { (name, text) =>
      val cps = Cp.array(text)
      val defs = itemDefs(if prelude then Nil else if single then List("Main") else Nil, parse(name, text, prelude))
      val b = new java.lang.StringBuilder
      b.append(s"# ${if prelude then "Prelude" else Diag.safe(name, keepTab = false)}\n")
      val seen = mutable.HashMap[String, List[String]]()
      val order = mutable.ListBuffer[String]()
      var curNs: Option[List[String]] = None
      // the description is filled in later (it may be written before either the annotation or the definition)
      val parts = mutable.ListBuffer[Either[String, String]]()
      def flush(): Unit = { parts += Left(b.toString); b.setLength(0) }
      defs.foreach { (path, n, off, ctorNames) =>
        val full = (path :+ n).mkString(".")
        val hidden = n(0) == '#' || (!withPrivate && n(0) == '_')
        val docs = docAbove(cps, off)
        seen.get(full) match
          case Some(r) => if r.isEmpty then seen(full) = docs
          case None if hidden =>
          case None =>
            seen(full) = docs
            if path.nonEmpty && !curNs.contains(path) then
              curNs = Some(path)
              b.append(s"\n## Namespace `${path.mkString(".")}`\n")
            b.append(s"\n### `$n`\n\n```\n")
            def show(full: String, ctor: Boolean = false): Unit =
              // a constructor with the name of its type: its `Type` line is already printed
              val ts = types(full).filterNot(t => ctor && t == "Type")
              if ts.isEmpty then b.append(full + "\n") else ts.foreach(t => b.append(s"$full: $t\n"))
            ctorNames match
              case Some(cs) => b.append(s"$full: Type\n"); cs.foreach(c => show((path :+ c).mkString("."), ctor = true))
              case None => show(full)
            b.append("```\n")
            flush()
            parts += Right(full)
      }
      flush()
      parts.foreach {
        case Left(s) => out.append(s)
        case Right(full) => seen.get(full) match
          case Some(d) if d.nonEmpty => out.append("\n" + d.map(Diag.safe(_, keepTab = true)).mkString("\n") + "\n")
          case _ =>
      }
      // the built-in functions (they have no source here): names and types by namespace
      if prelude then
        def ns(n: String) = n.lastIndexOf('.') match { case -1 => ""; case k => n.substring(0, k) }
        val builtins = PrimSigs.generated.toList
          .filter((n, _) => n.nonEmpty && n(0) != '#' && !seen.contains(n) && !n.contains('#'))
          .map((n, v) => (n, v._1)).distinct.sorted
          .sortBy((n, _) => ns(n))
        out.append("\n# Built-in functions\n\nImplemented inside Rana. Their types are shown as declared.\n")
        var cur: Option[String] = None
        builtins.foreach { (n, t) =>
          if !cur.contains(ns(n)) then
            cur = Some(ns(n))
            out.append(s"\n## ${if ns(n) == "" then "Without a namespace" else "Namespace `" + ns(n) + "`"}\n\n")
          out.append(s"- `$n: $t`\n")
        }
    }
    out.toString
