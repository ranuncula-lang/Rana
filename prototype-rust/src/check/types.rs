//! Types and unification.
//!
//! Types are nodes of an arena, named by `TypeId`. They are graphs: a node can be used many times, so walks remember
//! the nodes they have seen. A type variable is a node that is linked to another type when it is bound.
//!
//! Sum types are named types. Only when one is unified with a function type (at the head of an application) is it
//! unfolded one level into the function that takes an arm for each constructor: `arm1 -> arm2 -> ... -> r`.

use super::arena::{ids, Arena, Id};
use crate::nest;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

pub type Name = Rc<str>;

ids! {
    /// a type
    TypeId,
    /// a type name: built-in, a sum type or an effect
    DeclId,
}

/// The depth of definitions at which a type variable was made. A variable deeper than the definition that is being
/// generalized belongs to that definition.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub struct Level(u32);

impl Level {
    /// Outside every definition.
    pub const TOP: Level = Level(0);
    /// Inside a top-level definition.
    pub const DEFINITION: Level = Level(1);
    /// The level of the generalized variables of a type scheme.
    pub const GENERIC: Level = Level(u32::MAX);

    pub fn deeper(self) -> Level {
        Level(self.0 + 1)
    }
}

#[derive(Clone, Debug)]
pub struct Variable {
    pub level: Level,
    /// the name written in the source, if any; `_a` is a hole of a declaration
    pub hint: Option<Name>,
    pub link: Option<TypeId>,
}

#[derive(Clone, Debug)]
pub enum Type {
    Var(Variable),
    /// a type variable of an annotation while its definition is checked: equal only to itself
    Rigid(Name),
    Con(DeclId, Rc<[TypeId]>),
    Fun(TypeId, TypeId),
    /// a parameter inside a type definition, from 0
    Param(usize),
    /// a type variable applied to a type: `m a`
    App(TypeId, TypeId),
    /// the row without effects
    EmptyRow,
    /// a row: one effect and the rest
    Row(TypeId, TypeId),
}

impl Type {
    /// The types it is made of.
    pub fn parts(&self) -> Vec<TypeId> {
        match self {
            Type::Con(_, args) => args.to_vec(),
            Type::Fun(a, b) | Type::App(a, b) | Type::Row(a, b) => vec![*a, *b],
            _ => Vec::new(),
        }
    }

    pub fn is_composite(&self) -> bool {
        match self {
            Type::Con(_, args) => !args.is_empty(),
            Type::Fun(..) | Type::App(..) | Type::Row(..) => true,
            _ => false,
        }
    }
}

#[derive(Clone)]
pub struct Decl {
    pub name: Name,
    pub arity: usize,
    pub is_sum: bool,
    /// the types of the fields of each constructor of a sum type, with `Type::Param`
    pub ctors: Vec<Vec<TypeId>>,
}

/// Two types cannot be made equal.
#[derive(Debug)]
pub struct Mismatch;

pub type Unified = Result<(), Mismatch>;

/// What `rollback` undoes.
#[derive(Clone)]
enum Change {
    Link(TypeId, Option<TypeId>),
    Level(TypeId, Level),
}

/// A state of the types to return to.
pub struct Mark {
    changes: usize,
    next: TypeId,
}

/// A node of `Types::shape`, with the numbers of its parts.
#[derive(Clone, PartialEq, Eq, Hash, Debug)]
pub enum Shape {
    /// a variable, by its place in the list
    Var(usize),
    Con(DeclId, Vec<usize>),
    Fun(Vec<usize>),
    App(Vec<usize>),
    Row(Vec<usize>),
    Param(usize),
    Roots(Vec<usize>),
}

#[derive(Default)]
struct Shapes {
    list: Vec<Shape>,
    numbers: HashMap<Shape, usize>,
    seen: HashMap<TypeId, usize>,
}

type Pairs = HashSet<(TypeId, TypeId)>;

#[derive(Clone, Default)]
pub struct Types {
    nodes: Arena<TypeId, Type>,
    pub decls: Arena<DeclId, Decl>,
    /// the changes to type variables since the definition began
    trail: Vec<Change>,
}

