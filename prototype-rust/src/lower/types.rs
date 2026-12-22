//! Definitions of types and effects.

use super::{arrow, full_name, lambda, param, push, push_deprecation, unknown_types, Aliases, Lowered, Lowering};
use crate::check::tree::{self, Arm, Expr, ExprKind, ExprRef, ItemKind, Pattern, PatternArg, PatternKind, SumType};
use crate::check::types::Name;
use crate::diag::Pos;
use crate::nest;
use crate::syntax::ast::{EffectDef, Ident, Type, TypeDef};
use crate::syntax::fail;
use std::collections::HashSet;
use std::rc::Rc;

/// A constructor with its lowered fields.
pub struct Ctor {
    pub name: Ident,
    pub types: Vec<ExprRef>,
    pub fields: Option<Vec<Name>>,
    strict: Vec<bool>,
}

/// The type variable that stands for parameter k (from 1) of a definition.
fn type_var(k: usize) -> Name {
    let letters = "abcdefghijklmnopqrstuvwxyz";
    letters.get(k - 1..k).map_or_else(|| format!("t{k}").into(), Name::from)
}

/// Replaces the parameters `%k` of a definition by type variables.
fn with_type_vars(ty: &ExprRef, params: usize) -> Lowered<ExprRef> {
    let _level = nest::level()?;
    Ok(match &ty.kind {
        ExprKind::Var(n) => match n.strip_prefix('%').and_then(|k| k.parse().ok()) {
            Some(k) if (1..=params).contains(&k) => Expr::var(type_var(k), ty.pos),
            _ => ty.clone(),
        },
        ExprKind::App(f, args) => {
            let args = args.iter().map(|a| with_type_vars(a, params)).collect::<Lowered<_>>()?;
            Expr::app(with_type_vars(f, params)?, args, ty.pos)
        }
        _ => ty.clone(),
    })
}

fn is_same_type(a: &Expr, b: &Expr) -> bool {
    let Some(_level) = nest::enter() else { return false };
    match (&a.kind, &b.kind) {
        (ExprKind::Var(x), ExprKind::Var(y)) => x == y,
        (ExprKind::App(f, xs), ExprKind::App(g, ys)) => {
            is_same_type(f, g) && xs.len() == ys.len() && xs.iter().zip(ys).all(|(x, y)| is_same_type(x, y))
        }
        _ => false,
    }
}

/// The type itself, applied to its parameters as type variables.
fn self_type(path: Option<&[Name]>, d: &TypeDef, pos: Pos) -> ExprRef {
    let ty = reference(path, &d.name.name, pos);
    if d.params.is_empty() {
        return ty;
    }
    Expr::app(ty, (1..=d.params.len()).map(|k| Expr::var(type_var(k), pos)).collect(), pos)
}

/// A name of the namespace `path`, wherever it is used.
pub fn reference(path: Option<&[Name]>, name: &str, pos: Pos) -> ExprRef {
    let root = if path.is_some() { "#root" } else { "#prelude" };
    Expr::var(format!("{root}.{}", full_name(path, name)), pos)
}

fn push_generated(out: &mut Vec<tree::Item>, name: &Ident, ty: ExprRef, value: ExprRef) {
    push(out, name, ItemKind::Annotation { ty, needs: Vec::new() });
    push(out, name, ItemKind::Def { value, generated: true });
}

impl Lowering {
    fn ctors(&mut self, aliases: &Aliases, d: &TypeDef) -> Lowered<Vec<Ctor>> {
        let mut seen = HashSet::new();
        if let Some(c) = d.ctors.iter().find(|c| !seen.insert(&c.name.name)) {
            return fail("E0340", c.name.pos, format!("duplicate constructor name `{}`", c.name.name));
        }
        seen.clear();
        if let Some(p) = d.params.iter().find(|p| !seen.insert(&p.name)) {
            return fail("E0360", p.pos, format!("the type parameter `{}` appears twice", p.name));
        }
        let mut ctors = Vec::new();
        for c in &d.ctors {
            let names: Vec<&Ident> = c.fields.iter().filter_map(|f| f.name.as_ref()).collect();
            if !names.is_empty() && names.len() < c.fields.len() {
                return fail("E0335", c.name.pos, format!("named and unnamed fields cannot be mixed in the constructor `{}`", c.name.name));
            }
            let types = c.fields.iter().map(|f| self.ty(aliases, &d.params, &f.ty)).collect::<Lowered<_>>()?;
            let mut seen = HashSet::new();
            if let Some(f) = names.iter().find(|f| !seen.insert(&f.name)) {
                return fail("E0334", f.pos, format!("duplicate field name `{}`", f.name));
            }
            let fields = (!names.is_empty()).then(|| names.iter().map(|f| f.name.clone()).collect());
            ctors.push(Ctor { name: c.name.clone(), types, fields, strict: c.fields.iter().map(|f| f.strict).collect() });
        }
        Ok(ctors)
    }

