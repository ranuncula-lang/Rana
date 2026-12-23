//! Simplifies the core before it is compiled, so that passing implementations (`<` on Num takes
//! `partial-compare @Num` and builds `Some order`) costs no more than calling the built-in.
//!
//! Every step keeps the meaning under call-by-need: work is never repeated (only functions and atoms are copied, and a
//! binding moves into its body only if it is used once and not under a lambda), a binding that is never used goes, and
//! a constructor with strict fields is never taken apart.
//!
//! - holes are replaced by the implementations that the checker chose;
//! - a call of a small global function that does not call itself is inlined, with new variables;
//! - `(\x. b) a` becomes `let x = a in b`, and `(let bs in f) a` becomes `let bs in f a`;
//! - a binding to an atom or to another variable is substituted;
//! - a match on a known constructor becomes its arm applied to the fields;
//! - a match on a match that only gives constants becomes one match.
//!
//! In the last step an arm can get several places. It stays one object there: each step here looks at equal arms of a
//! match once, and they are compiled once. So nested matches do not make the code larger.

use crate::check::arena::Id;
use crate::check::core::*;
use crate::check::state::CtorRef;
use crate::check::types::Name;
use crate::check::Checker;
use crate::diag::Pos;
use crate::nest;
use crate::stored::Library;
use std::collections::HashMap;
use std::rc::Rc;

/// The largest code (in nodes) that is inlined or copied.
const MAX_SIZE: usize = 40;
/// What a call of `simplify` counts for `nest::work`: with this, the largest code takes about 3 GB.
const SIMPLIFY_WORK: u64 = 25;
/// How often code that comes from inlining is inlined into again.
const MAX_DEPTH: usize = 4;
const ROUNDS: usize = 3;

/// What replaces variables.
type Subst = Rc<HashMap<LocalId, CoreRef>>;

pub struct Optimizer<'a> {
    checker: &'a Checker,
    /// the code of the prelude, already simplified
    prelude: &'a Library,
    /// the code of the globals without holes
    filled: HashMap<Name, CoreRef>,
    /// the globals that were asked for, with their code if it may be inlined
    inlinable: HashMap<Name, Option<CoreRef>>,
    /// the number of the last variable, as `Checker::locals`
    pub locals: usize,
}

impl<'a> Optimizer<'a> {
    pub fn new(checker: &'a Checker, prelude: &'a Library) -> Self {
        Optimizer { checker, prelude, filled: HashMap::new(), inlinable: HashMap::new(), locals: checker.locals }
    }

    /// The simplified code of a global. None if it has no code.
    pub fn global(&mut self, name: &Name) -> Option<CoreRef> {
        if let Some(code) = self.prelude.get(name) {
            return Some(code.clone());
        }
        let mut code = self.filled_code(name)?;
        for _ in 0..ROUNDS {
            code = self.simplify(&code, &Subst::default(), MAX_DEPTH);
        }
        Some(code)
    }

    fn filled_code(&mut self, name: &Name) -> Option<CoreRef> {
        if let Some(code) = self.filled.get(name) {
            return Some(code.clone());
        }
        let code = self.prelude.get(name).or_else(|| self.checker.slots.code.get(name))?;
        let code = self.fill(&code.clone());
        self.filled.insert(name.clone(), code.clone());
        Some(code)
    }

    /// The code of a small function that does not mention itself, or of a global that only names something else.
    fn inlinable_code(&mut self, name: &Name) -> Option<CoreRef> {
        if let Some(known) = self.inlinable.get(name) {
            return known.clone();
        }
        let code = self.filled_code(name).filter(|code| match &**code {
            Core::Lam(..) => size(code) <= MAX_SIZE && !mentions(code, name),
            Core::Global(other, _) => other != name,
            Core::Prim(..) | Core::Con(..) => true,
            _ => false,
        });
        self.inlinable.insert(name.clone(), code.clone());
        code
    }

    /// The constructor that the code stands for, if it is one.
    fn as_ctor(&self, code: &Core) -> Option<&CtorRef> {
        match code {
            Core::Con(name, _) => self.checker.ctors.get(name),
            Core::Global(slot, _) => match &**self.prelude.get(slot).or_else(|| self.checker.slots.code.get(slot))? {
                Core::Con(name, _) => self.checker.ctors.get(name),
                _ => None,
            },
            _ => None,
        }
    }

    fn new_local(&mut self) -> LocalId {
        self.locals += 1;
        LocalId::from_index(self.locals)
    }

    // ---- copies ----

    /// Replaces the holes. What fills one can be used in several places, so its variables are renamed.
    fn fill(&mut self, code: &CoreRef) -> CoreRef {
        let Some(_level) = nest::enter() else { return code.clone() };
        match &**code {
            Core::Hole(h) => match self.checker.holes[*h].clone() {
                Some(filling) => {
                    let filling = self.fill(&filling);
                    self.rename(&filling, &mut HashMap::new())
                }
                None => code.clone(),
            },
            _ => map_parts(code, |c| self.fill(c)),
        }
    }

