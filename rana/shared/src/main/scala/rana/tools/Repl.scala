package rana.tools

import rana.{Cp, Diag, Driver, Pos, Source}
import rana.eval.{ExitCode, Output}
import rana.syntax.{Item, Lexer, Parser, Tok, Token, TypeNames}
import scala.collection.mutable

/** The REPL and `rana -e` (a port of the OCaml rana's bin/tools.ml).
  *
  * Each input is read as a single source (loose bindings are the namespace Main).
  *  - An input of definitions is remembered for later inputs (the `,` after the last one may be left out).
  *    Redefining a name drops the earlier input that defined it.
  *  - Anything else is an expression: it becomes the entry `Main.repl-input`, is evaluated and shown with inspect
  *    (run if its type is Io).
  *  - Several lines are one input only while a bracket, a string or an interpolation `\(` is open (S2).
  *  - An input is parsed on its own before it is wrapped, so it cannot close or break the wrapping (A3); diagnostics
  *    point into the text the user wrote.
  *  - `:type expr`, `:defs`, `:reset`, `:help`, `:quit`. */
object Repl:
  val entryName = "repl-input"

  /** `:quit` */
  final class Quit extends Exception(null, null, false, false)

  private def isSpace(c: Int) = c == ' ' || c == '\t' || c == '\n' || c == '\r'

  /** the innermost bracket, string or interpolation left open, and the first closing bracket without a match
    * (offsets in code points) */
  def scanBrackets(text: String): (Option[Int], Option[Int]) =
    val cps = Cp.array(text)
    val n = cps.length
    // frames: 'P' a bracket, 'S' a string, 'I' an interpolation inside a string, each with its offset
    var stack: List[(Char, Int)] = Nil
    var i = 0
    var unmatched: Option[Int] = None
    while i < n do
      val c = cps(i)
      stack match
        case ('S', _) :: rest =>
          if c == '\\' && i + 1 < n && cps(i + 1) == '(' then { stack = ('I', i) :: stack; i += 1 }
          else if c == '\\' then i += 1
          else if c == '"' then stack = rest
        case st =>
          c match
            case '"' => stack = ('S', i) :: st
            case ';' => while i + 1 < n && cps(i + 1) != '\n' do i += 1
            case '(' | '[' | '{' => stack = ('P', i) :: st
            case ')' | ']' | '}' =>
              st match
                case (('P' | 'I'), _) :: rest => stack = rest
                case _ => if unmatched.isEmpty then unmatched = Some(i)
            case _ =>
      i += 1
    (stack.headOption.map(_._2), unmatched)

  def inputOpen(text: String): Boolean = scanBrackets(text)._1.isDefined

  /** the last token of the input that is not the end (None if the input cannot be read into tokens) */
  def lastToken(input: String): Option[Token] =
    try Lexer.tokenize(new Source("<repl>", input)).filterNot(_.tok == Tok.Eof).lastOption
    catch case _: Diag.Error => None

  /** the input with `,` after its last item, on a new line so that a comment at the end does not hide it */
  def withComma(input: String): String = lastToken(input) match
    case Some(t) if t.tok == Tok.Comma => input
    case Some(_) => input + "\n,"
    case None => if input.trim.isEmpty then input else input + "\n,"

  /** an expression input without its final `,` */
  def withoutComma(input: String): String = lastToken(input) match
    case Some(t) if t.tok == Tok.Comma => Cp.slice(Cp.array(input), 0, t.pos.off)
    case _ => input

  enum Kind:
    case Error(e: Diag.Error)
    case Expr
    case Defs(names: List[String])
    case Empty

  private def syntaxError(code: String, msg: String, p: Option[Pos]) = new Diag.Error(Diag.Kind.Syntax, code, msg, p)

  /** what an input is, read on its own before anything is wrapped around it (A3) */
  def classify(input: String): Kind =
    def at(off: Int) = Some(Pos(new Source("<repl>", input), off))
    scanBrackets(input) match
      case (_, Some(off)) =>
        Kind.Error(syntaxError("E0809", s"this `${new String(Character.toChars(Cp.array(input)(off)))}` closes no bracket", at(off)))
      case (Some(off), None) =>
        Kind.Error(syntaxError("E0808", "the input ends before this bracket, string or `\\(` is closed", at(off)))
      case (None, None) =>
        val text = withComma(input)
        val src = new Source("<repl>", text)
        try
          val toks = Lexer.tokenize(src)
          val types = new TypeNames
          types.collect(toks)
          Parser.parseSource(toks, types, exprs = true) match
            case List(Item.IExpr(_)) => Kind.Expr
            case items =>
              val names = items.map {
                case Item.IValue(n, _, _, _) => Right(List(n))
                case Item.IAnn(n, _, _, _, _) => Right(List(n))
                case Item.IImpl(n, _, _, _) => Right(List(n))
                case Item.IType(d) => Right(d.name :: d.ctors.map(_.name))
                case Item.IEffect(d) => Right(d.name :: d.ops.map(_._1))
                case Item.IAlias(n, _, _, _, _) => Right(List(n))
                case Item.INs(n, _, _) => Right(List(n))
                case Item.INsAlias(n, _, _, _) => Right(List(n))
                case Item.IDestr(_, _, _) => Right(Nil)
                case it => Left(it.pos)
              }
              names.collectFirst { case Left(p) => p } match
                case Some(p) =>
                  Kind.Error(syntaxError("E0806",
                    "an input is either one expression or a sequence of definitions (`project { }` and expressions among definitions are not accepted)",
                    Some(p)))
                case None =>
                  if items.isEmpty then Kind.Empty
                  else Kind.Defs(names.collect { case Right(l) => l }.flatten.distinct.sorted)
        catch
          case e: Diag.Error =>
            // a position in the `,` added after the input is the end of the input
            val cps = Cp.array(input)
            var n = cps.length
            while n > 0 && isSpace(cps(n - 1)) do n -= 1
            val p = e.pos.map(q => if q.src.name == "<repl>" && q.off >= n then Pos(new Source("<repl>", input), n) else q)
            Kind.Error(new Diag.Error(e.kind, e.code, e.msg, p, e.related))

  val help = ";; expr: evaluate and print (run it if Io) / name: expr: define / :type expr / :defs / :reset / :quit"

