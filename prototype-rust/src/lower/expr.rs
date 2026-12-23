//! Expressions and patterns.

use super::{first_in_scala_order, has_hole, lambda, param, pattern_vars, prelude, text, Aliases, Lowered, Lowering};
use crate::check::core::Literal;
use crate::check::tree::{self, Expr, ExprKind, ExprRef, LocalDef, Pattern, PatternArg, PatternKind};
use crate::check::types::Name;
use crate::diag::Pos;
use crate::nest;
use crate::{num, regex};
use crate::syntax::ast::{self, Ident, Item, Param, Piece, Stmt, Type};
use crate::syntax::fail;
use std::collections::{HashMap, HashSet};

/// The elements of a long list literal are joined from parts of this length, so that the tree is not deep.
const LIST_PART: usize = 64;

/// `#prelude.Cons` of each element.
fn conses(items: &[ExprRef], pos: Pos) -> ExprRef {
    let cons = |rest, x: &ExprRef| Expr::app(prelude("Cons", x.pos), vec![x.clone(), rest], x.pos);
    items.iter().rev().fold(prelude("Nil", pos), cons)
}

fn list(items: Vec<ExprRef>, pos: Pos) -> ExprRef {
    if items.len() <= LIST_PART {
        return conses(&items, pos);
    }
    let mut parts: Vec<ExprRef> = items.chunks(LIST_PART).map(|part| conses(part, part[0].pos)).collect();
    while parts.len() > 1 {
        let join = |parts: &[ExprRef]| {
            let pos = parts[0].pos;
            Expr::app(prelude("#List.concat", pos), vec![conses(parts, pos)], pos)
        };
        parts = parts.chunks(LIST_PART).map(join).collect();
    }
    parts.remove(0)
}

/// What decides whether two keys of `%{ }` are the same, and the key as an error shows it.
fn literal_key(e: &ast::Expr) -> Option<(String, String)> {
    let ast::ExprKind::Lit(literal) = &e.kind else { return None };
    match literal {
        Literal::Num(n) => Some((format!("i{n}"), num::Q::exact(n)?.show())),
        Literal::Float(bits) => {
            let x = f64::from_bits(*bits);
            Some((format!("f{bits}"), num::float_plain(x)))
        }
        Literal::Text(s) => Some((format!("s{s}"), format!("\"{s}\""))),
    }
}

/// How often an arm surely runs `resume`: the branches of `case` count as their maximum, and lambdas and inner arms
/// do not count.
fn count_resume(e: &ast::Expr) -> usize {
    use ast::ExprKind::*;
    let Some(_level) = nest::enter() else { return 0 };
    let sum = |es: &[ast::Expr]| es.iter().map(count_resume).sum::<usize>();
    let in_fields = |fs: &[ast::FieldValue]| fs.iter().map(|f| count_resume(&f.value)).sum::<usize>();
    let in_item = |item: &Item| match item {
        Item::Value { value, .. } | Item::Destructure { value, .. } => count_resume(value),
        Item::Expr(e) => count_resume(e),
        _ => 0,
    };
    let in_stmt = |s: &Stmt| match s {
        Stmt::Bind(_, e) | Stmt::Let(_, e) | Stmt::Destructure(_, e, _) | Stmt::Expr(e) => count_resume(e),
        Stmt::Annotation(..) => 0,
    };
    let in_arm = |a: &ast::Arm| a.guard.as_ref().map_or(0, count_resume) + count_resume(&a.body);
    match &e.kind {
        Resume(v) => 1 + count_resume(v),
        Case(value, arms) => count_resume(value) + arms.iter().map(in_arm).max().unwrap_or(0),
        Handle(e, _) | Paren(e) | At(e, _) => count_resume(e),
        App(f, args) => count_resume(f) + sum(args),
        Block(items, last) => items.iter().map(in_item).sum::<usize>() + count_resume(last),
        Do(stmts) => stmts.iter().map(in_stmt).sum(),
        List(es) | Map(es) => sum(es),
        Record { fields, .. } => in_fields(fields),
        Copy { value, fields, .. } => count_resume(value) + in_fields(fields),
        Interpolation(pieces) => {
            pieces.iter().map(|p| if let Piece::Code(e, _) = p { count_resume(e) } else { 0 }).sum()
        }
        Range { from, to, .. } => count_resume(from) + count_resume(to),
        Var(_) | Lit(_) | Lambda(..) | Regex(_) | Extern { .. } => 0,
    }
}