    /// Adds a type, its constructors and its derived implementations to `out`. Returns its accessors.
    pub(super) fn type_def(&mut self, aliases: &Aliases, path: Option<&[Name]>, d: &TypeDef, out: &mut Vec<tree::Item>) -> Lowered<Vec<tree::Item>> {
        // the trees made here are as deep as a type has fields and constructors
        let _levels = nest::levels(d.ctors.len() + d.ctors.iter().map(|c| c.fields.len()).max().unwrap_or(0))?;
        let pos = d.name.pos;
        let ctors = self.ctors(aliases, d)?;
        let sum = SumType {
            name: full_name(path, &d.name.name),
            path: path.map(<[Name]>::to_vec),
            params: d.params.len(),
            ctors: ctors
                .iter()
                .map(|c| tree::Ctor {
                    name: full_name(path, &c.name.name),
                    arity: c.types.len(),
                    fields: c.fields.clone(),
                    strict: c.strict.clone(),
                })
                .collect(),
        };
        let sum = Rc::new(sum);
        match self.sums.iter_mut().find(|s| s.name == sum.name) {
            Some(old) => *old = sum.clone(),
            None => self.sums.push(sum.clone()),
        }
        let fields = |c: &Ctor| {
            let fields = Expr::var("Fields", c.name.pos);
            if c.types.is_empty() { fields } else { Expr::app(fields, c.types.clone(), c.name.pos) }
        };
        let mut body = Expr::app(Expr::var("Sum", pos), ctors.iter().map(fields).collect(), pos);
        if !d.params.is_empty() {
            body = lambda(d.params.iter().map(|p| Expr::var("Type", p.pos)).collect(), body, pos);
        }
        push(out, &d.name, ItemKind::Type(body));
        for (i, c) in ctors.iter().enumerate() {
            let mut ty = self_type(path, d, c.name.pos);
            for field in c.types.iter().rev() {
                ty = arrow(with_type_vars(field, d.params.len())?, ty, c.name.pos);
            }
            push_generated(out, &c.name, ty, constructor(c, i, ctors.len()));
        }
        for name in &d.derive {
            for (name, value, conditional) in self.derive(&sum, &ctors, &self_type(path, d, pos), name, pos)? {
                let ty = self_type(path, d, pos);
                push(out, &name, ItemKind::Implementation { ty, value, derived: true, conditional });
            }
        }
        push_deprecation(out, &d.name, d.deprecated.clone());
        self.accessors(path, d, &ctors)
    }

