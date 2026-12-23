//! The surface syntax as it is written. Patterns are those of the tree that the checker reads (`check/tree.rs`).

use crate::check::core::Literal;
use crate::check::tree::Pattern;
use crate::check::types::Name;
use crate::diag::Pos;

/// A name and its place.
#[derive(Clone, Debug)]
pub struct Ident {
    pub name: Name,
    pub pos: Pos,
}

#[derive(Clone, Debug)]
pub enum Type {
    /// a name that starts with an upper-case letter, possibly a full name
    Name(Ident),
    /// a type variable, or a hole `_a`
    Var(Ident),
    App(Box<Type>, Vec<Type>, Pos),
    Arrow(Box<Type>, Box<Type>, Pos),
    /// `{(E1 a) E2 ..r}`
    Row { effects: Vec<Type>, tail: Option<Ident>, pos: Pos },
    /// `(has name...)`
    Has(Vec<Ident>, Pos),
}

impl Type {
    pub fn pos(&self) -> Pos {
        match self {
            Type::Name(n) | Type::Var(n) => n.pos,
            Type::App(_, _, pos) | Type::Arrow(_, _, pos) | Type::Row { pos, .. } | Type::Has(_, pos) => *pos,
        }
    }
}

#[derive(Debug)]
pub struct Expr {
    pub kind: ExprKind,
    pub pos: Pos,
}

#[derive(Debug)]
pub enum ExprKind {
    Var(Name),
    Lit(Literal),
    Interpolation(Vec<Piece>),
    App(Box<Expr>, Vec<Expr>),
    Lambda(Vec<Param>, Box<Expr>),
    /// `{ }`: bindings and the last expression
    Block(Vec<Item>, Box<Expr>),
    Case(Box<Expr>, Vec<Arm>),
    Do(Vec<Stmt>),
    List(Vec<Expr>),
    /// `%{ }`: keys and values alternately
    Map(Vec<Expr>),
    Record { ctor: Ident, fields: Vec<FieldValue> },
    Copy { ctor: Ident, value: Box<Expr>, fields: Vec<FieldValue> },
    Regex(Ident),
    /// `name @Type`
    At(Box<Expr>, Type),
    Extern { module: Name, function: Name },
    Paren(Box<Expr>),
    Range { from: Box<Expr>, to: Box<Expr>, inclusive: bool },
    Handle(Box<Expr>, Vec<HandleArm>),
    Resume(Box<Expr>),
}

/// A part of a string with `\( )`.
#[derive(Debug)]
pub enum Piece {
    Text(Name),
    /// the place is that of `\(`
    Code(Expr, Pos),
}

/// `(field value)`
#[derive(Debug)]
pub struct FieldValue {
    pub field: Ident,
    pub value: Expr,
}

#[derive(Debug)]
pub enum Param {
    Name(Ident),
    Wild(Pos),
    Typed(Ident, Type),
    Pattern(Pattern),
}

#[derive(Debug)]
pub struct Arm {
    pub patterns: Vec<Pattern>,
    pub guard: Option<Expr>,
    pub body: Expr,
    pub pos: Pos,
}

/// `| Effect.op patterns -> body` or `| pure x -> body`
#[derive(Debug)]
pub struct HandleArm {
    pub op: Ident,
    pub patterns: Vec<Pattern>,
    pub body: Expr,
    pub pos: Pos,
}

/// An item of `do { }`.
#[derive(Debug)]
pub enum Stmt {
    /// `x <- e`
    Bind(Ident, Expr),
    /// `x: e`
    Let(Ident, Expr),
    /// `x: Type`
    Annotation(Ident, Type),
    /// `(pattern): e`
    Destructure(Pattern, Expr, Pos),
    Expr(Expr),
}

/// `deprecated "description"`
pub type Deprecation = Option<Ident>;

/// `var has names`
#[derive(Debug)]
pub struct Constraint {
    pub var: Ident,
    pub names: Vec<Ident>,
}

#[derive(Debug)]
pub enum Item {
    Value { name: Ident, value: Expr, deprecated: Deprecation },
    Annotation { name: Ident, ty: Type, constraints: Vec<Constraint>, deprecated: Deprecation },
    /// `name @Type: value`
    Implementation { name: Ident, ty: Type, value: Expr },
    Destructure { pattern: Pattern, value: Expr, pos: Pos },
    Type(TypeDef),
    Alias { name: Ident, params: Vec<Ident>, ty: Type, deprecated: Deprecation },
    Effect(EffectDef),
    Namespace(Namespace),
    /// `Name: Full.Name`
    NamespaceAlias { name: Ident, target: Ident },
    Project(Vec<ProjectEntry>, Pos),
    Expr(Expr),
}

impl Item {
    pub fn pos(&self) -> Pos {
        match self {
            Item::Value { name, .. }
            | Item::Annotation { name, .. }
            | Item::Implementation { name, .. }
            | Item::Alias { name, .. }
            | Item::NamespaceAlias { name, .. } => name.pos,
            Item::Destructure { pos, .. } | Item::Project(_, pos) => *pos,
            Item::Type(d) => d.name.pos,
            Item::Effect(d) => d.name.pos,
            Item::Namespace(n) => n.name.pos,
            Item::Expr(e) => e.pos,
        }
    }
}

#[derive(Debug)]
pub struct Namespace {
    pub name: Ident,
    pub items: Vec<Item>,
}

#[derive(Debug)]
pub struct TypeDef {
    pub name: Ident,
    pub params: Vec<Ident>,
    pub ctors: Vec<Ctor>,
    pub derive: Vec<Ident>,
    pub deprecated: Deprecation,
}

#[derive(Debug)]
pub struct Ctor {
    pub name: Ident,
    pub fields: Vec<Field>,
}

#[derive(Debug)]
pub struct Field {
    pub name: Option<Ident>,
    pub ty: Type,
    /// written with `!`: evaluated when the value is made
    pub strict: bool,
}

#[derive(Debug)]
pub struct EffectDef {
    pub name: Ident,
    pub params: Vec<Ident>,
    pub ops: Vec<(Ident, Type)>,
}

/// An item of `project { }`: its value as it is written, or the strings of a list.
#[derive(Debug)]
pub struct ProjectEntry {
    pub key: Ident,
    pub value: Ident,
    pub list: Option<Vec<Ident>>,
}