impl Lowering {
    pub(super) fn pattern(&mut self, aliases: &Aliases, p: &Pattern) -> Lowered<Pattern> {
        let _level = nest::level()?;
        let kind = match &p.kind {
            PatternKind::Ctor(name, args) => {
                let arg = |a: &PatternArg| {
                    Ok(match a {
                        PatternArg::Positional(p) => PatternArg::Positional(self.pattern(aliases, p)?),
                        PatternArg::Field(f, pos, p) => {
                            let p = p.as_ref().map(|p| self.pattern(aliases, p)).transpose()?;
                            PatternArg::Field(f.clone(), *pos, p)
                        }
                    })
                };
                PatternKind::Ctor(aliases.apply(name), args.iter().map(arg).collect::<Lowered<_>>()?)
            }
            PatternKind::List { front, rest, back } => {
                let mut all = |ps: &[Pattern]| ps.iter().map(|p| self.pattern(aliases, p)).collect::<Lowered<Vec<_>>>();
                PatternKind::List { front: all(front)?, rest: rest.clone(), back: all(back)? }
            }
            kind => kind.clone(),
        };
        Ok(Pattern { kind, pos: p.pos })
    }

    #[inline(never)]
    fn exprs(&mut self, aliases: &Aliases, es: Vec<ast::Expr>) -> Lowered<Vec<ExprRef>> {
        let mut out = Vec::with_capacity(es.len());
        for e in es {
            out.push(self.expr(aliases, e)?);
        }
        Ok(out)
    }

    #[inline(never)]
    fn arms(&mut self, aliases: &Aliases, arms: Vec<ast::Arm>) -> Lowered<Vec<tree::Arm>> {
        let _level = nest::level()?;
        let mut lowered = Vec::with_capacity(arms.len());
        for a in arms {
            let patterns = a.patterns.iter().map(|p| self.pattern(aliases, p)).collect::<Lowered<_>>()?;
            let guard = a.guard.map(|g| self.expr(aliases, g)).transpose()?;
            lowered.push(tree::Arm { patterns, guard, body: self.expr(aliases, a.body)?, pos: a.pos });
        }
        Ok(lowered)
    }

    /// Elements of a list literal. An element stands below all that are before it in the same part of the list.
    fn elements<T>(&mut self, items: Vec<T>, mut lower: impl FnMut(&mut Self, T) -> Lowered<ExprRef>) -> Lowered<Vec<ExprRef>> {
        let mut out = Vec::with_capacity(items.len());
        let mut levels = Vec::new();
        for (i, item) in items.into_iter().enumerate() {
            if i % LIST_PART == 0 {
                levels.clear();
            }
            levels.push(nest::level()?);
            out.push(lower(self, item)?);
        }
        Ok(out)
    }

