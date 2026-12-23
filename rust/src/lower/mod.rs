//! Desugaring: translates the surface syntax into the tree that the checker reads.
//!
//! Names that are inserted here start with `#prelude.` or `#root.`, so that no definition of the program can hide
//! them. `expr.rs` has the expressions, `types.rs` the definitions of types, `derive.rs` the implementations made by
//! `derive`, and this file namespaces and their items.

mod derive;
mod expr;
mod types;

use crate::builtins;
use crate::check::tree::{self, Expr, ExprKind, ExprRef, ItemKind, Pattern, PatternArg, PatternKind, SumType, Where};
use crate::check::types::Name;
use crate::diag::{Error, Kind, Pos, Warning};
use crate::nest;
use crate::syntax::ast::{self, Ident, Item, Type};
use crate::syntax::{fail, lexer, parser};
use crate::source::{Source, Sources};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

type Lowered<T> = Result<T, Error>;

const NAMESPACES: [&str; 26] = [
    "Num", "Float", "Text", "Bytes", "Array", "List", "Map", "Set", "Maybe", "Result", "Math", "Io", "Path", "Random",
    "Regex", "Debug", "Test", "Run", "Pair", "Rana", "Http", "Request", "Response", "Json", "Url", "Time",
];

const CORE_TYPES: [&str; 8] = ["Type", "Num", "Float", "Text", "Bytes", "Array", "Io", "Eff"];

/// What the aliases of namespaces stand for.
#[derive(Clone, Default)]
struct Aliases(Rc<HashMap<Name, String>>);

impl Aliases {
    fn apply(&self, name: &Name) -> Name {
        let (first, rest) = name.split_at(name.find('.').filter(|k| *k > 0).unwrap_or(name.len()));
        self.0.get(first).map_or_else(|| name.clone(), |target| format!("{target}{rest}").into())
    }
}

/// What the desugaring of later definitions has to know of earlier ones.
#[derive(Clone, Default)]
pub struct Scope {
    /// how many names were made
    fresh: usize,
    /// the namespaces of the program, by full name
    namespaces: HashSet<Name>,
    /// the aliases directly in the namespace `Main`
    aliases: Aliases,
}

impl Scope {
    /// After the prelude, for which `fresh` names were made.
    pub fn new(fresh: usize) -> Self {
        Scope { fresh, ..Scope::default() }
    }
}

#[derive(Default)]
pub struct Lowering {
    pub warnings: Vec<Warning>,
    sums: Vec<Rc<SumType>>,
    operations: Vec<Name>,
    uncommon_fields: Vec<Name>,
    externs: Vec<tree::Extern>,
    scope: Scope,
    /// whether the expression is in an arm of `handle` for an operation
    in_arm: bool,
}

/// `path.name`, or `name` alone in the prelude.
fn full_name(path: Option<&[Name]>, name: &str) -> Name {
    match path {
        Some(path) if !path.is_empty() => format!("{}.{name}", path.join(".")).into(),
        _ => name.into(),
    }
}

fn prelude(name: &str, pos: Pos) -> ExprRef {
    Expr::var(format!("#prelude.{name}"), pos)
}

/// Parameter k of the innermost lambda, from 1.
fn param(k: usize, pos: Pos) -> ExprRef {
    Expr::var(format!("%{k}"), pos)
}

/// The types of n parameters that are not written.
fn unknown_types(n: usize, pos: Pos) -> Vec<ExprRef> {
    vec![Expr::var("_", pos); n]
}

fn lambda(types: Vec<ExprRef>, body: ExprRef, pos: Pos) -> ExprRef {
    Expr::new(ExprKind::Lambda(types, body), pos)
}

fn text(s: impl Into<Name>, pos: Pos) -> ExprRef {
    Expr::new(ExprKind::Lit(crate::check::core::Literal::Text(s.into())), pos)
}

fn arrow(from: ExprRef, to: ExprRef, pos: Pos) -> ExprRef {
    Expr::app(Expr::var("->", pos), vec![from, to], pos)
}

