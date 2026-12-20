package rana.eval

import rana.Diag
import rana.platform.Platform

/** Http.send done by the host (A72): when no `handle` takes the operation, the request goes out through the platform
  * (java.net.http on the JVM, fetch in the browser and in Workers). A failure to get a response is the error
  * NetworkError, raised as `Fail` when a handler of Fail is there and a runtime failure otherwise. */
object HttpHost:
  /** the key of the operation Http.send of the prelude */
  val sendKey = "Http.send"

  final case class Req(method: String, url: String, headers: List[(String, String)], body: Array[Byte])
  final case class Res(status: Int, headers: List[(String, String)], body: Array[Byte])

  def text(s: String): Thunk = Thunk.done(new Text(s))

  def headers(rt: Runtime, hs: List[(String, String)]): Thunk =
    Thunk.done(rt.list(hs.map((k, v) => rt.pair(text(k), text(v)))))

  def headersOf(m: Machine, t: Thunk): List[(String, String)] =
    Coll.items(m, t).map { p =>
      val c = m.force(p).asInstanceOf[Con]
      (m.force(c.fields(0)).asInstanceOf[Text].s, m.force(c.fields(1)).asInstanceOf[Text].s)
    }.toList

  def request(m: Machine, v: Value): Req =
    val r = v.asInstanceOf[Con]
    def f(i: Int) = m.force(r.fields(i))
    Req(f(0).asInstanceOf[Text].s, f(1).asInstanceOf[Text].s, headersOf(m, r.fields(2)), f(3).asInstanceOf[BytesV].b)

  def requestValue(rt: Runtime, req: Req): Value =
    new Con(rt.ctor("Request"), Array(text(req.method), text(req.url), headers(rt, req.headers), Thunk.done(new BytesV(req.body))))

  def responseValue(rt: Runtime, r: Res): Value =
    new Con(rt.ctor("Response"), Array(Thunk.done(Num.small(r.status)), headers(rt, r.headers), Thunk.done(new BytesV(r.body))))

  /** a Response value read back; Left: what is wrong with it */
  def response(m: Machine, v: Value): Either[String, Res] =
    val r = v.asInstanceOf[Con]
    m.force(r.fields(0)) match
      case n: Small if n.v >= 200 && n.v <= 599 =>
        Right(Res(n.v.toInt, headersOf(m, r.fields(1)), m.force(r.fields(2)).asInstanceOf[BytesV].b))
      case n => Left(s"the status of the response is ${Show.display(m, n)}, not a whole number from 200 to 599")

  def sendAction(rt: Runtime): Action = new Action(sendKey, true, (m, a) => {
    val req = request(m, m.force(a(0)))
    rt.fromAsync(Platform.httpSend(req.method, req.url, req.headers, req.body)) {
      case Right((st, hs, b)) => rt.ok(responseValue(rt, Res(st, hs, b)))
      case Left(msg) => rt.errV(rt.error("NetworkError", new Text(msg)))
    }
  })
