package rana.ir

import rana.core.CtorInfo
import rana.eval.{Thunk, Value}

/** Intermediate code run by rana.eval.Machine.
  * Variables are "which frame outward, which slot" (Ref). A frame is the parameters of a lambda, a group of
  * bindings, or the fields of a matched constructor. Globals point at their thunk directly. */
abstract class Code

final class Lit(val v: Value) extends Code:
  val th: Thunk = Thunk.done(v)
final class Ref(val depth: Int, val idx: Int) extends Code
final class Glob(val name: String, val th: Thunk) extends Code
final class Lam(val arity: Int, val body: Code) extends Code
/** bindings that see each other: a new frame holds them */
final class Let(val rhss: Array[Code], val body: Code) extends Code
final class App(val f: Code, val args: Array[Code]) extends Code
/** a constructor applied to all its fields (fields stay lazy) */
final class MkCon(val info: CtorInfo, val args: Array[Code]) extends Code
/** Evaluate scrut; if it was built by the constructor with this tag, evaluate onMatch in a new frame holding its
  * fields (no new frame when nfields = 0), otherwise onFail. */
final class Switch(val scrut: Code, val tag: Int, val nfields: Int, val onMatch: Code, val onFail: Code) extends Code
/** Evaluate scrut; if it equals the literal (Num or Text), onMatch, otherwise onFail. */
final class IfLit(val scrut: Code, val lit: Value, val onMatch: Code, val onFail: Code) extends Code
/** no arm of a case matched */
final class NoMatch(val where: String) extends Code
/** `handle comp | ops`: builds the Eff value (does not run it) */
final class MkHandle(val comp: Code, val keys: Array[String], val fns: Array[Code], val wraps: Array[Boolean],
                     val pure: Code, val pureWrap: Boolean) extends Code
/** A sum type value applied to its arms: on a value built by constructor k, arm k applied to its fields; on any
  * other value (a function in the Scott form), the value applied to the arms. */
final class Select(val scrut: Code, val arms: Array[Code]) extends Code

/** the code of a global, compiled when it is first evaluated (most of the prelude is never used by a program) */
final class Deferred(make: () => Code) extends Code:
  private var code: Code = null
  def get: Code =
    if code == null then code = make()
    code

object Code:
  /** text of code, for debugging (RANA_DUMP_IR) */
  def show(c: Code): String = c match
    case l: Lit => s"<${l.v.getClass.getSimpleName}>"
    case r: Ref => s"r${r.depth}.${r.idx}"
    case g: Glob => g.name
    case l: Lam => s"(\\${l.arity}. ${show(l.body)})"
    case l: Let => s"(let [${l.rhss.map(show).mkString("; ")}] in ${show(l.body)})"
    case a: App => (a.f +: a.args).map(show).mkString("(", " ", ")")
    case m: MkCon => (m.info.name +: m.args.map(show)).mkString("(", " ", ")")
    case s: Switch => s"(switch ${show(s.scrut)} #${s.tag}/${s.nfields} => ${show(s.onMatch)} | ${show(s.onFail)})"
    case s: IfLit => s"(iflit ${show(s.scrut)} => ${show(s.onMatch)} | ${show(s.onFail)})"
    case n: NoMatch => "<no match>"
    case h: MkHandle => s"(handle ${show(h.comp)} ${h.keys.mkString(" ")})"
    case d: Deferred => show(d.get)
    case s: Select => s"(select ${show(s.scrut)} ${s.arms.map(show).mkString(" | ")})"
