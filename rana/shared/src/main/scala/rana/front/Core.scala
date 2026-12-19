package rana.front

import rana.Pos
import rana.syntax.NumV

/** The core syntax that the checker reads (a port of Rana's core.ml). Desugar lowers the surface syntax into it.
  *
  * Type expressions are core expressions too: Var "Num", App(Var "List", [a]), App(Var "->", [a, b]), type variables
  * Var "a", holes Var "_a". A type annotation is App(Var "#ann", [type]). An effect row is App(Var "#row", effs :+ tail)
  * where the tail is Var "#closed" or a type variable. Names inserted by expansion are `#prelude.X` or `#root.A.B.x`;
  * lambda parameters are `%1 %2 ...`. */
enum E:
  case Var(n: String, pos: Pos)
  case Num(v: NumV, pos: Pos)
  case Str(s: String, pos: Pos)
  case App(f: E, args: List[E], pos: Pos)
  case Lam(types: List[E], body: E, pos: Pos)                       // parameters are %1 %2 ...
  case SLam(n: Int, body: E, pos: Pos)                              // a \ inserted by expansion; arguments are #s1 #s2 ...
  case Bind(n: String, rhs: E, body: E, pos: Pos)                   // visible in its own right side and in the body
  case Sugar(kind: String, args: List[(E, Boolean)], pos: Pos)      // "record" and "copy"
  case Case(scrut: E, arms: List[FArm], pos: Pos)
  case Destr(p: FPat, rhs: E, body: E, pos: Pos)
  case LetRec(defs: List[(String, Pos, Option[E], E)], body: E, pos: Pos)
  case At(e: E, ty: E, pos: Pos)                                    // name @Type
  case Handle(comp: E, arms: List[FHArm], pos: Pos)
  def pos: Pos

/** hop = "pure": a lambda of one parameter; otherwise a lambda of the operation's arguments and `#resume` */
final case class FHArm(op: String, opPos: Pos, fn: E)

enum FPat:
  case PWild(at: Pos)
  case PVar(n: String, at: Pos)
  case PLit(e: E)
  case PCon(c: String, at: Pos, args: List[FPArg])
  case PList(front: List[FPat], rest: Option[(String, Pos)], back: List[FPat], at: Pos)
  def pos: Pos = this match
    case PWild(p) => p
    case PVar(_, p) => p
    case PLit(e) => e.pos
    case PCon(_, p, _) => p
    case PList(_, _, _, p) => p

enum FPArg:
  case APat(p: FPat)
  case AField(f: String, pos: Pos, p: Option[FPat])

final case class FArm(pats: List[FPat], guard: Option[E], body: E, pos: Pos)

object E:
  def ann(t: E): E = App(Var("#ann", t.pos), List(t), t.pos)
  def isAnn(e: E): Boolean = e match
    case App(Var("#ann", _), List(_), _) => true
    case _ => false

  def patVarNames(p: FPat): List[String] = p match
    case FPat.PVar(n, _) => List(n)
    case FPat.PCon(_, _, args) => args.flatMap {
      case FPArg.APat(q) => patVarNames(q)
      case FPArg.AField(f, _, None) => List(f)
      case FPArg.AField(_, _, Some(q)) => patVarNames(q)
    }
    case FPat.PList(f, r, b, _) => f.flatMap(patVarNames) ++ r.map(_._1).toList ++ b.flatMap(patVarNames)
    case _ => Nil
