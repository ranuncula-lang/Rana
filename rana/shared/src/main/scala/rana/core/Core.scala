package rana.core

import rana.Pos
import rana.eval.Value

/** The resolved core: every name is a local (unique id), a global (key) or a built-in. This is what the IR compiler
  * reads. (rana.check.Checker makes it from the desugared items.) */
enum Core:
  case Local(id: Int, pos: Pos)
  case Global(key: String, pos: Pos)
  case Prim(name: String, pos: Pos)                // built-in (#Num.add)
  case Lit(v: Value)                               // Num, Float or Text
  case Con(ctor: CtorInfo, pos: Pos)               // a constructor as a value (function or constant)
  case Lam(params: List[Int], body: Core)
  case App(f: Core, args: List[Core], pos: Pos)
  case Let(binds: List[(Int, Core)], body: Core)   // bindings that see each other
  case Case(scrut: Core, arms: List[CArm], pos: Pos)
  /** a handler: arms by operation key; `wrap` marks an arm whose value is not a computation (wrapped in pure) */
  case Handle(comp: Core, ops: List[(String, Core, Boolean)], pure: Option[(Core, Boolean)], pos: Pos)
  /** a sum type value applied to its arms (case analysis): arm i takes the fields of constructor i */
  case Match(scrut: Core, arms: List[Core], pos: Pos)
  /** filled in by the checker once the implementation is chosen */
  case Hole(h: HoleRef)
  /** an operation of an effect: a function of `arity` arguments building it */
  case Perform(key: String, arity: Int)

/** the target of a hole: set by instance selection */
final class HoleRef:
  var target: Core = null

final case class CArm(pat: CPat, guard: Option[Core], body: Core)

enum CPat:
  case Var(id: Int)
  case Wild
  case Lit(v: Value)
  case Con(ctor: CtorInfo, args: List[CPat])
  /** apply fn to the value and match the result */
  case View(fn: Core, pat: CPat)

/** A constructor: its display name (the full name from the root; the short name in the prelude), its type, its
  * position among the type's constructors (the tag), its number of fields, the field names, and its strict fields. */
final case class CtorInfo(name: String, typeName: String, tag: Int, arity: Int,
                          fields: Option[List[String]] = None, strict: List[Boolean] = Nil):
  /** filled in by the IR compiler: the constant value of a constructor without fields, shared */
  @volatile var constant: AnyRef = null
  val anyStrict: Boolean = strict.contains(true)

/** What a global key stands for. */
enum GlobalDef:
  case Value(body: Core, pos: Pos)
  case Ctor(info: CtorInfo)
  case EffOp(key: String, arity: Int)

/** A whole program: definitions (prelude first), the entry, and the prelude constructors by short name. */
final case class Program(defs: Vector[(String, GlobalDef)], entry: Option[(String, Pos)], preludeCtors: Map[String, CtorInfo],
                         inspect: Option[String] = None, externs: Map[String, ExternSpec] = Map(),
                         preOptimized: Map[String, Core] = Map(),
                         /** the entry is the handler of a server, `Request -> Eff {..} Response` (A72-6) */
                         server: Boolean = false)