    /// The accessors: only for fields that every constructor has with the same type.
    fn accessors(&mut self, path: Option<&[Name]>, d: &TypeDef, ctors: &[Ctor]) -> Lowered<Vec<tree::Item>> {
        let pos = d.name.pos;
        let type_of = |c: &Ctor, field: &Name| {
            let k = c.fields.iter().flatten().position(|f| f == field)?;
            Some(c.types[k].clone())
        };
        // in the order in which the fields first appear
        let mut seen = HashSet::new();
        let fields: Vec<&Name> = ctors.iter().flat_map(|c| c.fields.iter().flatten()).filter(|f| seen.insert(*f)).collect();
        let mut out = Vec::new();
        for field in fields {
            let types: Option<Vec<ExprRef>> = ctors.iter().map(|c| type_of(c, field)).collect();
            let Some(ty) = types.filter(|ts| ts.iter().all(|t| is_same_type(&ts[0], t))).map(|ts| ts[0].clone()) else {
                self.uncommon_fields.push(full_name(path, &format!("{}.{field}", d.name.name)));
                continue;
            };
            let arm = |c: &Ctor| {
                let at = c.name.pos;
                let arg = |f: &Name| {
                    let kind = if f == field { PatternKind::Var("#x".into()) } else { PatternKind::Wild };
                    PatternArg::Positional(Pattern { kind, pos: at })
                };
                let root = if path.is_some() { "#root" } else { "#prelude" };
                let name = format!("{root}.{}", full_name(path, &c.name.name)).into();
                let kind = PatternKind::Ctor(name, c.fields.iter().flatten().map(arg).collect());
                Arm { patterns: vec![Pattern { kind, pos: at }], guard: None, body: Expr::var("#x", at), pos: at }
            };
            let value = Expr::new(ExprKind::Case(param(1, pos), ctors.iter().map(arm).collect()), pos);
            let ty = arrow(self_type(path, d, pos), with_type_vars(&ty, d.params.len())?, pos);
            push_generated(&mut out, &Ident { name: field.clone(), pos }, ty, lambda(unknown_types(1, pos), value, pos));
        }
        Ok(out)
    }

    /// Adds an effect to `out`. Returns its operations.
    pub(super) fn effect_def(&mut self, aliases: &Aliases, path: Option<&[Name]>, d: &EffectDef, out: &mut Vec<tree::Item>) -> Lowered<Vec<tree::Item>> {
        let pos = d.name.pos;
        push(out, &d.name, ItemKind::Effect(d.params.len()));
        let name = Expr::var(d.name.name.clone(), pos);
        let label = if d.params.is_empty() {
            name
        } else {
            Expr::app(name, d.params.iter().map(|p| Expr::var(p.name.clone(), p.pos)).collect(), pos)
        };
        let mut seen = HashSet::new();
        let mut ops = Vec::new();
        for (op, ty) in &d.ops {
            let at = op.pos;
            if !seen.insert(&op.name) {
                return fail("E0385", at, format!("the operation `{}` is declared twice", op.name));
            }
            let (mut args, mut result) = (Vec::new(), ty);
            while let Type::Arrow(a, b, _) = result {
                args.push(&**a);
                result = b;
            }
            let _levels = nest::levels(args.len())?;
            // the result is a computation with this effect, and any others
            let row = Expr::app(Expr::var("#row", at), vec![label.clone(), Expr::var("r#", at)], at);
            let result = self.ty(aliases, &[], result)?;
            let mut ty = Expr::app(Expr::var("Eff", at), vec![row, result], at);
            for a in args.iter().rev() {
                ty = arrow(self.ty(aliases, &[], a)?, ty, at);
            }
            let key = full_name(path, &format!("{}.{}", d.name.name, op.name));
            let value = Expr::var(format!("#perform:{}:{key}", args.len()), at);
            self.operations.push(key);
            push(&mut ops, op, ItemKind::Annotation { ty, needs: Vec::new() });
            push(&mut ops, op, ItemKind::Def { value, generated: false });
        }
        Ok(ops)
    }
}

/// The value of constructor i (from 0) of n: a function that takes its fields and then n functions, and applies
/// function i to the fields.
fn constructor(c: &Ctor, i: usize, n: usize) -> ExprRef {
    let pos = c.name.pos;
    let field = |k: usize| format!("#f{k}");
    let arity = c.types.len();
    let arm = param(i + 1, pos);
    let applied = (1..=arity).map(|k| Expr::var(field(k), pos)).collect::<Vec<_>>();
    let mut body = lambda(unknown_types(n, pos), if arity == 0 { arm } else { Expr::app(arm, applied, pos) }, pos);
    for k in (1..=arity).rev().filter(|k| c.strict[k - 1]) {
        body = Expr::app(Expr::var("#strict", pos), vec![Expr::var(field(k), pos), body], pos);
    }
    if arity == 0 {
        return body;
    }
    for k in (1..=arity).rev() {
        body = Expr::bind(field(k).into(), param(k, pos), body, pos);
    }
    lambda(unknown_types(arity, pos), body, pos)
}