impl Types {
    // ---- making types ----

    pub fn add(&mut self, t: Type) -> TypeId {
        self.nodes.add(t)
    }

    pub fn fresh(&mut self, level: Level) -> TypeId {
        self.fresh_named(level, None)
    }

    pub fn fresh_named(&mut self, level: Level, hint: Option<Name>) -> TypeId {
        self.add(Type::Var(Variable { level, hint, link: None }))
    }

    pub fn rigid(&mut self, hint: Option<Name>) -> TypeId {
        self.add(Type::Rigid(hint.unwrap_or_else(|| "a".into())))
    }

    pub fn con(&mut self, d: DeclId, args: &[TypeId]) -> TypeId {
        self.add(Type::Con(d, args.into()))
    }

    pub fn fun(&mut self, a: TypeId, b: TypeId) -> TypeId {
        self.add(Type::Fun(a, b))
    }

    /// `params -> ... -> result`
    pub fn functions(&mut self, params: &[TypeId], result: TypeId) -> TypeId {
        params.iter().rev().fold(result, |r, p| self.fun(*p, r))
    }

    pub fn row(&mut self, effects: &[TypeId], tail: TypeId) -> TypeId {
        effects.iter().rev().fold(tail, |r, l| self.add(Type::Row(*l, r)))
    }

    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    // ---- reading types ----

    /// The type that `t` stands for: links of bound variables are followed (and shortened), and an application of a
    /// variable that is bound to a type name becomes that named type.
    pub fn prune(&mut self, t: TypeId) -> TypeId {
        if !matches!(self.nodes[t], Type::Var(Variable { link: Some(_), .. }) | Type::App(..)) {
            return t;
        }
        let Some(_level) = nest::enter() else { return t };
        match self.nodes[t] {
            Type::Var(Variable { link: Some(next), .. }) => {
                let end = self.prune(next);
                if end != next && self.is_bound(next) {
                    self.trail.push(Change::Link(t, Some(next)));
                    self.set_link(t, Some(end));
                }
                end
            }
            Type::App(f, x) => {
                let head = self.prune(f);
                match &self.nodes[head] {
                    Type::Con(d, args) => {
                        let applied = Type::Con(*d, args.iter().copied().chain([x]).collect());
                        self.add(applied)
                    }
                    _ if head == f => t,
                    _ => self.add(Type::App(head, x)),
                }
            }
            _ => t,
        }
    }

    /// The node that `t` stands for.
    pub fn view(&mut self, t: TypeId) -> Type {
        let t = self.prune(t);
        self.nodes[t].clone()
    }

    pub fn node(&self, t: TypeId) -> &Type {
        &self.nodes[t]
    }

    /// The end of the links of each bound variable.
    pub fn links(&self) -> HashMap<TypeId, TypeId> {
        let link = |t: TypeId| match &self.nodes[t] {
            Type::Var(v) => v.link,
            _ => None,
        };
        let end = |t: TypeId| std::iter::successors(link(t), |t| link(*t)).last().map(|end| (t, end));
        (0..self.nodes.len()).map(TypeId::from_index).filter_map(end).collect()
    }

    pub fn is_bound(&self, t: TypeId) -> bool {
        matches!(self.nodes[t], Type::Var(Variable { link: Some(_), .. }))
    }

    /// Whether `t` stands for a type variable, rigid ones not included.
    pub fn is_var(&mut self, t: TypeId) -> bool {
        matches!(self.view(t), Type::Var(_))
    }

    pub fn is_generic(&self, t: TypeId) -> bool {
        matches!(&self.nodes[t], Type::Var(v) if v.level == Level::GENERIC)
    }

    /// Whether `t` is a variable that belongs to the definition being checked.
    pub fn is_free_in_definition(&self, t: TypeId) -> bool {
        matches!(&self.nodes[t], Type::Var(v) if v.link.is_none() && v.level > Level::TOP && v.level != Level::GENERIC)
    }