/** One REPL session. `eval` takes one input and returns whether it succeeded (throws Repl.Quit for `:quit`; with
  * `once` (rana -e), Io.exit throws ExitCode). Output and diagnostics go to `out`. */
final class ReplSession(out: Output, baseDir: String = ".", args: List[String] = Nil, once: Boolean = false,
                        maxMemory: Long = 0):
  import Repl.*

  /** whether the last failure was a runtime failure (exit code 3 for rana -e) */
  var lastErrorRuntime = false
  private var defs: List[(List[String], String)] = Nil
  private val shown = mutable.HashSet[String]()

  private def println(s: String): Unit = out.out(s + "\n")
  private def eprintln(s: String): Unit = out.err(s + "\n")

  private enum Body:
    case Defs
    case Type(e: String)
    case Run(e: String)

  /** the program for an input, and the parts that the user wrote (offset in code points, text; the newest first) */
  private def program(body: Body): (String, List[(Int, String)]) =
    val b = new java.lang.StringBuilder
    var len = 0
    var segs: List[(Int, String)] = Nil
    def add(t: String): Unit = { b.append(t); len += Cp.array(t).length }
    def user(t: String): Unit = { segs = (len, t) :: segs; add(t) }
    defs.foreach { (_, d) => user(d); add("\n") }
    body match
      case Body.Defs =>
      case Body.Type(e) => add(s"$entryName: (\n"); user(withoutComma(e)); add("\n),\n")
      case Body.Run(e) =>
        add(s"project { entry: Main.$entryName, },\n$entryName: (\n")
        user(withoutComma(e))
        add("\n),\n")
    (b.toString, segs)

  /** a position in the program as a position in the input the user wrote; text added around the input is the start
    * of the newest input */
  private def remap(segs: List[(Int, String)])(p: Pos): Option[Pos] =
    if p.src.name != "<repl>" then Some(p)
    else
      def at(st: Int, t: String, off: Int) = Pos(new Source("<repl>", t), off - st)
      segs.find((st, t) => p.off >= st && p.off <= st + Cp.array(t).length) match
        case Some((st, t)) => Some(at(st, t, p.off))
        case None =>
          segs match
            case (st, t) :: _ =>
              val cps = Cp.array(t)
              var k = 0
              while k < cps.length && (cps(k) == ' ' || cps(k) == '\t' || cps(k) == '\n' || cps(k) == '\r') do k += 1
              Some(at(st, t, st + k))
            case Nil => None

  private def warn(segs: List[(Int, String)], ws: List[Diag.Warn]): Unit =
    ws.foreach { w =>
      val r = Diag.render(Diag.Kind.Warning, w.code, w.msg, remap(segs)(w.pos), Nil)
      if !shown(r) then { shown += r; eprintln(r) }
    }

  /** a Fail left in an input of the interactive REPL (A78, N159): `failed: ...`, and the REPL goes on */
  private final class InputFailed(val msg: String) extends Exception(msg, null, false, false)

  private def run(mode: Driver.Mode, prog: (String, List[(Int, String)])): Either[String, Driver.RunOut] =
    val (src, segs) = prog
    // rana -e ends with exit code 1 as `rana run` does; the interactive REPL shows the failure and waits
    val setup: rana.eval.Runtime => Unit =
      if once then _ => () else rt => rt.entryFailed = msg => throw new InputFailed(msg)
    try
      val r = Driver.runSources(List(("<repl>", src)), out, baseDir, mode, args, maxMemory, setup)
      warn(segs, r.warnings)
      Right(r)
    catch
      case e: InputFailed =>
        rana.platform.Platform.flush()
        Left("failed: " + e.msg)
      case e: ExitCode =>
        if once then throw e
        Right(Driver.RunOut(s"[exit ${e.code}]", false, Nil))
      case e: Diag.Error =>
        warn(segs, e.warnings)
        lastErrorRuntime = false
        val related = e.related.flatMap((q, n) => remap(segs)(q).map((_, n)))
        Left(Diag.render(e.kind, e.code, e.msg, e.pos.flatMap(remap(segs)), related))
      case e: Diag.Runtime =>
        lastErrorRuntime = true
        Left(e.render)
      case _: StackOverflowError =>
        lastErrorRuntime = true
        Left("runtime error [R0016]: " + Driver.recursionLimitMsg)
      case _: OutOfMemoryError =>
        lastErrorRuntime = true
        Left("runtime error [R0001]: out of memory")

  private def syntaxFail(e: Diag.Error): Boolean =
    lastErrorRuntime = false
    eprintln(Diag.render(e.kind, e.code, e.msg, e.pos, Nil))
    false

  private val s4Codes = Set("E0296", "E0451", "E0407", "E0262", "E0408", "E0409")

  def eval(input: String): Boolean =
    val t = input.trim
    if t.isEmpty then true
    else if t == ":quit" || t == ":q" then throw new Quit
    else if t == ":defs" then { defs.foreach((_, d) => println(d)); true }
    else if t == ":reset" then { defs = Nil; println(";; definitions cleared"); true }
    else if t == ":help" then { println(help); true }
    else if t.length > 6 && t.startsWith(":type ") then
      val e = t.substring(6)
      classify(e) match
        case Kind.Error(err) => syntaxFail(err)
        case Kind.Defs(_) | Kind.Empty => syntaxFail(new Diag.Error(Diag.Kind.Syntax, "E0807", "`:type` takes one expression", None))
        case Kind.Expr =>
          run(Driver.Mode.Check, program(Body.Type(e))) match
            case Right(r) =>
              val key = s"Main.$entryName: "
              println(r.text.split("\n").find(l => l.length > key.length && l.startsWith(key)).map(_.substring(key.length)).getOrElse(r.text))
              true
            case Left(e) => eprintln(e); false
    else
      classify(input) match
        case Kind.Error(err) if s4Codes(err.code) =>
          // checked with the definitions, so that the hint of S4 can be given
          val old = defs
          defs = old :+ ((Nil, withComma(input)))
          val r = run(Driver.Mode.Check, program(Body.Defs))
          defs = old
          r match
            case Left(e) if Driver.s4Hinted => eprintln(e); false
            case _ => syntaxFail(err)
        case Kind.Error(err) => syntaxFail(err)
        case Kind.Empty => true
        case Kind.Defs(names) =>
          val old = defs
          defs = old.filterNot((ns, _) => ns.exists(names.contains)) :+ ((names, withComma(input)))
          run(Driver.Mode.Check, program(Body.Defs)) match
            case Right(_) => println(";; " + names.mkString(" ")); true
            case Left(e) => defs = old; eprintln(e); false
        case Kind.Expr =>
          run(Driver.Mode.Run, program(Body.Run(input))) match
            case Right(r) => if !r.ioRan then println(r.text); true
            case Left(e) => eprintln(e); false

