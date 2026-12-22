//! The tree that the checker reads: the program after desugaring (`front/Core.scala` and the items of
//! `front/Desugar.scala` in the Scala version). `read.rs` reads it from a file.
//!
//! Types are written as expressions: `Num` is a `Var`, `List a` is an `App`, a function type is `App(->, [a, b])`,
//! an effect row is `App(#row, effects and tail)` whose tail is `#closed` or a type variable. Names that desugaring
//! inserts are `#prelude.x` or `#root.A.x`. The parameters of a lambda are `%1 %2 ...`.

use super::core::Literal;
use super::types::Name;
use crate::nest::{self, Drops};
use std::rc::Rc;

pub use crate::diag::Pos;

pub type ExprRef = Rc<Expr>;

#[derive(Debug)]
pub struct Expr {
    pub kind: ExprKind,
    pub pos: Pos,
}

#[derive(Debug)]
pub enum ExprKind {
    Var(Name),
    Lit(Literal),
    App(ExprRef, Vec<ExprRef>),
    /// the types of the parameters (`_` if not written) and the body
    Lambda(Vec<ExprRef>, ExprRef),
    /// a lambda made by the expansion of `case`, with its number of parameters: `#s1 #s2 ...`
    CaseLambda(usize, ExprRef),
    /// a binding, visible in its own right side and in the body
    Bind(Name, ExprRef, ExprRef),
    /// `#record(` and `#copy(`; the flag marks `(field value)`
    Sugar(Name, Vec<(ExprRef, bool)>),
    Case(ExprRef, Vec<Arm>),
    Destructure(Pattern, ExprRef, ExprRef),
    /// bindings that see each other
    Block(Vec<LocalDef>, ExprRef),
    /// `name @Type`
    At(ExprRef, ExprRef),
    Handle(ExprRef, Vec<HandleArm>),
}

#[derive(Clone, Debug)]
pub struct LocalDef {
    pub name: Name,
    pub pos: Pos,
    pub annotation: Option<ExprRef>,
    pub value: ExprRef,
}

#[derive(Clone, Debug)]
pub struct Arm {
    /// the alternatives of `p | q -> body`
    pub patterns: Vec<Pattern>,
    pub guard: Option<ExprRef>,
    pub body: ExprRef,
    pub pos: Pos,
}

/// `pure` takes one parameter; an operation takes its arguments and `#resume`.
#[derive(Clone, Debug)]
pub struct HandleArm {
    pub op: Name,
    pub pos: Pos,
    pub function: ExprRef,
}

#[derive(Clone, Debug)]
pub struct Pattern {
    pub kind: PatternKind,
    pub pos: Pos,
}

#[derive(Clone, Debug)]
pub enum PatternKind {
    Wild,
    Var(Name),
    Lit(ExprRef),
    Ctor(Name, Vec<PatternArg>),
    List { front: Vec<Pattern>, rest: Option<(Name, Pos)>, back: Vec<Pattern> },
}

#[derive(Clone, Debug)]
pub enum PatternArg {
    Positional(Pattern),
    /// `field` or `(field pattern)`
    Field(Name, Pos, Option<Pattern>),
}

thread_local! {
    static DROPS: Drops<ExprKind> = const { Drops::new() };
}

impl Drop for Expr {
    fn drop(&mut self) {
        if !matches!(self.kind, ExprKind::Var(_) | ExprKind::Lit(_)) {
            let kind = std::mem::replace(&mut self.kind, ExprKind::Lit(Literal::Float(0)));
            DROPS.with(|drops| drops.add(kind));
        }
    }
}

impl Expr {
    pub fn new(kind: ExprKind, pos: Pos) -> ExprRef {
        Rc::new(Expr { kind, pos })
    }

    pub fn var(name: impl Into<Name>, pos: Pos) -> ExprRef {
        Expr::new(ExprKind::Var(name.into()), pos)
    }

    pub fn app(f: ExprRef, args: Vec<ExprRef>, pos: Pos) -> ExprRef {
        Expr::new(ExprKind::App(f, args), pos)
    }

    pub fn bind(name: Name, value: ExprRef, body: ExprRef, pos: Pos) -> ExprRef {
        Expr::new(ExprKind::Bind(name, value, body), pos)
    }

    pub fn as_var(&self) -> Option<&Name> {
        match &self.kind {
            ExprKind::Var(n) => Some(n),
            _ => None,
        }
    }