    pub fn level_of(&self, v: TypeId) -> Level {
        self.variable(v).level
    }

    pub fn hint_of(&self, v: TypeId) -> Option<Name> {
        self.variable(v).hint.clone()
    }

    fn variable(&self, v: TypeId) -> &Variable {
        match &self.nodes[v] {
            Type::Var(v) => v,
            other => unreachable!("not a type variable: {other:?}"),
        }
    }

    fn variable_mut(&mut self, v: TypeId) -> &mut Variable {
        match &mut self.nodes[v] {
            Type::Var(v) => v,
            other => unreachable!("not a type variable: {other:?}"),
        }
    }

    /// The parameters and the result of a function type.
    pub fn split_function(&mut self, t: TypeId) -> (Vec<TypeId>, TypeId) {
        let mut params = Vec::new();
        let mut rest = self.prune(t);
        while let Type::Fun(a, b) = self.nodes[rest] {
            params.push(a);
            rest = self.prune(b);
        }
        (params, rest)
    }

    /// The effects of a row and its tail.
    pub fn split_row(&mut self, row: TypeId) -> (Vec<TypeId>, TypeId) {
        let mut effects = Vec::new();
        let mut rest = self.prune(row);
        while let Type::Row(l, r) = self.nodes[rest] {
            effects.push(l);
            rest = self.prune(r);
        }
        (effects, rest)
    }

    // ---- trying: changes that can be undone ----

    pub fn mark(&self) -> Mark {
        Mark { changes: self.trail.len(), next: self.nodes.next_id() }
    }

    /// Undoes the changes since `mark` and forgets the types made since: nothing may keep one of them.
    pub fn rollback(&mut self, mark: Mark) {
        for change in self.trail.split_off(mark.changes).into_iter().rev() {
            match change {
                Change::Link(v, old) => self.set_link(v, old),
                Change::Level(v, old) => self.variable_mut(v).level = old,
            }
        }
        self.nodes.truncate(mark.next);
    }

    /// The changes so far are final.
    pub fn commit(&mut self) {
        self.trail.clear();
    }

    fn set_link(&mut self, v: TypeId, link: Option<TypeId>) {
        self.variable_mut(v).link = link;
    }

    // ---- unification ----

    pub fn unify(&mut self, a: TypeId, b: TypeId) -> Unified {
        self.unify_in(&mut Pairs::new(), a, b)
    }

    /// `seen`: the pairs that are already unified or being unified.
    fn unify_in(&mut self, seen: &mut Pairs, a: TypeId, b: TypeId) -> Unified {
        let Some(_level) = nest::enter() else { return Err(Mismatch) };
        let (a, b) = (self.prune(a), self.prune(b));
        let (ta, tb) = (self.nodes[a].clone(), self.nodes[b].clone());
        if ta.is_composite() && tb.is_composite() && !seen.insert((a, b)) {
            return Ok(());
        }
        match (ta, tb) {
            (Type::Var(_), Type::Var(_)) if a == b => Ok(()),
            (Type::Var(_), _) => self.bind(a, b),
            (_, Type::Var(_)) => self.bind(b, a),
            (Type::Fun(a1, b1), Type::Fun(a2, b2)) | (Type::App(a1, b1), Type::App(a2, b2)) => {
                self.unify_in(seen, a1, a2)?;
                self.unify_in(seen, b1, b2)
            }
            (Type::Con(d1, xs), Type::Con(d2, ys)) => {
                if d1 != d2 || xs.len() != ys.len() {
                    return Err(Mismatch);
                }
                xs.iter().zip(ys.iter()).try_for_each(|(x, y)| self.unify_in(seen, *x, *y))
            }
            (Type::Rigid(_), Type::Rigid(_)) if a == b => Ok(()),
            (Type::App(f, x), Type::Con(d, args)) | (Type::Con(d, args), Type::App(f, x)) => {
                self.unify_applied(seen, f, x, d, &args)
            }
            (Type::EmptyRow, Type::EmptyRow) => Ok(()),
            (Type::Row(l, r), _) => self.unify_row(seen, l, r, b),
            (_, Type::Row(l, r)) => self.unify_row(seen, l, r, a),
            _ => Err(Mismatch),
        }
    }