    pub(super) fn expr(&mut self, aliases: &Aliases, e: ast::Expr) -> Lowered<ExprRef> {
        let _level = nest::level()?;
        let pos = e.pos;
        let kind = match e.kind {
            ast::ExprKind::Var(name) => ExprKind::Var(aliases.apply(&name)),
            ast::ExprKind::Lit(l) => ExprKind::Lit(l),
            ast::ExprKind::Paren(e) => return self.expr(aliases, *e),
            ast::ExprKind::Interpolation(pieces) => return self.interpolation(aliases, pieces, pos),
            ast::ExprKind::App(f, args) => ExprKind::App(self.expr(aliases, *f)?, self.exprs(aliases, args)?),
            ast::ExprKind::Lambda(params, body) => return self.lambda(aliases, params, *body, pos),
            ast::ExprKind::Block(items, last) if items.is_empty() => {
                self.warn(pos, "W0014", "this `{ }` has no bindings, so it is the same as `( )` (write `( )`)");
                return self.expr(aliases, *last);
            }
            ast::ExprKind::Block(items, last) => return self.block(aliases, items, *last, pos),
            ast::ExprKind::Case(value, arms) => {
                ExprKind::Case(self.expr(aliases, *value)?, self.arms(aliases, arms)?)
            }
            ast::ExprKind::Do(stmts) => {
                return self.statements(aliases, stmts.into_iter(), &mut Annotations::default(), pos)
            }
            ast::ExprKind::List(items) => {
                return Ok(list(self.elements(items, |this, e| this.expr(aliases, e))?, pos));
            }
            ast::ExprKind::Map(items) => return self.map(aliases, items, pos),
            ast::ExprKind::Record { ctor, fields } => {
                let mut args = vec![(Expr::var(aliases.apply(&ctor.name), ctor.pos), false)];
                self.fields(aliases, fields, &mut args)?;
                ExprKind::Sugar("record".into(), args)
            }
            ast::ExprKind::Copy { ctor, value, fields } => {
                let ctor = Expr::var(aliases.apply(&ctor.name), ctor.pos);
                let mut args = vec![(ctor, false), (self.expr(aliases, *value)?, false)];
                self.fields(aliases, fields, &mut args)?;
                ExprKind::Sugar("copy".into(), args)
            }
            ast::ExprKind::Regex(s) => {
                if let Err(e) = regex::number(&s.name) {
                    return fail("E0323", s.pos, format!("invalid regular expression (InvalidRegex): {e}"));
                }
                ExprKind::App(prelude("#Regex.checked", pos), vec![text(s.name, s.pos)])
            }
            ast::ExprKind::At(e, ty) => ExprKind::At(self.expr(aliases, *e)?, self.ty(aliases, &[], &ty)?),
            ast::ExprKind::Range { from, to, inclusive } => {
                let name = if inclusive { "List.range" } else { "List.range-until" };
                ExprKind::App(prelude(name, pos), vec![self.expr(aliases, *from)?, self.expr(aliases, *to)?])
            }
            ast::ExprKind::Resume(value) => {
                if !self.in_arm {
                    return fail("E0380", pos, "`resume` can only be used in an arm of `handle` for an operation");
                }
                ExprKind::App(Expr::var("#resume", pos), vec![self.expr(aliases, *value)?])
            }
            ast::ExprKind::Handle(computation, arms) => {
                let mut seen = HashSet::new();
                let mut lowered = Vec::with_capacity(arms.len());
                for a in arms {
                    lowered.push(self.handle_arm(aliases, a, &mut seen)?);
                }
                ExprKind::Handle(self.expr(aliases, *computation)?, lowered)
            }
            ast::ExprKind::Extern { .. } => {
                return fail("E0346", pos, "`extern` can only be the whole right side of a binding directly inside a namespace (with a type annotation)")
            }
        };
        Ok(Expr::new(kind, pos))
    }

    /// `"a \(x) b"` joins its parts from the left.
    fn interpolation(&mut self, aliases: &Aliases, pieces: Vec<Piece>, pos: Pos) -> Lowered<ExprRef> {
        let _levels = nest::levels(pieces.len())?;
        let mut whole = None;
        for piece in pieces {
            let part = match piece {
                Piece::Text(s) => text(s, pos),
                Piece::Code(e, pos) => Expr::app(prelude("display", pos), vec![self.expr(aliases, e)?], pos),
            };
            whole = Some(match whole {
                Some(before) => Expr::app(prelude("#Text.concat", pos), vec![before, part], pos),
                None => part,
            });
        }
        Ok(whole.unwrap_or_else(|| text("", pos)))
    }

    /// `%{ k v ... }` is `Map.of [(Pair k v) ...]`.
    fn map(&mut self, aliases: &Aliases, items: Vec<ast::Expr>, pos: Pos) -> Lowered<ExprRef> {
        if items.len() % 2 == 1 {
            return fail("E0365", pos, "`%{ }` has an odd number of elements (write keys and values alternately; wrap an application in parentheses)");
        }
        let mut seen = HashSet::new();
        let mut items = items.into_iter();
        let pairs: Vec<_> = std::iter::from_fn(|| Some((items.next()?, items.next()?))).collect();
        let pairs = self.elements(pairs, |this, (key, value)| {
            if let Some((id, shown)) = literal_key(&key) {
                if !seen.insert(id) {
                    return fail("E0304", key.pos, format!("the key {shown} appears twice in `%{{ }}` (literal keys with the same value are not allowed)"));
                }
            }
            let pos = key.pos;
            let pair = vec![this.expr(aliases, key)?, this.expr(aliases, value)?];
            Ok(Expr::app(prelude("Pair", pos), pair, pos))
        })?;
        Ok(Expr::app(prelude("Map.of", pos), vec![list(pairs, pos)], pos))
    }