/// Whether the type has a hole `_a`: then the name has an implementation for each type.
fn has_hole(ty: &Type) -> bool {
    let Some(_level) = nest::enter() else { return false };
    match ty {
        Type::Var(v) => v.name.len() > 1 && v.name.starts_with('_'),
        Type::Name(_) | Type::Has(..) => false,
        Type::App(head, args, _) => has_hole(head) || args.iter().any(has_hole),
        Type::Arrow(a, b, _) => has_hole(a) || has_hole(b),
        Type::Row { effects, .. } => effects.iter().any(has_hole),
    }
}

/// The variables of a pattern.
fn pattern_vars(p: &Pattern) -> Vec<Ident> {
    fn add(p: &Pattern, vars: &mut Vec<Ident>) {
        let Some(_level) = nest::enter() else { return };
        match &p.kind {
            PatternKind::Wild | PatternKind::Lit(_) => (),
            PatternKind::Var(name) => vars.push(Ident { name: name.clone(), pos: p.pos }),
            PatternKind::Ctor(_, args) => {
                for a in args {
                    match a {
                        PatternArg::Positional(p) | PatternArg::Field(_, _, Some(p)) => add(p, vars),
                        PatternArg::Field(f, pos, None) => vars.push(Ident { name: f.clone(), pos: *pos }),
                    }
                }
            }
            PatternKind::List { front, rest, back } => {
                front.iter().for_each(|p| add(p, vars));
                let rest = rest.iter().filter(|(n, _)| &**n != "_");
                vars.extend(rest.map(|(n, pos)| Ident { name: n.clone(), pos: *pos }));
                back.iter().for_each(|p| add(p, vars));
            }
        }
    }
    let mut vars = Vec::new();
    add(p, &mut vars);
    vars
}

fn type_error<T>(code: &'static str, pos: Pos, msg: String) -> Lowered<T> {
    Err(Error::new(Kind::Type, code, pos, msg))
}

impl Lowering {
    pub fn new(scope: Scope) -> Self {
        Lowering { scope, ..Lowering::default() }
    }

    fn warn(&mut self, pos: Pos, code: &'static str, msg: impl Into<String>) {
        self.warnings.push(Warning { pos, code, msg: msg.into() });
    }

    fn fresh_name(&mut self, base: &str) -> Name {
        self.scope.fresh += 1;
        format!("#{base}{}", self.scope.fresh).into()
    }

    /// The aliases inside a group of items: those bound there, and those outside.
    fn aliases(&mut self, outer: &Aliases, items: &[Item]) -> Lowered<Aliases> {
        let mut own: HashMap<Name, String> = HashMap::new();
        for item in items {
            let Item::NamespaceAlias { name, target } = item else { continue };
            let (alias, pos) = (&name.name, name.pos);
            if own.contains_key(alias) {
                return fail("E0344", pos, format!("the alias `{alias}` is defined twice in the same place"));
            }
            if CORE_TYPES.contains(&&**alias) {
                return type_error("E0508", pos, format!("`{alias}` is a core type of the language and cannot be the name of a namespace"));
            }
            if self.scope.namespaces.contains(alias) || NAMESPACES.contains(&&**alias) {
                self.warn(pos, "W0006", format!("the alias `{alias}` hides the namespace with the same name (`{alias}.x` refers to names through the alias)"));
            }
            let target = if self.scope.namespaces.contains(&target.name) {
                format!("#root.{}", target.name)
            } else if NAMESPACES.contains(&&*target.name) {
                format!("#prelude.{}", target.name)
            } else {
                return fail("E0302", target.pos, format!("the target of the namespace alias, `{}`, is not a namespace (write its full name from the root)", target.name));
            };
            own.insert(alias.clone(), target);
        }
        if own.is_empty() {
            return Ok(outer.clone());
        }
        for (alias, target) in outer.0.iter() {
            own.entry(alias.clone()).or_insert_with(|| target.clone());
        }
        Ok(Aliases(own.into()))
    }