    /// Binds the variable `v` to `t`, unless `v` occurs in `t`. The variables of `t` move to the level of `v`.
    fn bind(&mut self, v: TypeId, t: TypeId) -> Unified {
        let level = self.level_of(v);
        self.adjust(v, level, t, &mut HashSet::new())?;
        self.trail.push(Change::Link(v, None));
        self.set_link(v, Some(t));
        Ok(())
    }

    fn adjust(&mut self, v: TypeId, level: Level, t: TypeId, seen: &mut HashSet<TypeId>) -> Unified {
        let Some(_level) = nest::enter() else { return Err(Mismatch) };
        let t = self.prune(t);
        if t == v {
            return Err(Mismatch);
        }
        match &self.nodes[t] {
            Type::Var(u) if u.level > level => {
                self.trail.push(Change::Level(t, u.level));
                self.variable_mut(t).level = level;
                Ok(())
            }
            node if node.is_composite() && seen.insert(t) => {
                node.parts().into_iter().try_for_each(|p| self.adjust(v, level, p, seen))
            }
            _ => Ok(()),
        }
    }

    /// `f x` with `d args`: `x` is the last argument.
    fn unify_applied(&mut self, seen: &mut Pairs, f: TypeId, x: TypeId, d: DeclId, args: &[TypeId]) -> Unified {
        let (last, init) = args.split_last().ok_or(Mismatch)?;
        let head = self.con(d, init);
        self.unify_in(seen, f, head)?;
        self.unify_in(seen, x, *last)
    }

    /// The row of the effect `l` and the rest `r` with the row `other`. The order of effects does not matter: the
    /// effect is looked for in the other row, whose tail is extended if it is not there.
    fn unify_row(&mut self, seen: &mut Pairs, l: TypeId, r: TypeId, other: TypeId) -> Unified {
        let Type::Con(effect, _) = self.view(l) else { return Err(Mismatch) };
        let tail = self.split_row(r).1;
        let (l2, rest) = self.take_effect(effect, other)?;
        // both rows end in the same variable, which was just extended: the row would be infinite
        if self.is_bound(tail) {
            return Err(Mismatch);
        }
        self.unify_in(seen, l, l2)?;
        self.unify_in(seen, r, rest)
    }

    /// Splits a row into the given effect and the rest.
    fn take_effect(&mut self, effect: DeclId, row: TypeId) -> Result<(TypeId, TypeId), Mismatch> {
        let Some(_level) = nest::enter() else { return Err(Mismatch) };
        let row = self.prune(row);
        match self.nodes[row].clone() {
            Type::Row(l, rest) => {
                if matches!(self.view(l), Type::Con(d, _) if d == effect) {
                    return Ok((l, rest));
                }
                let (found, rest) = self.take_effect(effect, rest)?;
                Ok((found, self.add(Type::Row(l, rest))))
            }
            Type::Var(v) => {
                let args: Vec<_> = (0..self.decls[effect].arity).map(|_| self.fresh(v.level)).collect();
                let found = self.con(effect, &args);
                let rest = self.fresh_named(v.level, Some("r".into()));
                let extended = self.add(Type::Row(found, rest));
                self.bind(row, extended)?;
                Ok((found, rest))
            }
            _ => Err(Mismatch),
        }
    }

    /// Places a value of the type `actual` where `expected` is expected. A function cannot be placed at a sum type;
    /// a sum type value at a function type is checked by unfolding. The direction is reversed at arguments.
    pub fn unify_flow(&mut self, expected: TypeId, actual: TypeId) -> Unified {
        let Some(_level) = nest::enter() else { return Err(Mismatch) };
        match (self.view(expected), self.view(actual)) {
            (Type::Con(d, _), Type::Fun(..)) if self.decls[d].is_sum => Err(Mismatch),
            (Type::Fun(a1, b1), Type::Fun(a2, b2)) => {
                self.unify_flow(a2, a1)?;
                self.unify_flow(b1, b2)
            }
            (Type::Con(d1, xs), Type::Con(d2, ys)) if d1 == d2 && xs.len() == ys.len() => {
                xs.iter().zip(ys.iter()).try_for_each(|(x, y)| self.unify_flow(*x, *y))
            }
            _ => self.unify(expected, actual),
        }
    }

