package rana.syntax

/** Surface syntax, as written. Desugaring into the core language happens in rana.core.Desugar. */

enum Expr:
  case Var(name: String, pos: Pos)                       // lower-case or symbol name
  case QVar(path: List[String], name: String, pos: Pos)   // qualified value name (List.take)
  case Con(path: List[String], name: String, pos: Pos)    // constructor (Some, List.Cons)
  case PrimRef(name: String, pos: Pos)                    // #name (prelude only)
  case NumLit(text: String, pos: Pos)
  case StrLit(parts: List[Either[String, Expr]], pos: Pos)
  case App(f: Expr, args: List[Expr], pos: Pos)
  case Lam(params: List[Pat], body: Expr, pos: Pos)
  case Case(scrut: Expr, arms: List[Arm], pos: Pos)
  case Block(binds: List[Decl], result: Expr, pos: Pos)
  case Do(lines: List[DoLine], pos: Pos)
  case Handle(comp: Expr, arms: List[HandlerArm], pure: Option[(Pat, Expr)], pos: Pos)
  case ListLit(items: List[Expr], pos: Pos)
  case Range(from: Expr, to: Expr, inclusive: Boolean, pos: Pos)

  def pos: Pos

enum Pat:
  case PVar(name: String, pos: Pos)
  case PWild(pos: Pos)
  case PNum(text: String, pos: Pos)
  case PStr(text: String, pos: Pos)
  case PCon(path: List[String], name: String, args: List[Pat], pos: Pos)
  case PList(items: List[Pat], rest: Option[Pat], pos: Pos)  // [a b ..rest]

  def pos: Pos

final case class Arm(alts: List[Pat], guard: Option[Expr], body: Expr)
final case class HandlerArm(effPath: List[String], op: String, args: List[Pat], body: Expr, pos: Pos)

enum DoLine:
  case Bind(pat: Pat, rhs: Expr, pos: Pos)    // x <- e,
  case Let(name: String, rhs: Expr, pos: Pos) // x: e,
  case Exec(e: Expr, pos: Pos)                // e,

/** Types as written. Kept in the tree so that a type checker can be added as its own stage. */
enum TypeExpr:
  case TName(path: List[String], name: String, pos: Pos)
  case TVar(name: String, pos: Pos)           // a, b
  case THole(name: String, pos: Pos)          // _a
  case TApp(f: TypeExpr, args: List[TypeExpr])
  case TArrow(from: TypeExpr, to: TypeExpr)
  case TRow(items: List[TypeExpr], rest: Option[String], pos: Pos) // {Io (Fail e) ..r}
  case THas(names: List[String], pos: Pos)
  case TStrict(t: TypeExpr)

  /** number of arrows at the top (the arity of an effect operation) */
  def arity: Int = this match
    case TArrow(_, to) => 1 + to.arity
    case _ => 0

final case class Ctor(name: String, fields: List[(Option[String], TypeExpr)], pos: Pos)

enum Decl:
  case Value(name: String, rhs: Expr, pos: Pos)
  case Destructure(pat: Pat, rhs: Expr, pos: Pos)
  case Annot(name: String, ty: TypeExpr, pos: Pos)
  case TypeDef(name: String, params: List[String], ctors: List[Ctor], pos: Pos)
  case EffectDef(name: String, params: List[String], ops: List[(String, TypeExpr, Pos)], pos: Pos)
  case Namespace(name: String, body: List[Decl], pos: Pos)
  case Project(entries: List[(String, List[Token])], pos: Pos)

  def pos: Pos
