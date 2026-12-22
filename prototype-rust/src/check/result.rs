//! Writes what the checker found as text, as `rana.DumpCheck` of the Scala version does (which describes the format),
//! so that the two can be compared.

use super::core::*;
use super::names::full_name;
use super::program::Outcome;
use super::state::*;
use super::tree::Pos;
use super::types::*;
use crate::diag::Error;
use std::collections::{HashMap, HashSet};
use std::fmt::Write;

pub const FORMAT: usize = 2;

/// A type with more nodes than this is written as a graph.
const TREE_LIMIT: usize = 1000;

impl Checker {
    /// What was found beyond the first `slots_before` slots (those of the prelude).
    pub fn result_text(&mut self, slots_before: usize, outcome: Option<&Outcome>) -> String {
        let mut out = format!("rana-check-result {FORMAT}\n");
        let mut groups = Vec::new();
        self.write_values(&mut out, outcome.is_none(), None, &mut groups);
        self.write_space(&mut out, self.root, &mut groups);
        let new_slots: Vec<_> = self.slots.order[slots_before..].to_vec();
        let is_new: HashSet<_> = new_slots.iter().cloned().collect();
        for g in groups {
            let Group { name, impls, .. } = self.groups[g].clone();
            for i in impls {
                let Implementation { slot, scheme, .. } = self.impls[i].clone();
                if is_new.contains(&slot) {
                    let scheme = self.scheme_text(&scheme);
                    line(&mut out, &["impl", &name, &slot, &scheme]);
                }
            }
        }
        for slot in &new_slots {
            let mut text = CoreText { checker: self, locals: HashMap::new(), source: "", out: String::new() };
            match self.slots.code.get(slot) {
                Some(code) => text.write(code),
                None => text.out.push_str("none"),
            }
            line(&mut out, &["code", slot, &text.out]);
        }
        if let Some(outcome) = outcome {
            outcome.entry.iter().for_each(|slot| line(&mut out, &["entry", slot]));
            outcome.inspect.iter().for_each(|slot| line(&mut out, &["inspect", slot]));
            if outcome.is_server {
                line(&mut out, &["server"]);
            }
            outcome.tests.iter().for_each(|(name, slot)| line(&mut out, &["test", name, slot]));
            outcome.report.iter().for_each(|(name, text)| line(&mut out, &["report", name, text]));
            self.write_warnings(&mut out);
        }
        out
    }

    pub fn error_text(&self, e: &Error) -> String {
        let mut out = format!("rana-check-result {FORMAT}\n");
        self.write_message(&mut out, &["error", e.code, e.kind.text()], &e.msg, e.pos);
        e.notes.iter().for_each(|n| self.write_message(&mut out, &["note"], &n.msg, Some(n.pos)));
        self.write_warnings(&mut out);
        out
    }

    fn write_warnings(&self, out: &mut String) {
        self.warnings.iter().for_each(|w| self.write_message(out, &["warning", w.code], &w.msg, Some(w.pos)));
    }

    fn write_message(&self, out: &mut String, fields: &[&str], msg: &str, pos: Option<Pos>) {
        let msg = msg.replace('\\', "\\\\").replace('\t', "\\t").replace('\n', "\\n");
        let mut fields = fields.to_vec();
        fields.push(&msg);
        let place = pos.map(|p| (&self.sources[p.source], p.offset.to_string()));
        if let Some((source, offset)) = &place {
            fields.extend([&***source, offset]);
        }
        line(out, &fields);
    }

    fn write_space(&mut self, out: &mut String, space: SpaceId, groups: &mut Vec<GroupId>) {
        self.write_values(out, true, Some(space), groups);
        for (_, child) in self.spaces[space].children.clone() {
            self.write_space(out, child, groups);
        }
    }