    /// Matches an annotation against the type of its definition. A sum type of the annotation can be defined by the
    /// function it unfolds to, whose result `r` is then rigid.
    pub fn unify_annotation(&mut self, expected: TypeId, actual: TypeId) -> Unified {
        let Some(_level) = nest::enter() else { return Err(Mismatch) };
        match (self.view(expected), self.view(actual)) {
            (Type::Fun(a1, b1), Type::Fun(a2, b2)) => {
                self.unify_flow(a2, a1)?;
                self.unify_annotation(b1, b2)
            }
            (Type::Con(d, args), Type::Fun(..)) if self.decls[d].is_sum => {
                let r = self.rigid(Some("r".into()));
                let unfolded = self.unfold_to(d, &args, r);
                self.unify_annotation(unfolded, actual)
            }
            (Type::Con(d1, xs), Type::Con(d2, ys)) if d1 == d2 && xs.len() == ys.len() => {
                xs.iter().zip(ys.iter()).try_for_each(|(x, y)| self.unify_annotation(*x, *y))
            }
            _ => self.unify(expected, actual),
        }
    }

    // ---- sum types ----

    /// The function that a sum type is at the head of an application, with a new result type.
    pub fn unfold(&mut self, d: DeclId, args: &[TypeId], level: Level) -> TypeId {
        let r = self.fresh_named(level, Some("r".into()));
        self.unfold_to(d, args, r)
    }

    fn unfold_to(&mut self, d: DeclId, args: &[TypeId], result: TypeId) -> TypeId {
        let arms: Vec<_> = self.fields_of(d, args).iter().map(|fields| self.functions(fields, result)).collect();
        self.functions(&arms, result)
    }

    /// The field types of each constructor of `d args`.
    pub fn fields_of(&mut self, d: DeclId, args: &[TypeId]) -> Vec<Vec<TypeId>> {
        let ctors = self.decls[d].ctors.clone();
        ctors.iter().map(|fields| fields.iter().map(|f| self.apply_params(*f, args)).collect()).collect()
    }

    /// The body of a type definition with its parameters replaced.
    pub fn apply_params(&mut self, t: TypeId, args: &[TypeId]) -> TypeId {
        let Some(_level) = nest::enter() else { return t };
        let t = self.prune(t);
        match self.nodes[t].clone() {
            Type::Param(i) => args[i],
            Type::Con(d, xs) if !xs.is_empty() => {
                let xs: Vec<_> = xs.iter().map(|x| self.apply_params(*x, args)).collect();
                self.con(d, &xs)
            }
            Type::Fun(a, b) => {
                let node = Type::Fun(self.apply_params(a, args), self.apply_params(b, args));
                self.add(node)
            }
            Type::App(a, b) => {
                let node = Type::App(self.apply_params(a, args), self.apply_params(b, args));
                self.add(node)
            }
            Type::Row(a, b) => {
                let node = Type::Row(self.apply_params(a, args), self.apply_params(b, args));
                self.add(node)
            }
            _ => t,
        }
    }

    // ---- walks ----

    /// Calls `f` with each variable and rigid variable of `t`, in the order they appear.
    fn each_leaf(&mut self, t: TypeId, f: &mut impl FnMut(&Self, TypeId)) {
        self.each_leaf_in(t, &mut HashSet::new(), f);
    }

    fn each_leaf_in(&mut self, t: TypeId, seen: &mut HashSet<TypeId>, f: &mut impl FnMut(&Self, TypeId)) {
        let Some(_level) = nest::enter() else { return };
        let t = self.prune(t);
        let node = &self.nodes[t];
        if node.is_composite() {
            if seen.insert(t) {
                for p in node.parts() {
                    self.each_leaf_in(p, seen, f);
                }
            }
        } else if matches!(node, Type::Var(_) | Type::Rigid(_)) && seen.insert(t) {
            f(self, t);
        }
    }

