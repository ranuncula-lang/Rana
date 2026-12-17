package rana.core

import rana.syntax.{Pos, TypeExpr}

/** The core language: names are resolved, `do`, string embedding, list literals and ranges are gone.
  * Local variables have unique ids. This is the input of the (future) type checker and of the IR compiler. */
enum Core:
  case Local(id: Int, pos: Pos)
  case Global(name: String, pos: Pos)              // fully qualified (Main.main, List.take, +)
  case Prim(name: String, pos: Pos)                // built-in (#Num.add)
  case NumLit(text: String, pos: Pos)
  case TextLit(text: String)
  case Con(ctor: CtorInfo, pos: Pos)               // a constructor as a value (function or constant)
  case Lam(params: List[Int], body: Core)
  case App(f: Core, args: List[Core], pos: Pos)
  case Let(binds: List[(Int, Core)], body: Core)   // bindings that see each other
  case Case(scrut: Core, arms: List[CArm], pos: Pos)
  case Handle(comp: Core, ops: List[(String, Core)], pure: Option[Core], pos: Pos)

final case class CArm(pat: CPat, guard: Option[Core], body: Core)

enum CPat:
  case Var(id: Int)
  case Wild
  case NumLit(text: String)
  case TextLit(text: String)
  case Con(ctor: CtorInfo, args: List[CPat])

/** A constructor: its type, its position among the type's constructors (the tag) and its number of fields. */
final case class CtorInfo(name: String, typeName: String, tag: Int, arity: Int):
  /** filled in by the IR compiler: the constant value of a constructor without fields, shared */
  @volatile var constant: AnyRef = null

/** What a fully qualified name stands for. */
enum GlobalDef:
  case Value(body: Core, annot: Option[TypeExpr], pos: Pos)
  case Ctor(info: CtorInfo)
  case EffOp(key: String, arity: Int, ty: TypeExpr)

/** A whole program after desugaring: definitions in source order (prelude first). */
final case class Program(defs: Vector[(String, GlobalDef)], entry: Option[(String, Pos)], annots: Map[String, TypeExpr])