    /// The arguments of an application of the name `f`.
    pub fn args_of(&self, f: &str) -> Option<&[ExprRef]> {
        match &self.kind {
            ExprKind::App(g, args) if g.as_var().is_some_and(|n| &**n == f) => Some(args),
            _ => None,
        }
    }

    pub fn is_lambda(&self) -> bool {
        matches!(self.kind, ExprKind::Lambda(..))
    }
}

impl Pattern {
    /// Adds the names that the pattern binds.
    pub fn add_names(&self, names: &mut Vec<Name>) {
        let Some(_level) = nest::enter() else { return };
        match &self.kind {
            PatternKind::Wild | PatternKind::Lit(_) => (),
            PatternKind::Var(n) => names.push(n.clone()),
            PatternKind::Ctor(_, args) => {
                for a in args {
                    match a {
                        PatternArg::Positional(p) | PatternArg::Field(_, _, Some(p)) => p.add_names(names),
                        PatternArg::Field(f, _, None) => names.push(f.clone()),
                    }
                }
            }
            PatternKind::List { front, rest, back } => {
                front.iter().for_each(|p| p.add_names(names));
                names.extend(rest.iter().map(|(n, _)| n.clone()));
                back.iter().for_each(|p| p.add_names(names));
            }
        }
    }
}

/// `where a has inspect display`
#[derive(Clone, Debug)]
pub struct Where {
    pub var: Name,
    pub names: Vec<(Name, Pos)>,
}

#[derive(Debug)]
pub struct Item {
    pub name: Name,
    pub pos: Pos,
    pub kind: ItemKind,
}

#[derive(Debug)]
pub enum ItemKind {
    /// `Sum (Fields ...) ...` or an alias, in a lambda if it has parameters
    Type(ExprRef),
    Annotation { ty: ExprRef, needs: Vec<Where> },
    /// `generated`: made from a type definition
    Def { value: ExprRef, generated: bool },
    /// an annotation with holes: a name with an implementation for each type
    Declaration(ExprRef),
    /// `conditional`: made by `derive <`, and kept only if every field can be compared
    Implementation { ty: ExprRef, value: ExprRef, derived: bool, conditional: bool },
    Namespace(Namespace),
    /// `deprecated name "description"`: uses outside its namespace give a warning
    Deprecated(Name),
    /// an effect, with its number of parameters
    Effect(usize),
}

#[derive(Debug)]
pub struct Namespace {
    pub name: Name,
    pub path: Vec<Name>,
    pub pos: Pos,
    pub items: Vec<Item>,
}

/// A type defined with `type`.
#[derive(Debug)]
pub struct SumType {
    pub name: Name,
    /// its namespace; None in the prelude
    pub path: Option<Vec<Name>>,
    pub params: usize,
    pub ctors: Vec<Ctor>,
}

#[derive(Debug)]
pub struct Ctor {
    /// with the namespace
    pub name: Name,
    pub arity: usize,
    pub fields: Option<Vec<Name>>,
    /// which fields are evaluated when the value is made
    pub strict: Vec<bool>,
}

/// The type of a built-in.
#[derive(Debug)]
pub struct Builtin {
    pub name: Name,
    pub ty: ExprRef,
    /// an operation of `Io` that a handler can handle
    pub is_io: bool,
}

/// A function of a wasm module, declared with `extern`.
#[derive(Clone, Debug)]
pub struct Extern {
    pub ty: ExprRef,
    /// the path of the module as it is written
    pub module: Name,
    /// its name in the module
    pub function: Name,
    /// the full name of the definition
    pub name: Name,
    pub pos: Pos,
}

/// A program (or the prelude) after desugaring.
#[derive(Debug)]
pub struct Tree {
    /// the names of the sources, in the order of `Pos::source` after those of the prelude
    pub sources: Vec<Name>,
    pub sums: Vec<Rc<SumType>>,
    /// the operations of effects, by full name
    pub operations: Vec<Name>,
    /// `Type.field` for the fields that not all constructors share
    pub uncommon_fields: Vec<Name>,
    pub builtins: Vec<Builtin>,
    /// by the number k of the name `#extern:k`
    pub externs: Vec<Extern>,
    /// the prelude
    pub items: Vec<Item>,
    /// a program
    pub namespaces: Vec<Namespace>,
    pub entry: Option<(Name, Pos)>,
    pub needs_entry: bool,
    /// the folder of the program, where the paths of modules start
    pub base: Name,
}