    /// Adds the full names of the namespaces in `items`. Types and effects are namespaces too.
    fn collect_namespaces(&mut self, path: &str, items: &[Item]) {
        let Some(_level) = nest::enter() else { return };
        for item in items {
            let (name, inner) = match item {
                Item::Namespace(ns) => (&ns.name, &ns.items[..]),
                Item::Type(d) => (&d.name, &[][..]),
                Item::Effect(d) => (&d.name, &[][..]),
                _ => continue,
            };
            let full = format!("{path}.{}", name.name);
            self.collect_namespaces(&full, inner);
            self.scope.namespaces.insert(full.into());
        }
    }

    /// The items of a namespace, or of the prelude without a path.
    fn items(&mut self, outer: &Aliases, path: Option<&[Name]>, items: Vec<Item>) -> Lowered<Vec<tree::Item>> {
        let _levels = nest::levels(2)?;
        let aliases = self.aliases(outer, &items)?;
        if path.is_some_and(is_main) {
            self.scope.aliases = aliases.clone();
        }
        let mut out = Vec::new();
        // what types and effects put in the namespaces of their names
        let mut members: Vec<Members> = Vec::new();
        for item in &items {
            let (name, items) = match item {
                Item::Type(d) => (&d.name, self.type_def(&aliases, path, d, &mut out)?),
                Item::Effect(d) => {
                    if members.iter().any(|m| m.name.name == d.name.name) {
                        return fail("E0384", d.name.pos, format!("`{}` is defined twice in the same place", d.name.name));
                    }
                    (&d.name, self.effect_def(&aliases, path, d, &mut out)?)
                }
                _ => continue,
            };
            match members.iter_mut().find(|m| m.name.name == name.name) {
                Some(m) => *m = Members { name: name.clone(), items },
                None => members.push(Members { name: name.clone(), items }),
            }
        }
        let annotations: HashMap<Name, ExprRef> = self.extern_types(&aliases, &items)?;
        let mut seen = HashSet::new();
        for item in items {
            match item {
                Item::Type(_) | Item::Effect(_) | Item::NamespaceAlias { .. } => (),
                Item::Alias { name, params, ty, deprecated } => {
                    let body = self.ty(&aliases, &params, &ty)?;
                    let kinds: Vec<_> = params.iter().map(|p| Expr::var("Type", p.pos)).collect();
                    let body = if params.is_empty() { body } else { lambda(kinds, body, name.pos) };
                    push(&mut out, &name, ItemKind::Type(body));
                    push_deprecation(&mut out, &name, deprecated);
                }
                Item::Value { name, value, deprecated } => {
                    let value = match value.kind {
                        ast::ExprKind::Extern { module, function } => {
                            let Some(ty) = annotations.get(&name.name).cloned() else {
                                return fail("E0361", value.pos, format!("`{0}`: an `extern` binding needs a type annotation `{0}: Type`", name.name));
                            };
                            let full = full_name(path, &name.name);
                            self.externs.push(tree::Extern { ty, module, function, name: full, pos: value.pos });
                            Expr::var(format!("#extern:{}", self.externs.len() - 1), value.pos)
                        }
                        _ => self.expr(&aliases, value)?,
                    };
                    push(&mut out, &name, ItemKind::Def { value, generated: false });
                    push_deprecation(&mut out, &name, deprecated);
                }
                Item::Annotation { name, ty, constraints, deprecated } => {
                    let is_declaration = has_hole(&ty);
                    if let Some(c) = constraints.first().filter(|_| is_declaration) {
                        return fail("E0362", c.var.pos, "a declaration with holes cannot have `where` constraints");
                    }
                    let ty = self.ty(&aliases, &[], &ty)?;
                    let kind = if is_declaration {
                        ItemKind::Declaration(ty)
                    } else {
                        let place = |n: Ident| (n.name, n.pos);
                        let needs = constraints
                            .into_iter()
                            .map(|c| Where { var: c.var.name, names: c.names.into_iter().map(place).collect() });
                        ItemKind::Annotation { ty, needs: needs.collect() }
                    };
                    push(&mut out, &name, kind);
                    push_deprecation(&mut out, &name, deprecated);
                }
                Item::Implementation { mut name, ty, value } => {
                    if name.name.contains('.') {
                        name.name = aliases.apply(&name.name);
                    }
                    let ty = self.ty(&aliases, &[], &ty)?;
                    let value = self.expr(&aliases, value)?;
                    push(&mut out, &name, ItemKind::Implementation { ty, value, derived: false, conditional: false });
                }
                Item::Destructure { pattern, value, pos } => {
                    let whole = Ident { name: self.fresh_name("d"), pos };
                    let value = self.expr(&aliases, value)?;
                    push(&mut out, &whole, ItemKind::Def { value, generated: false });
                    for (var, value) in self.destructured(&aliases, &pattern, &whole)? {
                        push(&mut out, &var, ItemKind::Def { value, generated: false });
                    }
                }
                Item::Namespace(ns) => {
                    let name = ns.name;
                    if !seen.insert(name.name.clone()) {
                        return fail("E0363", name.pos, format!("there are two namespaces named `{}` in the same place", name.name));
                    }
                    let mut inner_path = path.unwrap_or_default().to_vec();
                    inner_path.push(name.name.clone());
                    let inner = self.items(&aliases, Some(&inner_path), ns.items)?;
                    let mut all = match members.iter().position(|m| m.name.name == name.name) {
                        Some(k) => members.remove(k).items,
                        None => Vec::new(),
                    };
                    check_clashes(&name.name, &all, &inner)?;
                    all.extend(inner);
                    push_namespace(&mut out, name, inner_path, all);
                }
                Item::Expr(e) => return fail("E0290", e.pos, "expected a binding `name: value` (an expression cannot stand alone here)"),
                Item::Project(_, pos) => return fail("E0356", pos, "`project { }` can only be written directly inside a file"),
            }
        }
        for m in members.into_iter().filter(|m| !m.items.is_empty()) {
            let mut inner_path = path.unwrap_or_default().to_vec();
            inner_path.push(m.name.name.clone());
            push_namespace(&mut out, m.name, inner_path, m.items);
        }
        Ok(out)
    }