    fn fields(&mut self, aliases: &Aliases, fields: Vec<ast::FieldValue>, args: &mut Vec<(ExprRef, bool)>) -> Lowered<()> {
        let _level = nest::level()?;
        for f in fields {
            let pos = f.field.pos;
            let value = self.expr(aliases, f.value)?;
            args.push((Expr::app(Expr::var(f.field.name, pos), vec![value], pos), true));
        }
        Ok(())
    }

    fn handle_arm(&mut self, aliases: &Aliases, arm: ast::HandleArm, seen: &mut HashSet<Name>) -> Lowered<tree::HandleArm> {
        let is_pure = &*arm.op.name == "pure";
        let op = if is_pure { arm.op.name.clone() } else { aliases.apply(&arm.op.name) };
        if !seen.insert(op.clone()) {
            return fail("E0381", arm.pos, format!("`{}` has two arms in the same `handle`", arm.op.name));
        }
        let to_param = |p: Pattern| match p.kind {
            PatternKind::Var(name) => Param::Name(Ident { name, pos: p.pos }),
            PatternKind::Wild => Param::Wild(p.pos),
            _ => Param::Pattern(p),
        };
        let mut params: Vec<Param> = arm.patterns.into_iter().map(to_param).collect();
        if is_pure && params.len() != 1 {
            return fail("E0382", arm.pos, "the `pure` arm of `handle` takes exactly one pattern (`| pure x -> body`)");
        }
        if !is_pure {
            if count_resume(&arm.body) >= 2 {
                self.warn(arm.pos, "W0015", "`resume` is used twice in this arm (a resumption can be used once; the second use is a runtime error)");
            }
            params.push(Param::Name(Ident { name: "#resume".into(), pos: arm.op.pos }));
        }
        let outer = std::mem::replace(&mut self.in_arm, !is_pure);
        let function = self.lambda(aliases, params, arm.body, arm.pos)?;
        self.in_arm = outer;
        Ok(tree::HandleArm { op, pos: arm.op.pos, function })
    }

    /// The parameters are `%1 %2 ...`, and the body binds their names.
    fn lambda(&mut self, aliases: &Aliases, params: Vec<Param>, body: ast::Expr, pos: Pos) -> Lowered<ExprRef> {
        let _levels = nest::levels(params.len())?;
        let mut seen = HashSet::new();
        let mut types = Vec::new();
        for p in &params {
            let (ty, names) = match p {
                Param::Name(n) => (Expr::var("_", n.pos), vec![n.clone()]),
                Param::Wild(pos) => (Expr::var("_", *pos), Vec::new()),
                Param::Typed(n, ty) => (self.ty(aliases, &[], ty)?, vec![n.clone()]),
                Param::Pattern(p) => (Expr::var("_", p.pos), pattern_vars(p)),
            };
            types.push(ty);
            for n in names.into_iter().filter(|n| &*n.name != "_") {
                if !seen.insert(n.name.clone()) {
                    return fail("E0347", n.pos, format!("the parameter `{}` appears twice", n.name));
                }
            }
        }
        let mut body = self.expr(aliases, body)?;
        for (i, p) in params.into_iter().enumerate().rev() {
            body = match p {
                Param::Name(n) => Expr::bind(n.name, param(i + 1, n.pos), body, n.pos),
                Param::Typed(n, _) if &*n.name != "_" => Expr::bind(n.name, param(i + 1, n.pos), body, n.pos),
                Param::Typed(..) | Param::Wild(_) => body,
                Param::Pattern(p) => {
                    let value = param(i + 1, p.pos);
                    Expr::new(ExprKind::Destructure(self.pattern(aliases, &p)?, value, body), p.pos)
                }
            };
        }
        Ok(lambda(types, body, pos))
    }

