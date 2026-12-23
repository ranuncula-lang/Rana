//! Which definitions use which: the names in an expression, and the groups of definitions that use each other.

use super::names::*;
use super::state::*;
use super::tree::*;
use super::types::Name;
use crate::nest;

/// The names in an expression that are not bound inside it, the last one first.
pub fn free_names(e: &Expr) -> Vec<Name> {
    names(e, true)
}

/// The names in an expression without those in a `handle`, which is a computation: a definition can use itself there.
pub fn names_outside_handles(e: &Expr) -> Vec<Name> {
    names(e, false)
}

fn names(e: &Expr, in_handles: bool) -> Vec<Name> {
    let mut walk = Walk { in_handles, bound: Vec::new(), found: Vec::new() };
    walk.expr(e);
    walk.found.reverse();
    walk.found
}

struct Walk {
    in_handles: bool,
    bound: Vec<Name>,
    found: Vec<Name>,
}

impl Walk {
    fn expr(&mut self, e: &Expr) {
        let Some(_level) = nest::enter() else { return };
        match &e.kind {
            ExprKind::Var(n) => {
                let inserted = after(PRELUDE, n).or_else(|| after("#extern:", n)).is_some();
                let special = &**n == "_" || &**n == "#coerce" || &**n == "#coerce-list" || parameter_number(n).is_some();
                if !inserted && !special && !self.bound.contains(n) {
                    self.found.push(n.clone());
                }
            }
            ExprKind::App(f, args) => {
                self.expr(f);
                args.iter().for_each(|a| self.expr(a));
            }
            ExprKind::Lambda(_, body) | ExprKind::CaseLambda(_, body) | ExprKind::At(body, _) => self.expr(body),
            ExprKind::Bind(n, value, body) => self.inside([n.clone()], |w| {
                w.expr(value);
                w.expr(body);
            }),
            ExprKind::Block(defs, body) => self.inside(defs.iter().map(|d| d.name.clone()), |w| {
                w.expr(body);
                defs.iter().for_each(|d| w.expr(&d.value));
            }),
            ExprKind::Sugar(_, items) => {
                for (item, is_field) in items {
                    match &item.kind {
                        ExprKind::App(_, args) if *is_field => args.iter().for_each(|a| self.expr(a)),
                        _ => self.expr(item),
                    }
                }
            }
            ExprKind::Case(value, arms) => {
                self.expr(value);
                for arm in arms {
                    self.inside(pattern_names(&arm.patterns), |w| {
                        arm.guard.iter().for_each(|g| w.expr(g));
                        w.expr(&arm.body);
                    });
                }
            }
            ExprKind::Destructure(pattern, value, body) => {
                self.expr(value);
                self.inside(pattern_names(std::slice::from_ref(pattern)), |w| w.expr(body));
            }
            ExprKind::Handle(computation, arms) if self.in_handles => {
                self.expr(computation);
                arms.iter().for_each(|a| self.expr(&a.function));
            }
            ExprKind::Lit(_) | ExprKind::Handle(..) => (),
        }
    }

    fn inside(&mut self, names: impl IntoIterator<Item = Name>, walk: impl FnOnce(&mut Self)) {
        let outside = self.bound.len();
        self.bound.extend(names);
        walk(self);
        self.bound.truncate(outside);
    }
}

fn pattern_names(patterns: &[Pattern]) -> Vec<Name> {
    let mut names = Vec::new();
    patterns.iter().for_each(|p| p.add_names(&mut names));
    names
}

/// A binding on a cycle must have a right side that is a value already: a lambda, an application of a constructor or
/// a list literal.
pub fn check_cycle(name: &Name, value: &Expr, pos: Pos) -> Checked<()> {
    let is_value = match &value.kind {
        ExprKind::Lambda(..) | ExprKind::CaseLambda(..) => true,
        ExprKind::App(f, _) if f.as_var().is_some_and(|n| makes_value(n)) => true,
        // names bound by a destructuring: the error is that of the right side of the destructuring
        _ => names_outside_handles(value).iter().any(|n| after("#d", n).is_some()),
    };
    match is_value {
        true => Ok(()),
        false if name.starts_with('#') => fail("E0531", pos, r"the right side of this destructuring refers to the names it binds, directly or through other bindings (only a right side starting with `\`, a constructor application or a list literal can refer to itself)"),
        false => fail("E0530", pos, format!(r"`{name}` refers to itself, directly or through other bindings, but its right side does not start with `\`, a constructor application or a list literal")),
    }
}

fn makes_value(function: &str) -> bool {
    is_capitalized(last_part(shown(function))) || function == "#prelude.#List.concat"
}

/// The groups of nodes `0..count` that reach each other, each after the groups it uses (Tarjan's algorithm).
pub fn groups(count: usize, uses: impl Fn(usize) -> Vec<usize>) -> Vec<Vec<usize>> {
    let uses: Vec<_> = (0..count).map(uses).collect();
    let mut search = Search { uses, order: vec![None; count], low: vec![0; count], stack: Vec::new(), found: Vec::new(), next: 0 };
    for node in 0..count {
        if search.order[node].is_none() {
            search.visit(node);
        }
    }
    search.found
}

/// Whether a group from `groups` is a cycle.
pub fn is_cycle(group: &[usize], uses: impl Fn(usize) -> Vec<usize>) -> bool {
    match group {
        [node] => uses(*node).contains(node),
        _ => true,
    }
}

struct Search {
    uses: Vec<Vec<usize>>,
    order: Vec<Option<usize>>,
    /// the first node of the stack that a node reaches
    low: Vec<usize>,
    stack: Vec<usize>,
    found: Vec<Vec<usize>>,
    next: usize,
}

impl Search {
    fn visit(&mut self, node: usize) {
        let Some(_level) = nest::enter() else { return };
        let order = self.next;
        self.next += 1;
        self.order[node] = Some(order);
        self.low[node] = order;
        let start = self.stack.len();
        self.stack.push(node);
        for used in std::mem::take(&mut self.uses[node]) {
            match self.order[used] {
                None => {
                    self.visit(used);
                    self.low[node] = self.low[node].min(self.low[used]);
                }
                Some(o) if self.stack.contains(&used) => self.low[node] = self.low[node].min(o),
                Some(_) => (),
            }
        }
        if self.low[node] == order {
            self.found.push(self.stack.split_off(start));
        }
    }
}