    /// The annotations of the names that are bound to an `extern`.
    fn extern_types(&mut self, aliases: &Aliases, items: &[Item]) -> Lowered<HashMap<Name, ExprRef>> {
        let is_extern = |item: &Item| match item {
            Item::Value { name, value, .. } if matches!(value.kind, ast::ExprKind::Extern { .. }) => Some(name.name.clone()),
            _ => None,
        };
        let externs: HashSet<Name> = items.iter().filter_map(is_extern).collect();
        let mut types = HashMap::new();
        for item in items {
            if let Item::Annotation { name, ty, .. } = item {
                if externs.contains(&name.name) {
                    types.insert(name.name.clone(), self.ty(aliases, &[], ty)?);
                }
            }
        }
        Ok(types)
    }

    /// `(pattern): whole`: each variable with its value.
    fn destructured(&mut self, aliases: &Aliases, pattern: &Pattern, whole: &Ident) -> Lowered<Vec<(Ident, ExprRef)>> {
        let lowered = self.pattern(aliases, pattern)?;
        let pos = whole.pos;
        let part = |var: Ident| {
            let value = Expr::var(whole.name.clone(), pos);
            let result = Expr::var(var.name.clone(), var.pos);
            (var, Expr::new(ExprKind::Destructure(lowered.clone(), value, result), pos))
        };
        Ok(pattern_vars(pattern).into_iter().map(part).collect())
    }

    fn finish(self, sources: Vec<Name>) -> tree::Tree {
        tree::Tree {
            sources,
            sums: self.sums,
            operations: self.operations,
            uncommon_fields: self.uncommon_fields,
            builtins: Vec::new(),
            externs: self.externs,
            items: Vec::new(),
            namespaces: Vec::new(),
            entry: None,
            needs_entry: false,
            base: "".into(),
        }
    }
}