    /// A copy with new variables.
    fn rename(&mut self, code: &CoreRef, names: &mut HashMap<LocalId, LocalId>) -> CoreRef {
        let Some(_level) = nest::enter() else { return code.clone() };
        let new_name = |o: &mut Self, names: &mut HashMap<_, _>, id: LocalId| {
            let new = o.new_local();
            names.insert(id, new);
            new
        };
        match &**code {
            Core::Local(id, pos) => match names.get(id) {
                Some(new) => Core::Local(*new, *pos).into(),
                None => code.clone(),
            },
            Core::Lam(params, body) => {
                let params = params.iter().map(|p| new_name(self, names, *p)).collect();
                Core::Lam(params, self.rename(body, names)).into()
            }
            Core::Let(bindings, body) => {
                let ids: Vec<_> = bindings.iter().map(|(id, _)| new_name(self, names, *id)).collect();
                let values = bindings.iter().map(|(_, value)| self.rename(value, names));
                let bindings = ids.into_iter().zip(values.collect::<Vec<_>>()).collect();
                Core::Let(bindings, self.rename(body, names)).into()
            }
            _ => map_parts(code, |c| self.rename(c, names)),
        }
    }

    // ---- the simplifier ----

    fn simplify(&mut self, code: &CoreRef, subst: &Subst, depth: usize) -> CoreRef {
        nest::work(SIMPLIFY_WORK);
        let Some(_level) = nest::enter() else { return code.clone() };
        match &**code {
            Core::Local(id, _) => subst.get(id).unwrap_or(code).clone(),
            Core::App(f, args, pos) => {
                let f = self.simplify(f, subst, depth);
                let args = args.iter().map(|a| self.simplify(a, subst, depth)).collect();
                self.apply(f, args, *pos, depth)
            }
            Core::Let(bindings, body) => self.bind(bindings, body, subst, depth),
            Core::Match(value, arms, pos) => {
                let value = self.simplify(value, subst, depth);
                let arms = map_arms(arms, |a| self.simplify(a, subst, depth));
                self.choose(value, arms, *pos, depth)
            }
            _ => map_parts(code, |c| self.simplify(c, subst, depth)),
        }
    }

    /// An application of simplified parts.
    fn apply(&mut self, f: CoreRef, mut args: Vec<CoreRef>, pos: Pos, depth: usize) -> CoreRef {
        let Some(_level) = nest::enter() else { return f };
        if args.is_empty() {
            return f;
        }
        match &*f {
            Core::App(g, first, _) => {
                let args = first.iter().cloned().chain(args).collect();
                self.apply(g.clone(), args, pos, depth)
            }
            Core::Global(name, _) if depth > 0 => match self.inlinable_code(name) {
                Some(code) => {
                    let copy = self.rename(&code, &mut HashMap::new());
                    self.apply(copy, args, pos, depth - 1)
                }
                None => Core::App(f, args, pos).into(),
            },
            Core::Lam(params, body) => {
                let given = params.len().min(args.len());
                let rest = args.split_off(given);
                let bindings: Vec<_> = params.iter().copied().zip(args).collect();
                let inner = match &params[given..] {
                    [] => body.clone(),
                    more => Core::Lam(more.to_vec(), body.clone()).into(),
                };
                let body = if rest.is_empty() { inner } else { Core::App(inner, rest, pos).into() };
                self.simplify(&Core::Let(bindings, body).into(), &Subst::default(), depth)
            }
            Core::Let(bindings, body) if !args.iter().any(|a| uses_any(a, bindings)) => {
                Core::Let(bindings.clone(), self.apply(body.clone(), args, pos, depth)).into()
            }
            _ => Core::App(f, args, pos).into(),
        }
    }

    fn bind(&mut self, bindings: &[(LocalId, CoreRef)], body: &CoreRef, subst: &Subst, depth: usize) -> CoreRef {
        let mut found = HashMap::new();
        let mut rest = Vec::new();
        for (id, value) in bindings {
            let value = self.simplify(value, subst, depth);
            let is_other_variable = matches!(&*value, Core::Local(v, _) if !bindings.iter().any(|(i, _)| i == v));
            if is_other_variable || is_atom(&value) {
                found.insert(*id, value);
            } else {
                rest.push((*id, value));
            }
        }
        if !found.is_empty() {
            rest.iter_mut().for_each(|(_, value)| *value = replace(value, &found));
        }
        let mut body = if found.is_empty() {
            self.simplify(body, subst, depth)
        } else {
            let mut subst = (**subst).clone();
            subst.extend(found);
            self.simplify(body, &subst.into(), depth)
        };
        // a binding used once, not under a lambda and not by the other bindings, moves into the body, if it is small or
        // there is one place for it; one that is used at most by itself goes
        while let Some((i, uses)) = movable(&rest, &body) {
            let (id, value) = rest.remove(i);
            if uses == 1 {
                let moved = replace(&body, &HashMap::from([(id, value)]));
                body = self.simplify(&moved, &Subst::default(), 0);
            }
        }
        if rest.is_empty() { body } else { Core::Let(rest, body).into() }
    }