    /// The type variables of `t`, in the order they appear.
    pub fn free_vars(&mut self, t: TypeId) -> Vec<TypeId> {
        let mut vars = Vec::new();
        self.each_leaf(t, &mut |types, v| {
            if matches!(types.nodes[v], Type::Var(_)) {
                vars.push(v);
            }
        });
        vars
    }

    pub fn rigids(&mut self, t: TypeId) -> Vec<TypeId> {
        let mut rigids = Vec::new();
        self.each_leaf(t, &mut |types, v| {
            if matches!(types.nodes[v], Type::Rigid(_)) {
                rigids.push(v);
            }
        });
        rigids
    }

    /// The generalized variables of a scheme, in the order they appear. Like the Scala version, this does not look
    /// inside the effects of a row.
    pub fn generic_vars(&mut self, t: TypeId) -> Vec<TypeId> {
        let mut vars = Vec::new();
        self.generic_vars_in(t, &mut HashSet::new(), &mut vars);
        vars
    }

    fn generic_vars_in(&mut self, t: TypeId, seen: &mut HashSet<TypeId>, vars: &mut Vec<TypeId>) {
        let Some(_level) = nest::enter() else { return };
        let t = self.prune(t);
        if !seen.insert(t) {
            return;
        }
        match &self.nodes[t] {
            Type::Var(v) if v.level == Level::GENERIC => vars.push(t),
            Type::Row(..) => (),
            node => node.parts().into_iter().for_each(|p| self.generic_vars_in(p, seen, vars)),
        }
    }

    /// The holes (`_a`) of the declaration of a name with implementations.
    pub fn holes(&mut self, t: TypeId) -> Vec<TypeId> {
        let vars = self.generic_vars(t);
        vars.into_iter().filter(|v| self.is_hole(*v)).collect()
    }

    pub fn is_hole(&self, v: TypeId) -> bool {
        self.variable(v).hint.as_ref().is_some_and(|h| h.len() > 1 && h.starts_with('_'))
    }

    /// The variables deeper than `level` become the generalized variables of a scheme.
    pub fn generalize(&mut self, t: TypeId, level: Level) {
        for v in self.free_vars(t) {
            if self.level_of(v) > level {
                self.variable_mut(v).level = Level::GENERIC;
            }
        }
    }

    /// Ends a row in the empty row, for good.
    pub fn close(&mut self, tail: TypeId) {
        let empty = self.add(Type::EmptyRow);
        self.set_link(tail, Some(empty));
    }

    /// Copies a type, with the parts replaced for which `f` gives another type.
    pub fn copy(&mut self, t: TypeId, f: &mut impl FnMut(&mut Self, TypeId) -> Option<TypeId>) -> TypeId {
        self.copy_in(t, &mut HashMap::new(), f)
    }

    fn copy_in(
        &mut self,
        t: TypeId,
        done: &mut HashMap<TypeId, TypeId>,
        f: &mut impl FnMut(&mut Self, TypeId) -> Option<TypeId>,
    ) -> TypeId {
        let Some(_level) = nest::enter() else { return t };
        let t = self.prune(t);
        if let Some(other) = f(self, t) {
            return other;
        }
        let node = self.nodes[t].clone();
        if !node.is_composite() {
            return t;
        }
        if let Some(copy) = done.get(&t) {
            return *copy;
        }
        let node = match node {
            Type::Con(d, args) => Type::Con(d, args.iter().map(|a| self.copy_in(*a, done, f)).collect()),
            Type::Fun(a, b) => Type::Fun(self.copy_in(a, done, f), self.copy_in(b, done, f)),
            Type::App(a, b) => Type::App(self.copy_in(a, done, f), self.copy_in(b, done, f)),
            Type::Row(a, b) => Type::Row(self.copy_in(a, done, f), self.copy_in(b, done, f)),
            leaf => leaf,
        };
        let made = self.add(node);
        // an application may have become a named type
        let copy = self.prune(made);
        done.insert(t, copy);
        copy
    }