/// What a type or an effect puts in the namespace of its name: accessors or operations.
struct Members {
    name: Ident,
    items: Vec<tree::Item>,
}

fn push(out: &mut Vec<tree::Item>, name: &Ident, kind: ItemKind) {
    out.push(tree::Item { name: name.name.clone(), pos: name.pos, kind });
}

fn push_deprecation(out: &mut Vec<tree::Item>, name: &Ident, deprecated: ast::Deprecation) {
    if let Some(d) = deprecated {
        out.push(tree::Item { name: name.name.clone(), pos: d.pos, kind: ItemKind::Deprecated(d.name) });
    }
}

fn push_namespace(out: &mut Vec<tree::Item>, name: Ident, path: Vec<Name>, items: Vec<tree::Item>) {
    let ns = tree::Namespace { name: name.name.clone(), path, pos: name.pos, items };
    push(out, &name, ItemKind::Namespace(ns));
}

/// The accessors of the type `ty` and what is written in its namespace must have different names.
fn check_clashes(ty: &str, accessors: &[tree::Item], written: &[tree::Item]) -> Lowered<()> {
    for a in accessors.iter().filter(|a| matches!(a.kind, ItemKind::Annotation { .. })) {
        let is_binding = |kind: &ItemKind| {
            matches!(kind, ItemKind::Def { .. } | ItemKind::Declaration(_) | ItemKind::Annotation { .. })
        };
        if let Some(b) = written.iter().find(|b| b.name == a.name && is_binding(&b.kind)) {
            return type_error("E0364", b.pos, format!("`{0}` clashes with the accessor `{ty}.{0}` made from the type definition", a.name));
        }
    }
    Ok(())
}

fn is_main(path: &[Name]) -> bool {
    matches!(path, [name] if &**name == "Main")
}

/// The items directly in a program, which are in namespaces. `scope`: what is before them. Also returns the scope
/// after them.
pub fn program(namespaces: Vec<ast::Namespace>, scope: Scope, sources: Vec<Name>) -> Lowered<(tree::Tree, Vec<Warning>, Scope)> {
    let mut lowering = Lowering::new(scope);
    for ns in &namespaces {
        lowering.scope.namespaces.insert(ns.name.name.clone());
        lowering.collect_namespaces(&ns.name.name, &ns.items);
    }
    let mut lowered = Vec::new();
    for ns in namespaces {
        let path = vec![ns.name.name.clone()];
        let outer = if is_main(&path) { lowering.scope.aliases.clone() } else { Aliases::default() };
        let items = lowering.items(&outer, Some(&path), ns.items)?;
        lowered.push(tree::Namespace { name: ns.name.name, path, pos: ns.name.pos, items });
    }
    nest::check()?;
    let warnings = std::mem::take(&mut lowering.warnings);
    let scope = std::mem::take(&mut lowering.scope);
    Ok((tree::Tree { namespaces: lowered, ..lowering.finish(sources) }, warnings, scope))
}

/// The prelude: a flat list of items, where namespaces become a part of the names. Also how many names were made.
pub fn prelude_tree(items: Vec<Item>, sources: &mut Sources) -> Lowered<(tree::Tree, usize)> {
    let mut lowering = Lowering::default();
    let mut lowered = Vec::new();
    // each definition of a type is lowered where it stands, and the items between two of them together
    let mut group = Vec::new();
    for item in items.into_iter().flat_map(lift_types) {
        if matches!(item, Item::Type(_) | Item::Effect(_)) {
            lowered.extend(lowering.items(&Aliases::default(), None, std::mem::take(&mut group))?);
            lowered.extend(lowering.items(&Aliases::default(), None, vec![item])?);
        } else {
            group.push(item);
        }
    }
    lowered.extend(lowering.items(&Aliases::default(), None, group)?);
    let mut flat = Vec::new();
    lowered.into_iter().for_each(|item| flatten("", item, &mut flat));
    let builtins = lowering.builtins(sources)?;
    let fresh = lowering.scope.fresh;
    let tree = lowering.finish(sources.names().collect());
    Ok((tree::Tree { items: flat, builtins, ..tree }, fresh))
}