    /// `{ }`: bindings that see each other, and the last expression.
    fn block(&mut self, outer: &Aliases, items: Vec<Item>, last: ast::Expr, pos: Pos) -> Lowered<ExprRef> {
        let _level = nest::level()?;
        let aliases = &self.aliases(outer, &items)?;
        let mut annotations: HashMap<Name, (Pos, ExprRef)> = HashMap::new();
        let mut defs = Definitions::default();
        for item in items {
            match item {
                Item::Value { deprecated: Some(d), .. } => {
                    return fail("E0349", d.pos, "`deprecated` can only follow bindings directly inside a namespace")
                }
                Item::Value { name, value, .. } => defs.add(name, self.expr(aliases, value)?)?,
                Item::Annotation { name, ty, constraints, .. } => {
                    if annotations.contains_key(&name.name) {
                        return fail("E0350", name.pos, format!("`{}` has two type annotations", name.name));
                    }
                    if has_hole(&ty) {
                        return fail("E0351", name.pos, "names with per-type implementations (annotations with holes) can only be declared directly inside a namespace");
                    }
                    if let Some(c) = constraints.first() {
                        return fail("E0352", c.var.pos, "`where` constraints can only be written on annotations directly inside a namespace");
                    }
                    let ty = self.ty(aliases, &[], &ty)?;
                    annotations.insert(name.name, (name.pos, ty));
                }
                Item::Destructure { pattern, value, pos } => {
                    let whole = Ident { name: self.fresh_name("d"), pos };
                    defs.add(whole.clone(), self.expr(aliases, value)?)?;
                    for (var, value) in self.destructured(aliases, &pattern, &whole)? {
                        defs.add(var, value)?;
                    }
                }
                Item::Expr(e) => {
                    self.warn(e.pos, "W0013", "this item has no name and is not evaluated (to run steps in order, use `do { }`)");
                    let name = Ident { name: self.fresh_name("u"), pos: e.pos };
                    defs.add(name, self.expr(aliases, e)?)?;
                }
                Item::NamespaceAlias { .. } => (),
                Item::Implementation { name, .. } => {
                    return fail("E0353", name.pos, "per-type implementations can only be written directly inside a namespace")
                }
                Item::Type(ast::TypeDef { name, .. }) | Item::Alias { name, .. } => {
                    return fail("E0354", name.pos, "type definitions can only be written directly inside a namespace (not inside `{ }`)")
                }
                Item::Effect(d) => {
                    return fail("E0383", d.name.pos, "effect declarations can only be written directly inside a namespace (not inside `{ }`)")
                }
                Item::Namespace(ns) => {
                    return fail("E0355", ns.name.pos, "a namespace can only be bound directly inside a file or a namespace (not inside `{ }` or `do { }`)")
                }
                Item::Project(_, pos) => return fail("E0356", pos, "`project { }` can only be written directly inside a file"),
            }
        }
        let undefined = annotations.keys().filter(|n| !defs.names.contains(*n));
        if let Some(name) = first_in_scala_order(undefined, annotations.len()) {
            return fail("E0357", annotations[name].0, format!("the type annotation of `{name}` has no definition"));
        }
        for d in &mut defs.list {
            d.annotation = annotations.remove(&d.name).map(|(_, ty)| ty);
        }
        let last = self.expr(aliases, last)?;
        Ok(if defs.list.is_empty() { last } else { Expr::new(ExprKind::Block(defs.list, last), pos) })
    }

