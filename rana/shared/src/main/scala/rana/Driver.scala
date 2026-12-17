package rana

import rana.check.Checker
import rana.core.{CtorInfo, Desugar, GlobalDef, Program}
import rana.eval.*
import rana.ir.Compile
import rana.syntax.Parser

/** The stages: lexing and parsing (syntax), desugaring into the core language (core), type checking (check; not yet),
  * intermediate code (ir), evaluation (eval). Shared by the JVM command line and the browser build. */
object Driver:
  val version = "0.1.0-proto (Ranuncula 0.10 subset, Scala)"

  private lazy val preludeDecls = Parser.parseFile("<prelude>", PreludeSource.text)

  /** parse, desugar and check a program made of the prelude and the given files (name, source) */
  def load(files: List[(String, String)]): Program =
    val d = new Desugar
    d.addFile(preludeDecls, prelude = true)
    files.foreach((name, src) => d.addFile(Parser.parseFile(name, src), prelude = false))
    Checker.check(d.result())

  enum Status:
    case Finished(code: Int)
    case Waiting(p: Pending)

  /** One run of a program. The machine may stop at an operation that finishes later (browser); then `status` is
    * Waiting, and the host calls `resume` or `fail` when it finishes. */
  final class Session(prog: Program, output: Output):
    private val ctors: Map[String, CtorInfo] = prog.defs.collect { case (k, GlobalDef.Ctor(i)) => k -> i }.toMap
    val runtime = new Runtime(ctors, output)
    val machine = new Machine(runtime)
    private val globals = new Compile(prog, Prims.table(runtime), ctors).run()

    def global(name: String): Thunk = globals(name)

    def start(): Status =
      prog.entry match
        case None =>
          output.err("error: no entry (write `project { entry: Main.main, },`)\n")
          Status.Finished(2)
        case Some((name, _)) =>
          guard {
            val t = globals(name)
            machine.force(t) match
              case _: Io => finish(machine.runMain(t))
              case v =>
                output.out(Show.inspect(machine, v) + "\n")
                Status.Finished(0)
          }

    def resume(v: Value): Status = guard(finish(machine.resume(v)))
    def fail(msg: String): Status = guard(machine.resumeFailure(msg))

    private def finish(r: Value): Status =
      if r eq Machine.Suspended then Status.Waiting(machine.pending) else Status.Finished(0)

    private def guard(body: => Status): Status =
      try body
      catch
        case e: Diag.Runtime =>
          output.err(e.render + "\n")
          Status.Finished(3)
        case _: StackOverflowError =>
          output.err("runtime error: the host stack overflowed (a built-in recursed too deeply)\n")
          Status.Finished(3)

  /** load and start; syntax and name errors give exit code 2 */
  def start(files: List[(String, String)], output: Output): (Option[Session], Status) =
    try
      val s = Session(load(files), output)
      (Some(s), s.start())
    catch
      case e: Diag.Error =>
        output.err(e.render + "\n")
        (None, Status.Finished(2))