impl Lowering {
    /// The types of the built-ins.
    fn builtins(&mut self, sources: &mut Sources) -> Lowered<Vec<tree::Builtin>> {
        let number = sources.add(Source::new("<built-in>", ""));
        let mut read = |b: &builtins::Builtin| {
            let tokens = lexer::tokens(&Source::new("<built-in>", b.ty), number, true)?;
            let ty = parser::parse_type(&tokens, &parser::TypeNames::default(), sources)?;
            Ok(tree::Builtin { name: b.name.into(), ty: self.ty(&Aliases::default(), &[], &ty)?, is_io: b.is_io })
        };
        builtins::TABLE.iter().map(&mut read).collect()
    }
}

fn flatten(prefix: &str, item: tree::Item, out: &mut Vec<tree::Item>) {
    let Some(_level) = nest::enter() else { return };
    match item.kind {
        ItemKind::Namespace(ns) => {
            let prefix = format!("{prefix}{}.", ns.name);
            ns.items.into_iter().for_each(|item| flatten(&prefix, item, out));
        }
        ItemKind::Type(_) | ItemKind::Deprecated(_) | ItemKind::Effect(_) => out.push(item),
        _ => out.push(tree::Item { name: format!("{prefix}{}", item.name).into(), ..item }),
    }
}

/// A type in a namespace of the prelude (`Json: { type Json: ... }`) is lowered as a type of the prelude named with
/// the namespace, as are its constructors (`Json.Json`, `Json.Null`), before the namespace.
fn lift_types(item: Item) -> Vec<Item> {
    let Item::Namespace(mut ns) = item else { return vec![item] };
    let (types, rest): (Vec<_>, Vec<_>) = ns.items.into_iter().partition(|i| matches!(i, Item::Type(_)));
    let mut out = Vec::new();
    for item in types {
        let Item::Type(mut d) = item else { continue };
        let own = d.name.name.clone();
        let full = |name: &str| Name::from(format!("{}.{name}", ns.name.name));
        for c in &mut d.ctors {
            c.name.name = full(&c.name.name);
            c.fields.iter_mut().for_each(|f| rename(&mut f.ty, &own, &full(&own)));
        }
        d.name.name = full(&own);
        out.push(Item::Type(d));
    }
    if !rest.is_empty() || out.is_empty() {
        ns.items = rest;
        out.push(Item::Namespace(ns));
    }
    out
}

fn rename(ty: &mut Type, from: &str, to: &Name) {
    let Some(_level) = nest::enter() else { return };
    match ty {
        Type::Name(n) if &*n.name == from => n.name = to.clone(),
        Type::App(head, args, _) => {
            rename(head, from, to);
            args.iter_mut().for_each(|a| rename(a, from, to));
        }
        Type::Arrow(a, b, _) => {
            rename(a, from, to);
            rename(b, from, to);
        }
        _ => (),
    }
}

/// The first of the names in the order of the hash table that the Scala version keeps them in, which decides which
/// of several errors it reports.
fn first_in_scala_order<'a>(names: impl IntoIterator<Item = &'a Name>, most: usize) -> Option<&'a Name> {
    // the table doubles when it is three quarters full
    let mut size = 16u32;
    while most >= size as usize / 4 * 3 {
        size *= 2;
    }
    let key = |name: &&Name| {
        let hash = name.encode_utf16().fold(0u32, |h, c| h.wrapping_mul(31).wrapping_add(c.into()));
        let mixed = hash ^ (hash >> 16);
        (mixed & (size - 1), mixed.cast_signed())
    };
    names.into_iter().min_by_key(key)
}
