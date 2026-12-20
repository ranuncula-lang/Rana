package rana

import rana.check.{Checker, Snapshot}
import rana.core.*
import rana.eval.*
import rana.platform.Platform
import scala.collection.mutable

/** A70 prototype: a program whose entry is `Request -> Eff {..} Response`, checked once (`bundle`, when the Worker
  * is made) and run for each request from the checked bytes (`Server.Instance`), without the checker. */
object Server:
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

  /** check the sources with a server entry and give the bytes of the simplified program (only the code it uses
    * when `prune`), and the warnings */
  def bundle(sources: List[(String, String)], baseDir: String = ".", prune: Boolean = true): (Array[Byte], List[Diag.Warn]) =
    Checker.serverEntry = true
    try
      val l = Driver.load(sources, baseDir)
      if l.program.externs.nonEmpty then Diag.internal("a server cannot use `extern` yet (A70 prototype)")
      val p2 = rana.ir.Opt.run(l.program)
      val roots = (l.program.entry.map(_._1) ++ l.program.inspect).toList
      val keep = if prune then reachable(p2, roots) else p2.defs.map(_._1).toSet
      val kept = p2.copy(defs = p2.defs.filter((k, d) => keep(k) || !d.isInstanceOf[GlobalDef.Value]), preOptimized = Map())
      val bytes = Snapshot.writeProgram(PreludeSource.text, Driver.preludeSource, kept, l.program.preOptimized.keySet)
      (bytes, l.warnings)
    finally Checker.serverEntry = false

  def read(bytes: Array[Byte]): Program =
    Snapshot.readProgram(bytes, PreludeSource.text, () => Driver.preludeSource)
      .getOrElse(Diag.internal("the bundle was made by another Rana (its prelude differs)"))

  final case class Req(method: String, url: String, headers: List[(String, String)], body: Array[Byte])
  final case class Res(status: Int, headers: List[(String, String)], body: Array[Byte])

  /** a loaded server: its code compiled once; `handle` runs the entry for one request, on a machine of its own
    * (a Worker starts other requests while one waits for Http.send, and a machine holds the stack of one run) */
  final class Instance(prog: Program, output: Output):
    private val session =
      val saved = Driver.optimize
      Driver.optimize = false // the code in the bundle is already simplified
      try new Driver.Session(prog, output) finally Driver.optimize = saved
    private val rt = session.runtime
    private val ctor = prog.preludeCtors
    private val sendAct = new Action("Http.send", false, (mach, a) => {
      val r = mach.force(a(0)).asInstanceOf[Con]
      def f(i: Int) = mach.force(r.fields(i))
      val req = Req(f(0).asInstanceOf[Text].s, f(1).asInstanceOf[Text].s, headersOf(mach, r.fields(2)),
        f(3).asInstanceOf[BytesV].b)
      rt.fromAsync(Platform.httpSend(req.method, req.url, req.headers, req.body)) {
        case Right((st, hs, b)) => response(Res(st, hs, b))
        case Left(msg) => Diag.runtime(s"Http.send failed: $msg")
      }
    })
    private val hostOps: String => Action = k => if k.endsWith("Http.send") then sendAct else null
    // A70-1: no standard input in a Worker
    rt.readLine = () => Diag.runtime("standard input is not available in this host")
    rt.readAll = () => Diag.runtime("standard input is not available in this host")

    private def text(s: String): Thunk = Thunk.done(new Text(s))
    private def headers(hs: List[(String, String)]): Thunk =
      Thunk.done(rt.list(hs.map((k, v) => rt.pair(text(k), text(v)))))
    private def headersOf(mach: Machine, t: Thunk): List[(String, String)] =
      Coll.items(mach, t).map { p =>
        val c = mach.force(p).asInstanceOf[Con]
        (mach.force(c.fields(0)).asInstanceOf[Text].s, mach.force(c.fields(1)).asInstanceOf[Text].s)
      }.toList
    private def response(r: Res): Value =
      new Con(ctor("Response"), Array(Thunk.done(Num.small(r.status)), headers(r.headers), Thunk.done(new BytesV(r.body))))

    /** one request: `start` gives the response when it is there (Left: the machine waits for the host, and
      * `continue` takes the result of the pending operation) */
    final class Call(req: Req):
      private val m = new Machine(rt)
      m.hostOps = hostOps
      def start(): Either[Pending, Res] =
        val reqV = new Con(ctor("Request"), Array(text(req.method), text(req.url), headers(req.headers),
          Thunk.done(new BytesV(req.body))))
        val key = prog.entry.getOrElse(Diag.internal("no entry"))._1
        val comp = m.apply(m.force(session.globalThunk(key)), Array(Thunk.done(reqV)))
        finish(m.runMain(Thunk.done(comp)))
      def continue(v: Value): Either[Pending, Res] = finish(m.resume(v))
      def fail(msg: String): Nothing = m.resumeFailure(msg)
      private def finish(v: Value): Either[Pending, Res] =
        if v eq Machine.Suspended then Left(m.pending)
        else
          val r = v.asInstanceOf[Con]
          val st = m.force(r.fields(0)) match
            case n: Small => n.v.toInt
            case _ => Diag.runtime("the status of the response is not a small whole number")
          Right(Res(st, headersOf(m, r.fields(1)), m.force(r.fields(2)).asInstanceOf[BytesV].b))

    def call(req: Req): Call = new Call(req)
    def handle(req: Req): Either[Pending, Res] = new Call(req).start()