    /// The statements of a `do { }` at `pos`: `x <- e, rest` is `then (\x. rest) e`.
    fn statements(&mut self, aliases: &Aliases, mut stmts: std::vec::IntoIter<Stmt>, annotations: &mut Annotations, pos: Pos) -> Lowered<ExprRef> {
        let _level = nest::level()?;
        let Some(stmt) = stmts.next() else { return fail("E0358", pos, "`do { }` is empty") };
        if stmts.len() == 0 {
            let pos = match stmt {
                Stmt::Expr(e) => {
                    if let Some(name) = first_in_scala_order(annotations.types.keys(), annotations.most) {
                        return fail("E0357", pos, format!("the type annotation of `{name}` has no definition"));
                    }
                    return self.expr(aliases, e);
                }
                Stmt::Bind(name, _) | Stmt::Let(name, _) | Stmt::Annotation(name, _) => name.pos,
                Stmt::Destructure(_, _, pos) => pos,
            };
            return fail("E0359", pos, "the last item of `do { }` must be an expression, not a binding");
        }
        match stmt {
            Stmt::Annotation(name, ty) => {
                if annotations.types.contains_key(&name.name) {
                    return fail("E0350", name.pos, format!("`{}` has two type annotations", name.name));
                }
                annotations.add(name.name, self.ty(aliases, &[], &ty)?);
                self.statements(aliases, stmts, annotations, pos)
            }
            Stmt::Bind(x, e) => {
                let ty = annotations.types.remove(&x.name).unwrap_or_else(|| Expr::var("_", x.pos));
                let mut rest = self.statements(aliases, stmts, annotations, pos)?;
                if &*x.name != "_" {
                    rest = Expr::bind(x.name, param(1, x.pos), rest, x.pos);
                }
                let e = Expr::app(Expr::var("#dobind", x.pos), vec![self.expr(aliases, e)?], x.pos);
                Ok(Expr::app(prelude("then", x.pos), vec![lambda(vec![ty], rest, x.pos), e], x.pos))
            }
            Stmt::Let(x, e) => {
                // with its own name, x would be visible in e
                let hidden = self.fresh_name("t");
                let mut value = self.expr(aliases, e)?;
                if let Some(ty) = annotations.types.remove(&x.name) {
                    value = Expr::app(lambda(vec![ty], param(1, x.pos), x.pos), vec![value], x.pos);
                }
                let rest = self.statements(aliases, stmts, annotations, pos)?;
                let rest = Expr::bind(x.name, Expr::var(hidden.clone(), x.pos), rest, x.pos);
                Ok(Expr::bind(hidden, value, rest, x.pos))
            }
            Stmt::Destructure(pattern, e, at) => {
                let whole = self.fresh_name("t");
                let value = self.expr(aliases, e)?;
                let pattern = self.pattern(aliases, &pattern)?;
                let rest = self.statements(aliases, stmts, annotations, pos)?;
                let rest = ExprKind::Destructure(pattern, Expr::var(whole.clone(), at), rest);
                Ok(Expr::bind(whole, value, Expr::new(rest, at), at))
            }
            Stmt::Expr(e) => {
                let at = e.pos;
                let rest = self.statements(aliases, stmts, annotations, pos)?;
                let next = lambda(vec![Expr::var("_", at)], rest, at);
                Ok(Expr::app(prelude("then", at), vec![next, self.expr(aliases, e)?], at))
            }
        }
    }

    /// A type. `params` are the parameters of the definition it is in: they become `%1 %2 ...`.
    pub(super) fn ty(&mut self, aliases: &Aliases, params: &[Ident], ty: &Type) -> Lowered<ExprRef> {
        let _level = nest::level()?;
        let mut all = |types: &[Type]| types.iter().map(|t| self.ty(aliases, params, t)).collect::<Lowered<Vec<_>>>();
        let var = |v: &Ident| match params.iter().position(|p| p.name == v.name) {
            Some(k) => param(k + 1, v.pos),
            None => Expr::var(v.name.clone(), v.pos),
        };
        Ok(match ty {
            Type::Name(n) => Expr::var(aliases.apply(&n.name), n.pos),
            Type::Var(v) => var(v),
            Type::App(head, args, pos) => {
                let args = all(args)?;
                Expr::app(self.ty(aliases, params, head)?, args, *pos)
            }
            Type::Arrow(a, b, pos) => super::arrow(self.ty(aliases, params, a)?, self.ty(aliases, params, b)?, *pos),
            Type::Row { effects, tail, pos } => {
                let mut parts = all(effects)?;
                parts.push(tail.as_ref().map_or_else(|| Expr::var("#closed", *pos), var));
                Expr::app(Expr::var("#row", *pos), parts, *pos)
            }
            Type::Has(names, pos) => {
                let names = names.iter().map(|n| Expr::var(aliases.apply(&n.name), n.pos)).collect();
                Expr::app(Expr::var("#has", *pos), names, *pos)
            }
        })
    }
}

/// The definitions of a `{ }`.
#[derive(Default)]
struct Definitions {
    names: HashSet<Name>,
    list: Vec<LocalDef>,
}

impl Definitions {
    fn add(&mut self, name: Ident, value: ExprRef) -> Lowered<()> {
        if !self.names.insert(name.name.clone()) {
            return fail("E0348", name.pos, format!("`{}` is bound twice in the same `{{ }}` (make an inner `{{ }}` to hide a name)", name.name));
        }
        self.list.push(LocalDef { name: name.name, pos: name.pos, annotation: None, value });
        Ok(())
    }
}

/// The annotations of a `do { }` whose names are not bound yet.
#[derive(Default)]
struct Annotations {
    types: HashMap<Name, ExprRef>,
    /// how many there were at the same time
    most: usize,
}

impl Annotations {
    fn add(&mut self, name: Name, ty: ExprRef) {
        self.types.insert(name, ty);
        self.most = self.most.max(self.types.len());
    }
}
