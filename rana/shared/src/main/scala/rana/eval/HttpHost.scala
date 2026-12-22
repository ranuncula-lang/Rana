package rana.eval

import rana.Diag
import rana.platform.Platform

/** Http.send done by the host (A72): when no `handle` takes the operation, the request goes out through the platform
  * (java.net.http on the JVM, fetch in the browser and in Workers). The operation gives `Result Error Response`: a
  * request that gets no response is `Err (NetworkError ...)`. */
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

  private def isTchar(c: Char): Boolean =
    (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || "!#$%&'*+-.^_`|~".indexOf(c) >= 0

  private def isHeaderName(s: String): Boolean = s.nonEmpty && s.forall(isTchar)
  private def isHeaderValue(s: String): Boolean = s.forall(c => c == '\t' || (c >= 0x20 && c <= 0x7e))

  /** a Response value read back; throws Diag.Runtime (R0011 or R0014) when the status or a header is invalid */
  def response(m: Machine, v: Value): Res =
    val r = v.asInstanceOf[Con]
    val status = m.force(r.fields(0)) match
      case n: Small if n.v >= 200 && n.v <= 599 => n.v.toInt
      case n => Diag.runtimeCode("R0011", s"the status of the response is ${Show.display(m, n)}, not a whole number from 200 to 599")
    val hs = headersOf(m, r.fields(1))
    hs.foreach { (k, v) =>
      if !isHeaderName(k) then Diag.runtimeCode("R0014", s"invalid response header: invalid header name `${Diag.safe(k, keepTab = false)}`")
      if !isHeaderValue(v) then Diag.runtimeCode("R0014", s"invalid response header: invalid value for header `$k`")
    }
    Res(status, hs, m.force(r.fields(2)).asInstanceOf[BytesV].b)

  def sendAction(rt: Runtime): Action = new Action(sendKey, false, (m, a) => {
    val req = request(m, m.force(a(0)))
    rt.fromAsync(Platform.httpSend(req.method, req.url, req.headers, req.body)) {
      case Right((st, hs, b)) => rt.ok(responseValue(rt, Res(st, hs, b)))
      case Left(msg) => rt.errV(rt.error("NetworkError", new Text(msg)))
    }
  })