    /// Copies a type with some of its variables (or rigid variables) replaced.
    pub fn substitute(&mut self, t: TypeId, pairs: &[(TypeId, TypeId)]) -> TypeId {
        self.copy(t, &mut |_, v| pairs.iter().find(|(from, _)| *from == v).map(|(_, to)| *to))
    }

    // ---- comparing without binding ----

    pub fn same(&mut self, a: TypeId, b: TypeId) -> bool {
        self.equal_in(a, b, &mut Pairs::new(), &mut |x, y| x == y)
    }

    /// Whether two types differ only in the names of their variables.
    pub fn same_shape(&mut self, a: TypeId, b: TypeId) -> bool {
        let mut names: Vec<(TypeId, TypeId)> = Vec::new();
        self.equal_in(a, b, &mut Pairs::new(), &mut |x, y| match names.iter().find(|(x1, _)| *x1 == x) {
            Some((_, y1)) => *y1 == y,
            None if names.iter().any(|(_, y1)| *y1 == y) => false,
            None => {
                names.push((x, y));
                true
            }
        })
    }

    fn equal_in(
        &mut self,
        a: TypeId,
        b: TypeId,
        seen: &mut Pairs,
        same_var: &mut impl FnMut(TypeId, TypeId) -> bool,
    ) -> bool {
        let Some(_level) = nest::enter() else { return false };
        let (a, b) = (self.prune(a), self.prune(b));
        let (ta, tb) = (self.nodes[a].clone(), self.nodes[b].clone());
        if ta.is_composite() && tb.is_composite() && !seen.insert((a, b)) {
            return true;
        }
        match (&ta, &tb) {
            (Type::Var(_), Type::Var(_)) => same_var(a, b),
            (Type::Rigid(_), Type::Rigid(_)) => a == b,
            (Type::EmptyRow, Type::EmptyRow) => true,
            (Type::Con(d1, xs), Type::Con(d2, ys)) if d1 != d2 || xs.len() != ys.len() => false,
            (Type::Con(..), Type::Con(..))
            | (Type::Fun(..), Type::Fun(..))
            | (Type::App(..), Type::App(..))
            | (Type::Row(..), Type::Row(..)) => {
                ta.parts().into_iter().zip(tb.parts()).all(|(x, y)| self.equal_in(x, y, seen, same_var))
            }
            _ => false,
        }
    }

    /// The types as a list of nodes where equal parts are one node. Two lists are equal if the types are equal up to
    /// the names of their variables.
    pub fn shape(&mut self, roots: &[TypeId]) -> Vec<Shape> {
        let mut found = Shapes::default();
        let roots = roots.iter().map(|t| self.shape_in(*t, &mut found)).collect();
        found.list.push(Shape::Roots(roots));
        found.list
    }

    fn shape_in(&mut self, t: TypeId, found: &mut Shapes) -> usize {
        let Some(_level) = nest::enter() else { return 0 };
        let t = self.prune(t);
        if let Some(n) = found.seen.get(&t) {
            return *n;
        }
        let node = self.nodes[t].clone();
        let parts = node.parts().into_iter().map(|p| self.shape_in(p, found)).collect();
        let shape = match node {
            Type::Var(_) | Type::Rigid(_) => Shape::Var(found.list.len()),
            Type::Con(d, _) => Shape::Con(d, parts),
            Type::Fun(..) => Shape::Fun(parts),
            Type::App(..) => Shape::App(parts),
            Type::EmptyRow | Type::Row(..) => Shape::Row(parts),
            Type::Param(i) => Shape::Param(i),
        };
        let next = found.list.len();
        let n = *found.numbers.entry(shape.clone()).or_insert(next);
        if n == next {
            found.list.push(shape);
        }
        found.seen.insert(t, n);
        n
    }

    // ---- writing ----

    /// A type as it is written in a program. It is cut off after 400 nodes.
    pub fn show(&mut self, t: TypeId) -> String {
        self.show_with(t, &mut Names::default())
    }