    /// The values of a namespace, or of the prelude. Adds the groups among them.
    fn write_values(&mut self, out: &mut String, write: bool, space: Option<SpaceId>, groups: &mut Vec<GroupId>) {
        let (path, values) = match space {
            Some(s) => (self.spaces[s].path.clone(), &self.spaces[s].values),
            None => (Vec::new(), &self.values),
        };
        let mut values: Vec<_> = values.iter().map(|(n, e)| (n.clone(), e.clone())).collect();
        values.sort_by(|(a, _), (b, _)| a.cmp(b));
        for (name, entry) in values {
            let name = full_name(&path, &name);
            let fields = match entry {
                Entry::Def(def) if write => vec!["def".into(), name, def.slot.clone(), self.scheme_text(&def.scheme).into()],
                Entry::Group(g) => {
                    groups.push(g);
                    let ty = TypeText::new(&mut self.types).write(self.groups[g].ty);
                    vec!["group".into(), name, ty.into()]
                }
                Entry::Def(_) => continue,
                _ => vec!["undecided".into(), name],
            };
            if write {
                line(out, &fields.iter().map(|f| &**f).collect::<Vec<_>>());
            }
        }
    }

    fn scheme_text(&mut self, scheme: &Scheme) -> String {
        let mut text = TypeText::new(&mut self.types);
        let mut out = text.write(scheme.ty);
        for (g, ty) in &scheme.needs {
            let ty = text.write(*ty);
            write!(out, "\t{}: {ty}", self.groups[*g].name).expect("a text");
        }
        out
    }
}

fn line(out: &mut String, fields: &[&str]) {
    out.push_str(&fields.join("\t"));
    out.push('\n');
}

/// Writes types. The variables are numbered across all types that one `TypeText` writes.
struct TypeText<'a> {
    types: &'a mut Types,
    vars: HashMap<TypeId, usize>,
}

impl<'a> TypeText<'a> {
    fn new(types: &'a mut Types) -> Self {
        TypeText { types, vars: HashMap::new() }
    }

    fn write(&mut self, t: TypeId) -> String {
        let mut out = String::new();
        if self.size(t, &mut HashMap::new()) <= TREE_LIMIT {
            self.tree(t, &mut out);
        } else {
            self.graph(t, &mut HashMap::new(), &mut HashMap::new(), &mut out);
        }
        out
    }

    /// The nodes of the type as a tree, up to a bit more than the limit.
    fn size(&mut self, t: TypeId, done: &mut HashMap<TypeId, usize>) -> usize {
        let t = self.types.prune(t);
        if let Some(n) = done.get(&t) {
            return *n;
        }
        let parts = self.types.view(t).parts();
        let n = parts.into_iter().fold(1, |n, p| (n + self.size(p, done)).min(TREE_LIMIT + 1));
        done.insert(t, n);
        n
    }

    fn head(&mut self, t: TypeId) -> (String, Vec<TypeId>) {
        let t = self.types.prune(t);
        let node = self.types.view(t);
        let head = match &node {
            Type::Var(v) => {
                let next = self.vars.len();
                let number = self.vars.entry(t).or_insert(next);
                format!("{}{number}", if v.level == Level::GENERIC { "'" } else { "?" })
            }
            Type::Rigid(name) => format!("!{name}"),
            Type::Con(d, _) => self.types.decls[*d].name.to_string(),
            Type::Fun(..) => "->".to_string(),
            Type::Param(i) => format!("%{}", i + 1),
            Type::App(..) => "@".to_string(),
            Type::EmptyRow => "{}".to_string(),
            Type::Row(..) => "row".to_string(),
        };
        (head, node.parts())
    }

    fn tree(&mut self, t: TypeId, out: &mut String) {
        let (head, parts) = self.head(t);
        if parts.is_empty() {
            out.push_str(&head);
            return;
        }
        out.push('(');
        out.push_str(&head);
        for p in parts {
            out.push(' ');
            self.tree(p, out);
        }
        out.push(')');
    }

    /// `0=...;1=...;`: equal parts are written once.
    fn graph(
        &mut self,
        t: TypeId,
        seen: &mut HashMap<TypeId, usize>,
        numbers: &mut HashMap<String, usize>,
        out: &mut String,
    ) -> usize {
        let t = self.types.prune(t);
        if let Some(n) = seen.get(&t) {
            return *n;
        }
        let (mut key, parts) = self.head(t);
        for p in parts {
            let n = self.graph(p, seen, numbers, out);
            write!(key, " {n}").expect("a text");
        }
        let next = numbers.len();
        let n = *numbers.entry(key.clone()).or_insert_with(|| {
            write!(out, "{next}={key};").expect("a text");
            next
        });
        seen.insert(t, n);
        n
    }
}