    /// A match of simplified parts.
    fn choose(&mut self, value: CoreRef, arms: Vec<CoreRef>, pos: Pos, depth: usize) -> CoreRef {
        let Some(_level) = nest::enter() else { return value };
        if let Some(c) = self.as_ctor(&value) {
            if c.ctor().arity == 0 && c.index < arms.len() {
                return arms[c.index].clone();
            }
        }
        match &*value {
            Core::App(f, args, app_pos) => {
                let arm = self.as_ctor(f).filter(|c| {
                    let ctor = c.ctor();
                    args.len() == ctor.arity && !ctor.strict.contains(&true) && c.index < arms.len()
                });
                if let Some(index) = arm.map(|c| c.index) {
                    return self.apply(arms[index].clone(), args.clone(), *app_pos, depth);
                }
            }
            Core::Let(bindings, body) if !arms.iter().any(|a| uses_any(a, bindings)) => {
                return Core::Let(bindings.clone(), self.choose(body.clone(), arms, pos, depth)).into();
            }
            // the arms of the inner match are constants (`<` gives True or False for an order): the outer arms take
            // their places
            Core::Match(inner, inner_arms, inner_pos) => {
                let constant = |a: &CoreRef| self.as_ctor(a).filter(|c| c.ctor().arity == 0).map(|c| c.index);
                let indexes: Option<Vec<_>> =
                    inner_arms.iter().map(|a| constant(a).filter(|i| *i < arms.len())).collect();
                if let Some(indexes) = indexes {
                    let arms = indexes.iter().map(|i| arms[*i].clone()).collect();
                    return Core::Match(inner.clone(), arms, *inner_pos).into();
                }
            }
            _ => (),
        }
        Core::Match(value, arms, pos).into()
    }
}

/// The first binding that can move into the body or go, and how often the body uses it.
fn movable(bindings: &[(LocalId, CoreRef)], body: &Core) -> Option<(usize, usize)> {
    bindings.iter().enumerate().find_map(|(i, (id, value))| {
        let uses = uses_of(body, *id);
        // several arms can have a place for it (what a `case` does when a pattern does not match), but only one runs
        let moves = || uses_of(value, *id) == 0 && (size(value) <= MAX_SIZE || has_one_place(body, *id));
        let fits = uses == 0 || uses == 1 && moves();
        let in_others = || bindings.iter().any(|(other, v)| other != id && uses_of(v, *id) > 0);
        (fits && !in_others()).then_some((i, uses))
    })
}

/// The parts of the code. An arm that a match has in several places comes once.
fn parts(code: &Core) -> impl Iterator<Item = &CoreRef> {
    let (first, bindings, rest, arms): (_, &[(LocalId, CoreRef)], &[CoreRef], &[HandlerArm]) = match code {
        Core::Lam(_, body) => (Some(body), &[], &[], &[]),
        Core::App(f, args, _) => (Some(f), &[], args, &[]),
        Core::Match(value, arms, _) => (Some(value), &[], arms, &[]),
        Core::Let(bindings, body) => (Some(body), bindings, &[], &[]),
        Core::Handle(computation, arms, _) => (Some(computation), &[], &[], arms),
        _ => (None, &[], &[], &[]),
    };
    let bindings = bindings.iter().map(|(_, value)| value);
    let is_match = matches!(code, Core::Match(..));
    let rest = rest.iter().enumerate().filter(move |(i, part)| !is_match || place_before(rest, *i, part).is_none());
    let rest = rest.map(|(_, part)| part);
    first.into_iter().chain(bindings).chain(rest).chain(arms.iter().map(|a| &a.code))
}

/// Where a match has this arm already.
fn place_before(arms: &[CoreRef], i: usize, arm: &CoreRef) -> Option<usize> {
    arms[..i].iter().position(|a| Rc::ptr_eq(a, arm))
}

/// Replaces the arms of a match. One that has several places stays one object.
fn map_arms(arms: &[CoreRef], mut f: impl FnMut(&CoreRef) -> CoreRef) -> Vec<CoreRef> {
    let mut new: Vec<CoreRef> = Vec::with_capacity(arms.len());
    for (i, arm) in arms.iter().enumerate() {
        new.push(match place_before(arms, i, arm) {
            Some(k) => new[k].clone(),
            None => f(arm),
        });
    }
    new
}