    /// `show` for types that are in one message: a variable has the same name in all of them.
    pub fn show_with(&mut self, t: TypeId, names: &mut Names) -> String {
        Printer { types: self, names, budget: 400 }.show(t, Place::Top)
    }
}

/// The names that variables have in a message.
#[derive(Default)]
pub struct Names(HashMap<TypeId, String>);

/// Where a type is written: what needs parentheses.
#[derive(Clone, Copy, PartialEq, PartialOrd)]
enum Place {
    Top,
    LeftOfArrow,
    Argument,
}

struct Printer<'a> {
    types: &'a mut Types,
    names: &'a mut Names,
    budget: usize,
}

impl Printer<'_> {
    fn show(&mut self, t: TypeId, place: Place) -> String {
        let t = self.types.prune(t);
        let Some(_level) = nest::enter() else { return "...".to_string() };
        let node = self.types.nodes[t].clone();
        if self.budget == 0 && node.is_composite() {
            return "...".to_string();
        }
        self.budget = self.budget.saturating_sub(1);
        match node {
            Type::Var(v) => self.name(t, v.hint),
            Type::Rigid(name) => name.to_string(),
            Type::Param(i) => format!("%{}", i + 1),
            Type::Con(d, args) => {
                let name = self.types.decls[d].name.clone();
                if args.is_empty() {
                    return name.to_string();
                }
                let args: Vec<_> = match *args {
                    [row, a] if &*name == "Eff" => vec![self.effects(row), self.show(a, Place::Argument)],
                    _ => args.iter().map(|a| self.show(*a, Place::Argument)).collect(),
                };
                parens(format!("{name} {}", args.join(" ")), place >= Place::Argument)
            }
            Type::App(f, x) => {
                let s = format!("{} {}", self.show(f, Place::LeftOfArrow), self.show(x, Place::Argument));
                parens(s, place >= Place::Argument)
            }
            Type::Fun(a, b) => {
                let s = format!("{} -> {}", self.show(a, Place::LeftOfArrow), self.show(b, Place::Top));
                parens(s, place >= Place::LeftOfArrow)
            }
            Type::EmptyRow | Type::Row(..) => {
                let (effects, tail) = self.types.split_row(t);
                let mut items: Vec<_> = effects.into_iter().map(|l| self.show(l, Place::Argument)).collect();
                // Io first, the others by name
                items.sort_by_key(|s| (s != "Io", s.strip_prefix('(').unwrap_or(s).to_string()));
                if !matches!(self.types.nodes[tail], Type::EmptyRow) {
                    items.push(format!("..{}", self.show(tail, Place::Argument)));
                }
                format!("{{{}}}", items.join(" "))
            }
        }
    }

    /// The first argument of `Eff`.
    fn effects(&mut self, row: TypeId) -> String {
        match self.types.view(row) {
            Type::EmptyRow | Type::Row(..) => self.show(row, Place::Argument),
            _ => format!("{{..{}}}", self.show(row, Place::Argument)),
        }
    }

    /// The name of a variable: the one written in the source if it is free, or the next free letter.
    fn name(&mut self, v: TypeId, hint: Option<Name>) -> String {
        if let Some(name) = self.names.0.get(&v) {
            return name.clone();
        }
        let free = |name: &String| !self.names.0.values().any(|n| n == name);
        let hint = hint.map(|h| h.replace('#', ""));
        let name = hint
            .filter(|h| h.starts_with(|c: char| c.is_ascii_lowercase() || c == '_') && free(h))
            .or_else(|| letters().find(free))
            .unwrap_or_default();
        self.names.0.insert(v, name.clone());
        name
    }
}

/// a, b, ..., z, a1, b1, ...
fn letters() -> impl Iterator<Item = String> {
    (0..).flat_map(|round: usize| {
        ('a'..='z').map(move |c| if round == 0 { c.to_string() } else { format!("{c}{round}") })
    })
}

fn parens(s: String, yes: bool) -> String {
    if yes {
        format!("({s})")
    } else {
        s
    }
}