/// Writes code. The local variables are numbered in the order they appear.
struct CoreText<'a> {
    checker: &'a Checker,
    locals: HashMap<LocalId, usize>,
    /// the source of the last place that was written
    source: &'a str,
    out: String,
}

impl<'a> CoreText<'a> {
    fn write(&mut self, c: &Core) {
        match c {
            Core::Hole(h) => match &self.checker.holes[*h] {
                Some(code) => self.write(code),
                None => self.out.push_str("none"),
            },
            Core::Local(id, pos) => {
                self.local(*id);
                self.place(*pos);
            }
            Core::Global(slot, pos) => self.named_at("global", slot, *pos),
            Core::Prim(name, pos) => self.named_at("prim", name, *pos),
            Core::Con(name, pos) => self.named_at("con", name, *pos),
            Core::Lit(Literal::Num(n)) => self.push(&["(num ", n, ")"]),
            Core::Lit(Literal::Float(bits)) => self.push(&["(float ", &format!("{bits:x}"), ")"]),
            Core::Lit(Literal::Text(s)) => self.named("text", s),
            Core::Lam(params, body) => {
                self.push(&["(fn ("]);
                for p in params {
                    self.push(&[" "]);
                    self.local(*p);
                }
                self.push(&[" ) "]);
                self.write(body);
                self.push(&[")"]);
            }
            Core::App(f, args, pos) => self.form("(app ", f, args, *pos),
            Core::Match(value, arms, pos) => self.form("(match ", value, arms, *pos),
            Core::Let(bindings, body) => {
                self.push(&["(let ("]);
                for (id, value) in bindings {
                    self.push(&[" ("]);
                    self.local(*id);
                    self.push(&[" "]);
                    self.write(value);
                    self.push(&[")"]);
                }
                self.push(&[" ) "]);
                self.write(body);
                self.push(&[")"]);
            }
            Core::Handle(computation, arms, pos) => {
                self.push(&["(handle "]);
                self.write(computation);
                for arm in arms {
                    self.push(&[" ("]);
                    self.quote(&arm.key);
                    self.push(&[if arm.wrap { " wrap " } else { " " }]);
                    self.write(&arm.code);
                    self.push(&[")"]);
                }
                self.push(&[")"]);
                self.place(*pos);
            }
            Core::Perform(key, arity) => {
                self.push(&["(perform "]);
                self.quote(key);
                self.push(&[" ", &arity.to_string(), ")"]);
            }
        }
    }

    fn push(&mut self, parts: &[&str]) {
        parts.iter().for_each(|p| self.out.push_str(p));
    }

    fn form(&mut self, start: &str, head: &Core, rest: &[CoreRef], pos: Pos) {
        self.push(&[start]);
        self.write(head);
        for c in rest {
            self.push(&[" "]);
            self.write(c);
        }
        self.push(&[")"]);
        self.place(pos);
    }

    /// `@OFFSET`, or `@SOURCE:OFFSET` if the last place was in another source.
    fn place(&mut self, pos: Pos) {
        let source: &'a str = &self.checker.sources[pos.source];
        self.push(&["@"]);
        if source != self.source {
            self.source = source;
            self.push(&[source, ":"]);
        }
        self.push(&[&pos.offset.to_string()]);
    }

    fn named_at(&mut self, what: &str, name: &str, pos: Pos) {
        self.named(what, name);
        self.place(pos);
    }

    fn named(&mut self, what: &str, name: &str) {
        self.push(&["(", what, " "]);
        self.quote(name);
        self.push(&[")"]);
    }

    fn local(&mut self, id: LocalId) {
        let next = self.locals.len();
        let n = *self.locals.entry(id).or_insert(next);
        self.push(&["x", &n.to_string()]);
    }

    fn quote(&mut self, s: &str) {
        self.out.push('"');
        for c in s.chars() {
            match c {
                '"' => self.out.push_str("\\\""),
                '\\' => self.out.push_str("\\\\"),
                '\n' => self.out.push_str("\\n"),
                '\t' => self.out.push_str("\\t"),
                '\r' => self.out.push_str("\\r"),
                c => self.out.push(c),
            }
        }
        self.out.push('"');
    }
}
