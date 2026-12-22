package rana

import rana.check.Snapshot
import rana.core.*
import rana.eval.*
import rana.eval.HttpHost.{Req, Res}
import rana.platform.Platform
import scala.collection.mutable

/** A program whose entry is the handler of a server, `Request -> Eff {..} Response` (A72-6): `rana serve` loads it
  * and runs the entry for each request; `rana bundle --target workers` checks it once and writes its simplified code
  * (`bundle`), which a Worker reads (`read`) without the checker (A70-2). */
object Server:
  /** the handler ended with `Fail` (a Fail Error that reached the entry): the request gets 500 */
  final class Failed(val msg: String) extends RuntimeException(msg, null, false, false)

  /** check sources whose entry is a server's handler and simplify the code once (instances share it) */
  def load(sources: List[(String, String)], baseDir: String): (Program, List[Diag.Warn]) =
    val l = Driver.load(sources, baseDir, Driver.Mode.Serve)
    (rana.ir.Opt.run(l.program).copy(preOptimized = Map()), l.warnings)

  /** the keys of the globals that the code from `roots` uses (constructors and operations are always kept) */
  private def reachable(prog: Program, roots: List[String]): Set[String] =
    val bodies = prog.defs.collect { case (k, GlobalDef.Value(b, _)) => k -> b }.toMap
    val seen = mutable.HashSet[String]()
    val seenHoles = new java.util.IdentityHashMap[HoleRef, Unit]()
    val todo = mutable.Stack[Core]()
    def global(k: String): Unit = if !seen(k) then { seen += k; bodies.get(k).foreach(todo.push) }
    roots.foreach(global)
    def pat(p: CPat): Unit = p match
      case CPat.Con(_, as) => as.foreach(pat)
      case CPat.View(f, q) => todo.push(f); pat(q)
      case _ =>
    while todo.nonEmpty do
      todo.pop() match
        case Core.Global(k, _) => global(k)
        case Core.Lam(_, b) => todo.push(b)
        case Core.App(f, as, _) => todo.push(f); as.foreach(todo.push)
        case Core.Let(bs, b) => bs.foreach(x => todo.push(x._2)); todo.push(b)
        case Core.Case(s, arms, _) =>
          todo.push(s)
          arms.foreach(a => { pat(a.pat); a.guard.foreach(todo.push); todo.push(a.body) })
        case Core.Handle(c, ops, pure, _) => todo.push(c); ops.foreach(o => todo.push(o._2)); pure.foreach(p => todo.push(p._1))
        case Core.Match(s, arms, _) => todo.push(s); arms.foreach(todo.push)
        case Core.Hole(h) => if h.target != null && !seenHoles.containsKey(h) then { seenHoles.put(h, ()); todo.push(h.target) }
        case _ =>
    seen.toSet

  /** the bytes of a checked server program with the code it uses, for a Worker; `moduleName` names the module of
    * each extern function in the Worker */
  def bundle(sources: List[(String, String)], baseDir: String, moduleName: ExternSpec => String): (Array[Byte], List[Diag.Warn], Program) =
    val l = Driver.load(sources, baseDir, Driver.Mode.Serve)
    val p2 = rana.ir.Opt.run(l.program)
    val roots = (l.program.entry.map(_._1) ++ l.program.inspect).toList
    val keep = reachable(p2, roots)
    val kept = p2.copy(defs = p2.defs.filter((k, d) => keep(k) || !d.isInstanceOf[GlobalDef.Value]), preOptimized = Map())
    val bytes = Snapshot.writeProgram(PreludeSource.text, Driver.preludeSource, kept, l.program.preOptimized.keySet, moduleName)
    (bytes, l.warnings, l.program)

  /** a bundle read back; the extern functions get the modules the host gives by name (Platform.wasmLoadStd) */
  def read(bytes: Array[Byte]): Program =
    val (prog, mods) = Snapshot.readProgram(bytes, PreludeSource.text, () => Driver.preludeSource)
      .getOrElse(Diag.internal("the bundle was made by another Rana (its prelude differs)"))
    val loaded = mutable.HashMap[String, platform.WasmInstance]()
    val externs = prog.externs.map { (k, x) =>
      val name = mods.find(_._1 == k).get._2
      val w = loaded.getOrElseUpdate(name, Platform.wasmLoadStd(name, Diag.internal(s"no module $name")) match
        case Right(w) => w
        case Left(e) => Diag.internal(s"cannot load the module $name: $e"))
      k -> x.copy(module = w)
    }
    prog.copy(externs = externs)

  /** a loaded server: its code compiled once (`prog` is already simplified). `call` runs the entry for one request
    * on a machine of its own: a Worker starts other requests while one waits for Http.send, and a machine holds the
    * stack of one run. On the JVM, `rana serve` keeps a pool of instances, one per request at a time. */
  final class Instance(prog: Program, output: Output):
    val session = new Driver.Session(prog, output, optimized = true)
    val runtime: Runtime = session.runtime
    runtime.entryFailed = msg => throw new Failed(msg)
    private val entryKey = prog.entry.getOrElse(Diag.internal("no entry"))._1
    private val failAct = new Action("Fail.fail", false, (m, a) => throw new Failed(Show.display(m, m.force(a(0)))))
    private val hostOps: String => Action = k => if k == "Fail.fail" then failAct else session.hostOps(k)

    /** one request: `start` gives the response when it is there (Left: the machine waits for the host, and
      * `continue` takes the result of the pending operation). Throws Failed, Diag.Runtime or ExitCode. */
    final class Call(req: Req):
      private val m = session.newMachine()
      m.hostOps = hostOps
      def start(): Either[Pending, Res] =
        val comp = m.apply(m.force(session.globalThunk(entryKey)), Array(Thunk.done(HttpHost.requestValue(runtime, req))))
        finish(m.runMain(Thunk.done(comp)))
      def continue(v: Value): Either[Pending, Res] = finish(m.resume(v))
      def fail(msg: String): Nothing = m.resumeFailure(msg)
      def cancel(seconds: Int): Unit = { m.timeoutSec = seconds; m.cancelled = true }
      private def finish(v: Value): Either[Pending, Res] =
        if v eq Machine.Suspended then Left(m.pending)
        else Right(HttpHost.response(m, v))

    def call(req: Req): Call = new Call(req)
