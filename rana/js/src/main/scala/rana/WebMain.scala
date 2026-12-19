package rana

import rana.eval.Output
import scala.scalajs.js
import scala.scalajs.js.annotation.JSExportTopLevel

/** Entry points of the browser build (an ES module; the code itself is WebAssembly). */
object WebMain:
  @JSExportTopLevel("version")
  val version: String = Driver.version

  /** Run a program. Output goes to the given functions. The Promise gives the exit code once the program has finished,
    * including waiting for host operations (fetch, timers): the machine stops and continues without JSPI. */
  @JSExportTopLevel("run")
  def run(name: String, src: String, outFn: js.Function1[String, Unit], errFn: js.Function1[String, Unit],
          opts: js.UndefOr[js.Dynamic] = js.undefined): js.Promise[Int] =
    // opts.internal: the test hook that lets sources use internal names (Driver.internalNames)
    Driver.internalNames = opts.exists(o => o.internal.asInstanceOf[js.UndefOr[Boolean]].getOrElse(false))
    new js.Promise[Int]((resolve, _) =>
      val output = new Output:
        def out(s: String): Unit = outFn(s)
        def err(s: String): Unit = errFn(s)
      val (session, st) = Driver.start(List((name, src)), output)
      def step(st: Driver.Status): Unit = st match
        case Driver.Status.Finished(c) => resolve(c)
        case Driver.Status.Waiting(p) =>
          p.onDone(v => step(session.get.resume(v)), msg => step(session.get.fail(msg)))
      step(st)
    )

  @JSExportTopLevel("graphemeCheck")
  def graphemeCheck(data: String): js.Array[Any] =
    val (ok, total, fails) = GraphemeCheck.run(data)
    js.Array(ok, total, js.Array(fails*))

  @JSExportTopLevel("graphemes")
  def graphemes(s: String): js.Array[String] = js.Array(rana.text.Grapheme.clusters(s)*)