/// The code with each part replaced. Code without parts stays the same object.
fn map_parts(code: &CoreRef, mut f: impl FnMut(&CoreRef) -> CoreRef) -> CoreRef {
    let new = match &**code {
        Core::Lam(params, body) => Core::Lam(params.clone(), f(body)),
        Core::App(g, args, pos) => {
            let g = f(g);
            Core::App(g, args.iter().map(f).collect(), *pos)
        }
        Core::Match(value, arms, pos) => {
            let value = f(value);
            Core::Match(value, map_arms(arms, f), *pos)
        }
        Core::Let(bindings, body) => {
            let bindings = bindings.iter().map(|(id, value)| (*id, f(value))).collect();
            Core::Let(bindings, f(body))
        }
        Core::Handle(computation, arms, pos) => {
            let computation = f(computation);
            let arm = |a: &HandlerArm| HandlerArm { key: a.key.clone(), code: f(&a.code), wrap: a.wrap };
            Core::Handle(computation, arms.iter().map(arm).collect(), *pos)
        }
        _ => return code.clone(),
    };
    new.into()
}

/// The number of nodes, up to a bit more than `MAX_SIZE`.
fn size(code: &Core) -> usize {
    fn count(code: &Core, n: &mut usize) {
        if *n <= MAX_SIZE {
            *n += 1;
            parts(code).for_each(|p| count(p, n)); // at most MAX_SIZE levels
        }
    }
    let mut n = 0;
    count(code, &mut n);
    n
}

/// Whether the global `name` is in the code.
fn mentions(code: &Core, name: &Name) -> bool {
    let Some(_level) = nest::enter() else { return true };
    matches!(code, Core::Global(g, _) if g == name) || parts(code).any(|p| mentions(p, name))
}

fn uses_any(code: &Core, bindings: &[(LocalId, CoreRef)]) -> bool {
    let Some(_level) = nest::enter() else { return true };
    match code {
        Core::Local(id, _) => bindings.iter().any(|(b, _)| b == id),
        _ => parts(code).any(|p| uses_any(p, bindings)),
    }
}

fn is_atom(code: &Core) -> bool {
    matches!(code, Core::Global(..) | Core::Lit(_) | Core::Prim(..) | Core::Con(..) | Core::Perform(..))
}

/// How often the variable is used: 0, 1, or 2 for more. A use under a lambda or in a handler counts as 2.
fn uses_of(code: &Core, id: LocalId) -> usize {
    fn count(code: &Core, id: LocalId, under: bool, n: &mut usize) {
        if *n >= 2 {
            return;
        }
        let Some(_level) = nest::enter() else { return };
        match code {
            Core::Local(i, _) if *i == id => *n += if under { 2 } else { 1 },
            Core::Lam(_, body) => count(body, id, true, n),
            Core::Let(bindings, body) => {
                bindings.iter().for_each(|(_, value)| count(value, id, true, n));
                count(body, id, under, n);
            }
            Core::Match(value, arms, _) => {
                count(value, id, under, n);
                // one arm runs, and a lambda there is applied to the fields once
                let in_arm = |(i, arm): (usize, &CoreRef)| {
                    let mut n = 0;
                    if place_before(arms, i, arm).is_some() {
                        return n;
                    }
                    match &**arm {
                        Core::Lam(_, body) => count(body, id, under, &mut n),
                        _ => count(arm, id, under, &mut n),
                    }
                    n
                };
                *n += arms.iter().enumerate().map(in_arm).max().unwrap_or(0);
            }
            Core::Handle(..) => parts(code).for_each(|p| count(p, id, true, n)),
            _ => parts(code).for_each(|p| count(p, id, under, n)),
        }
    }
    let mut n = 0;
    count(code, id, false, &mut n);
    n
}

/// Whether the variable, which is used, is written only once.
fn has_one_place(code: &Core, id: LocalId) -> bool {
    fn count(code: &Core, id: LocalId, n: &mut usize) {
        let Some(_level) = nest::enter() else { return };
        match code {
            Core::Local(i, _) if *i == id => *n += 1,
            _ if *n < 2 => parts(code).for_each(|p| count(p, id, n)),
            _ => (),
        }
    }
    let mut n = 0;
    count(code, id, &mut n);
    n == 1
}

/// Replaces variables, without simplifying.
fn replace(code: &CoreRef, subst: &HashMap<LocalId, CoreRef>) -> CoreRef {
    let Some(_level) = nest::enter() else { return code.clone() };
    match &**code {
        Core::Local(id, _) => subst.get(id).unwrap_or(code).clone(),
        _ => map_parts(code, |c| replace(c, subst)),
    }
}
