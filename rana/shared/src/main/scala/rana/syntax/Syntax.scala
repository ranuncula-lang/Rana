package rana.syntax

import rana.Pos
import rana.eval.Num

/** Surface syntax of Ranuncula 0.16 (as written). Rana lowers it into the core syntax in rana.front.Desugar. */
enum NumV:
  case NNum(q: Num)
  case NFloat(f: Double)

enum Ty:
  case TName(n: String, pos: Pos)                                  // uppercase name, possibly a full name
  case TVar(n: String, pos: Pos)                                   // lowercase type variable, or a hole _a
  case TApp(head: Ty, args: List[Ty], pos: Pos)
  case TArrow(a: Ty, b: Ty, pos: Pos)
  case TRow(effs: List[Ty], tail: Option[(String, Pos)], pos: Pos) // {(E1 a) E2 ..r}
  case THas(names: List[(String, Pos)], pos: Pos)                  // (has name...)
  def pos: Pos

enum Pat:
  case PWild(pos: Pos)
  case PVar(n: String, pos: Pos)
  case PNum(v: NumV, pos: Pos)
  case PStr(s: String, pos: Pos)
  case PCon(c: String, pos: Pos, args: List[PArg])
  case PList(front: List[Pat], rest: Option[(String, Pos)], back: List[Pat], pos: Pos)
  def pos: Pos

enum PArg:
  case APat(p: Pat)
  case AField(f: String, pos: Pos, p: Option[Pat])

enum Expr:
  case EVar(n: String, pos: Pos)
  case ENum(v: NumV, pos: Pos)
  case EStr(s: String, pos: Pos)
  case EInterp(parts: List[IPart], pos: Pos)
  case EApp(f: Expr, args: List[Expr], pos: Pos)
  case ELam(params: List[Param], body: Expr, pos: Pos)
  case EBlock(items: List[Item], last: Expr, pos: Pos)
  case ECase(scrut: Expr, arms: List[Arm], pos: Pos)
  case EDo(stmts: List[Stmt], pos: Pos)
  case EList(items: List[Expr], pos: Pos)
  case EMap(items: List[Expr], pos: Pos)
  case ERecord(c: String, cpos: Pos, fields: List[(String, Pos, Expr)], pos: Pos)
  case ECopy(c: String, cpos: Pos, v: Expr, fields: List[(String, Pos, Expr)], pos: Pos)
  case ERe(s: String, spos: Pos, pos: Pos)
  case EAt(e: Expr, ty: Ty, pos: Pos)
  case EExtern(file: String, fn: String, pos: Pos)
  case EParen(e: Expr, pos: Pos)
  case ERange(a: Expr, b: Expr, incl: Boolean, pos: Pos)
  case EHandle(comp: Expr, arms: List[HArm], pos: Pos)
  case EResume(v: Expr, pos: Pos)
  def pos: Pos

enum IPart:
  case IText(s: String)
  case ICode(e: Expr, pos: Pos)

enum Param:
  case QName(n: String, pos: Pos)
  case QWild(pos: Pos)
  case QTyped(n: String, pos: Pos, ty: Ty)
  case QPat(p: Pat)

final case class Arm(pats: List[Pat], guard: Option[Expr], body: Expr, pos: Pos)
/** `| Eff.op pats -> body`; op = "pure" for `| pure x -> body` */
final case class HArm(op: String, opPos: Pos, pats: List[Pat], body: Expr, pos: Pos)

enum Stmt:
  case SBind(n: String, pos: Pos, e: Expr)  // x <- e
  case SLet(n: String, pos: Pos, e: Expr)   // x: e
  case SAnn(n: String, pos: Pos, ty: Ty)    // x: Type
  case SDestr(p: Pat, e: Expr, pos: Pos)
  case SExpr(e: Expr)

type Deprec = Option[(String, Pos)]

final case class Where(v: String, pos: Pos, names: List[(String, Pos)])

/** a `project { }` entry: key, value text, and for a list value its strings */
final case class ProjEntry(key: String, kpos: Pos, value: String, vpos: Pos, list: Option[List[(String, Pos)]])

enum Item:
  case IValue(n: String, at: Pos, e: Expr, dep: Deprec)
  case IAnn(n: String, at: Pos, ty: Ty, where: List[Where], dep: Deprec)
  case IImpl(n: String, at: Pos, ty: Ty, e: Expr)
  case IDestr(p: Pat, e: Expr, at: Pos)
  case IType(d: TDef)
  case IAlias(n: String, at: Pos, params: List[(String, Pos)], ty: Ty, dep: Deprec)
  case INs(n: String, at: Pos, items: List[Item])
  case INsAlias(n: String, at: Pos, target: String, tat: Pos)
  case IProject(entries: List[ProjEntry], at: Pos)
  case IExpr(e: Expr)
  case IEffect(d: EDef)

  def pos: Pos = this match
    case IValue(_, p, _, _) => p
    case IAnn(_, p, _, _, _) => p
    case IImpl(_, p, _, _) => p
    case IDestr(_, _, p) => p
    case IType(d) => d.pos
    case IAlias(_, p, _, _, _) => p
    case INs(_, p, _) => p
    case INsAlias(_, p, _, _) => p
    case IProject(_, p) => p
    case IExpr(e) => e.pos
    case IEffect(d) => d.pos

final case class TDef(name: String, pos: Pos, params: List[(String, Pos)], ctors: List[Ctor], derive: List[(String, Pos)], dep: Deprec)
final case class EDef(name: String, pos: Pos, params: List[(String, Pos)], ops: List[(String, Pos, Ty)])
final case class Ctor(name: String, pos: Pos, fields: List[Field], strict: List[Boolean])

enum Field:
  case FPos(ty: Ty)
  case FNamed(n: String, pos: Pos, ty: Ty)

object Syntax:
  def lastSegment(n: String): String = n.lastIndexOf('.') match
    case -1 => n
    case k => n.substring(k + 1)

  def isUpperName(n: String): Boolean =
    val l = lastSegment(n)
    l.nonEmpty && ((l(0) >= 'A' && l(0) <= 'Z') || (l.length > 1 && l(0) == '_' && l(1) >= 'A' && l(1) <= 'Z'))

  /** lowercase names start with a-z, `_` (not followed by an uppercase letter) or a non-ASCII character */
  def isLowerStart(n: String): Boolean =
    n.nonEmpty && ((n(0) >= 'a' && n(0) <= 'z') || n(0) >= 0x80 || (n(0) == '_' && !(n.length > 1 && n(1) >= 'A' && n(1) <= 'Z')))

  /** type names of the language core, the built-ins and the prelude (classification rule 4) */
  val builtinTypes: List[String] =
    List("Num", "Float", "Text", "Bytes", "Array", "Io", "Regex", "Seed", "Map", "Set", "Type", "Bool", "Maybe", "Result", "List", "Order",
      "Unit", "Error", "Run", "Pair", "Test", "Eff", "Request", "Response", "Http", "Json", "Url")

  def patVars(p: Pat): List[(String, Pos)] = p match
    case Pat.PVar(n, pos) => List((n, pos))
    case Pat.PCon(_, _, args) => args.flatMap {
      case PArg.APat(q) => patVars(q)
      case PArg.AField(f, fp, None) => List((f, fp))
      case PArg.AField(_, _, Some(q)) => patVars(q)
    }
    case Pat.PList(f, r, b, _) => f.flatMap(patVars) ++ r.filter(_._1 != "_").toList ++ b.flatMap(patVars)
    case _ => Nil