object TestOnce:
  /** rana test -e SOURCE (N106, N111): the input is one source and its Test bindings are run and reported as by rana
    * test; expressions in it are left out with the warning W0016. Returns the exit code. */
  def run(src: String, out: Output, args: List[String] = Nil, maxMemory: Long = 0): Int =
    val input = Repl.withComma(src) + "\n"
    val source = new Source("<repl>", input)
    val cps = Cp.array(input)
    val exprs =
      try
        val toks = Lexer.tokenize(source)
        val types = new TypeNames
        types.collect(toks)
        val starts = Parser.parseSource(toks, types, exprs = true).map(it => (it.pos.off, it))
        def go(l: List[(Int, Item)]): List[(Int, Int)] = l match
          case (off, Item.IExpr(_)) :: rest =>
            val stop = rest match { case (o, _) :: _ => o; case Nil => cps.length }
            (off, stop) :: go(rest)
          case _ :: rest => go(rest)
          case Nil => Nil
        go(starts)
      catch case e: Diag.Error =>
        out.err(e.render + "\n")
        return 2
    val b = cps.clone()
    exprs.foreach((a, z) => (a until z).foreach(k => if b(k) != '\n' then b(k) = ' '))
    exprs.foreach { (a, _) =>
      out.err(Diag.render(Diag.Kind.Warning, "W0016",
        "`rana test -e` runs only the `Test` bindings of its input; this expression is not evaluated", Some(Pos(source, a)), Nil) + "\n")
    }
    try
      val r = Driver.runSources(List(("<repl>", new String(b, 0, b.length))), out, ".", Driver.Mode.Test, args, maxMemory)
      r.warnings.foreach(w => out.err(w.render + "\n"))
      out.out(r.text + "\n")
      if r.testsRuntimeFailed then 3 else if r.testsFailed then 1 else 0
    catch
      case e: ExitCode => e.code
      case e: Diag.Error =>
        e.warnings.foreach(w => out.err(w.render + "\n"))
        out.err(e.render + "\n")
        2
      case e: Diag.Runtime => out.err(e.render + "\n"); 3
      case _: StackOverflowError => out.err(s"runtime error [R0016]: ${Driver.recursionLimitMsg}\n"); 3
      case _: OutOfMemoryError => out.err("runtime error [R0001]: out of memory\n"); 3
