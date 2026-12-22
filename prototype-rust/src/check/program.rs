//! The check of a program: its namespaces, then its definitions, then its entry.

use super::annotate::{is_sum, type_params, Alias, AliasState, NamedType};
use super::core::*;
use super::define::{Annotated, Plain};
use super::depend::{check_cycle, free_names, groups, is_cycle};
use super::names::*;
use super::select::Deferrable;
use super::state::*;
use super::tree::*;
use super::types::*;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

/// What the checker finds besides types and code.
#[derive(Default)]
pub struct Outcome {
    /// the slot of the entry
    pub entry: Option<Name>,
    /// the slot of the text that shows an entry that is not a computation
    pub inspect: Option<Name>,
    /// whether the entry handles the requests of a server
    pub is_server: bool,
    /// the definitions of type Test: name and slot
    pub tests: Vec<(Name, Name)>,
}

/// The definitions of a program that have code, in the order they are written.
struct Definitions {
    all: Vec<Definition>,
    implementations: Vec<UserImplementation>,
}

struct Definition {
    /// name, right side (expanded), slot and place
    plain: Plain,
    /// made from a type definition: it is not a test
    generated: bool,
    annotation: Option<(Rc<Scheme>, Vec<Where>)>,
}

struct UserImplementation {
    id: ImplId,
    group: GroupId,
    value: ExprRef,
    space: SpaceId,
    /// kept only if every field can be compared
    conditional: bool,
}

/// The rounds of the check of the definitions, at most.
const MAX_ROUNDS: usize = 30;

impl Checker {
    pub fn check_program(&mut self, mut tree: Tree) -> Checked<Outcome> {
        self.add_declarations(&mut tree);
        let mut spaces = Vec::new();
        for ns in &tree.namespaces {
            self.add_space(self.root, ns, &mut spaces)?;
        }
        self.define_types(&spaces)?;
        let mut found = self.collect(&spaces)?;
        self.drop_incomparable(&mut found.implementations);
        self.check_definitions(&found)?;
        self.check_value_cycles(&found.all)?;

        let mut outcome = Outcome { tests: self.tests(&found.all), ..Outcome::default() };
        match &tree.entry {
            Some((name, pos)) => self.check_entry(name, *pos, &found.all, &mut outcome)?,
            None if tree.needs_entry => return Err(CheckError { code: "E0457", pos: None }),
            None => (),
        }
        self.space = None;
        Ok(outcome)
    }

    // ---- namespaces ----

    fn add_space<'a>(
        &mut self,
        parent: SpaceId,
        ns: &'a Namespace,
        found: &mut Vec<(SpaceId, &'a [Item])>,
    ) -> Checked<()> {
        if self.spaces[parent].child(&ns.name).is_some() {
            return fail("E0454", ns.pos);
        }
        let mut space = Space::new(ns.path.clone(), Some(parent));
        for item in &ns.items {
            if matches!(item.kind, ItemKind::Def { .. } | ItemKind::Declaration(_)) {
                space.declared.insert(item.name.clone());
            }
        }
        let id = self.spaces.add(space);
        self.spaces[parent].children.push((ns.name.clone(), id));
        found.push((id, &ns.items));
        for item in &ns.items {
            if let ItemKind::Namespace(inner) = &item.kind {
                self.add_space(id, inner, found)?;
            }
        }
        Ok(())
    }

    /// Types see each other in any order: the names come first, then the declarations of names with implementations,
    /// then the fields of the sum types and the aliases.
    fn define_types(&mut self, spaces: &[(SpaceId, &[Item])]) -> Checked<()> {
        let mut sums = Vec::new();
        let mut aliases = Vec::new();
        for (space, items) in spaces {
            for item in *items {
                let full = full_name(&self.spaces[*space].path, &item.name);
                let named = match &item.kind {
                    ItemKind::Type(value) => {
                        let (params, body) = type_params(value);
                        if is_sum(&body) {
                            let d = self.new_decl(full, params, true);
                            sums.push((*space, d, params, body));
                            NamedType::Known(TypeDef::Decl(d))
                        } else {
                            let pos = body.pos;
                            let alias = Alias { params, body, space: *space, state: AliasState::Unread };
                            let id = self.aliases.add(alias);
                            aliases.push((id, pos));
                            NamedType::Alias(id)
                        }
                    }
                    ItemKind::Effect(arity) => NamedType::Known(self.new_effect(full, *arity)),
                    _ => continue,
                };
                if self.spaces[*space].types.insert(item.name.clone(), named).is_some() {
                    return fail("E0419", item.pos);
                }
            }
        }
        for (space, items) in spaces {
            self.space = Some(*space);
            for item in *items {
                let ItemKind::Declaration(ty) = &item.kind else { continue };
                if self.spaces[*space].values.contains_key(&item.name) {
                    return fail("E0507", item.pos);
                }
                let ty = self.declaration(ty, item.pos)?;
                if let Some(Entry::Group(outer)) = self.outer_value(*space, &item.name) {
                    if self.types.same_shape(self.groups[outer].ty, ty) {
                        return fail("E0476", item.pos);
                    }
                }
                let name = full_name(&self.spaces[*space].path, &item.name);
                let group = self.groups.add(Group { name, ty, impls: Vec::new() });
                self.set_value(Some(*space), &item.name, Entry::Group(group));
            }
        }
        for (space, d, params, body) in sums {
            self.space = Some(space);
            self.define_ctors(d, params, &body)?;
        }
        for (id, pos) in aliases {
            self.read_alias(id, pos)?;
        }
        Ok(())
    }

    /// What a name refers to outside a namespace.
    fn outer_value(&self, space: SpaceId, name: &str) -> Option<Entry> {
        let mut around = self.spaces[space].parent;
        while let Some(s) = around.filter(|s| *s != self.root) {
            if let Some(e) = self.spaces[s].values.get(name) {
                return Some(e.clone());
            }
            around = self.spaces[s].parent;
        }
        self.values.get(name).cloned()
    }

    // ---- definitions and implementations ----

    /// Reads the annotations and the types of the implementations, and expands the right sides.
    fn collect(&mut self, spaces: &[(SpaceId, &[Item])]) -> Checked<Definitions> {
        let mut found = Definitions { all: Vec::new(), implementations: Vec::new() };
        for (space, items) in spaces {
            self.space = Some(*space);
            let mut annotations = HashMap::new();
            let mut defined = HashSet::new();
            for item in *items {
                match &item.kind {
                    ItemKind::Annotation { ty, needs } => {
                        let scheme = Scheme { ty: self.annotation(ty)?, needs: Vec::new() };
                        if annotations.insert(&item.name, (Rc::new(scheme), needs, item.pos)).is_some() {
                            return fail("E0440", item.pos);
                        }
                    }
                    ItemKind::Def { .. } => {
                        if matches!(self.spaces[*space].values.get(&item.name), Some(Entry::Group(_))) {
                            return fail("E0505", item.pos);
                        }
                        if !defined.insert(&item.name) {
                            return fail("E0453", item.pos);
                        }
                    }
                    _ => (),
                }
            }
            if let Some((_, (_, _, pos))) = annotations.iter().find(|(n, _)| !defined.contains(*n)) {
                return fail("E0451", *pos);
            }
            for item in *items {
                match &item.kind {
                    ItemKind::Implementation { ty, value, conditional, .. } => {
                        let implementation = self.collect_implementation(*space, item, ty, value, *conditional)?;
                        found.implementations.push(implementation);
                    }
                    ItemKind::Def { value, generated } => {
                        let annotation = annotations.remove(&item.name).map(|(scheme, needs, _)| (scheme, needs));
                        let marked = annotation.as_ref().is_some_and(|(scheme, _)| self.has_inside(scheme.ty));
                        let value = if marked { self.mark_coercions(value) } else { value.clone() };
                        let value = self.expand_definition(&value)?;
                        let name = full_name(&self.spaces[*space].path, &item.name);
                        let ctor = self.ctors.get(&name).filter(|c| c.sum.path.is_some()).cloned();
                        let ctor = ctor.map(|c| self.ctor_code(&c));
                        let entry = match &annotation {
                            Some((scheme, _)) => Entry::Annotated(scheme.clone()),
                            None => Entry::Undecided,
                        };
                        self.set_value(Some(*space), &item.name, entry);
                        let slot = self.slots.add(name.to_string());
                        let short_name = item.name.clone();
                        let plain = Plain { name, pos: item.pos, value, slot, ctor, space: Some(*space), short_name };
                        let annotation = annotation.map(|(scheme, needs)| (scheme, needs.clone()));
                        found.all.push(Definition { plain, generated: *generated, annotation });
                    }
                    _ => (),
                }
            }
        }
        Ok(found)
    }

    /// `name @Type: value`. That it is written with its type or with its name (the rule against orphans) is not
    /// checked yet.
    fn collect_implementation(
        &mut self,
        space: SpaceId,
        item: &Item,
        ty: &ExprRef,
        value: &ExprRef,
        conditional: bool,
    ) -> Checked<UserImplementation> {
        let name = &item.name;
        let entry = if name.contains('.') && after(PRELUDE, name).is_none() {
            self.value_at(name, item.pos)?.map(|found| found.entry)
        } else {
            self.spaces[space].values.get(name).cloned().or_else(|| self.outer_value(space, name))
        };
        let group = match entry {
            Some(Entry::Group(g)) => g,
            None if name.contains('.') => return fail("E0447", item.pos),
            _ => return fail("E0477", item.pos),
        };
        let value = self.expand_definition(value)?;
        let ty = self.implementation_type(group, ty, item.pos)?;
        self.check_overlap(group, ty, item.pos)?;
        let slot = self.slots.add(format!("{} @{}", after(ROOT, name).unwrap_or(name), self.types.show(ty)));
        let id = self.new_implementation(group, ty, slot);
        Ok(UserImplementation { id, group, value, space, conditional })
    }

    /// `derive <` makes `compare` too. It is dropped if the type of a field has no `compare`, which can make others
    /// impossible.
    fn drop_incomparable(&mut self, implementations: &mut Vec<UserImplementation>) {
        let Some(Entry::Group(compare)) = self.values.get("compare").cloned() else { return };
        loop {
            let before = implementations.len();
            implementations.retain(|i| {
                let keep = !i.conditional || self.fields_are_comparable(compare, i.id);
                if !keep {
                    self.groups[i.group].impls.retain(|id| *id != i.id);
                }
                keep
            });
            if implementations.len() == before {
                return;
            }
        }
    }

    fn fields_are_comparable(&mut self, compare: GroupId, id: ImplId) -> bool {
        let ty = self.impls[id].scheme.ty;
        let declared = self.groups[compare].ty;
        self.trial(|c| {
            let Type::Fun(compared, _) = c.types.view(ty) else { return true };
            let Type::Con(d, args) = c.types.view(compared) else { return true };
            let fields = c.types.fields_of(d, &args);
            fields.into_iter().flatten().all(|field| {
                c.types.is_var(field)
                    || c.trial(|c| {
                        let instance = c.instantiate_type(declared).ty;
                        let Type::Fun(param, _) = c.types.view(instance) else { return false };
                        c.types.unify(param, field).is_ok() && !c.matching(compare, instance).is_empty()
                    })
            })
        })
    }

    /// Checks all definitions. Which implementations a definition needs is known only after its check, but
    /// implementations and annotated definitions can use each other in any order: so the check is repeated until
    /// the types and the needed implementations stay the same.
    fn check_definitions(&mut self, found: &Definitions) -> Checked<()> {
        let plain: Vec<_> = found.all.iter().filter(|d| d.annotation.is_none()).map(|d| &d.plain).collect();
        let index: HashMap<_, _> = plain.iter().enumerate().map(|(i, p)| ((p.space, &p.short_name), i)).collect();
        let uses = |i: usize| -> Vec<usize> {
            let p: &Plain = plain[i];
            let used = |n: &Name| {
                let found = self.lookup(|s, n| s.declared.get(n).cloned(), p.space?, n)?;
                index.get(&(Some(found.space), &found.item)).copied()
            };
            free_names(&p.value).iter().filter_map(used).collect()
        };
        let plain_groups: Vec<Vec<Plain>> =
            groups(plain.len(), uses).into_iter().map(|g| g.into_iter().map(|i| plain[i].clone()).collect()).collect();

        let mut before = Vec::new();
        for _ in 0..=MAX_ROUNDS {
            for group in &plain_groups {
                self.check_plain(group)?;
            }
            for d in &found.all {
                let Some((scheme, declared)) = &d.annotation else { continue };
                let Plain { name, value, slot, ctor, space, short_name, .. } = d.plain.clone();
                self.space = space;
                let annotated = Annotated { name, scheme: scheme.clone(), declared, value, slot, ctor };
                let def = self.check_annotated(&annotated)?;
                self.set_value(space, &short_name, Entry::Def(def));
            }
            for i in &found.implementations {
                self.space = Some(i.space);
                self.check_implementation(i.id, &i.value)?;
            }
            self.current.level = Level::DEFINITION;
            for i in &found.implementations {
                self.finish_implementation(i.id)?;
            }
            self.current.level = Level::TOP;
            let after = self.fingerprint(found);
            if after == before {
                return Ok(());
            }
            before = after;
        }
        Ok(())
    }

    /// The types and the needed implementations of everything that is checked, to compare two rounds.
    fn fingerprint(&mut self, found: &Definitions) -> Vec<Fingerprint> {
        let defs: Vec<_> = found.all.iter().filter_map(|d| self.def_of(&d.plain)).collect();
        let mut schemes: Vec<_> = defs.iter().map(|def| def.scheme.clone()).collect();
        schemes.extend(found.implementations.iter().map(|i| self.impls[i.id].scheme.clone()));
        schemes
            .into_iter()
            .map(|s| {
                let roots: Vec<_> = [s.ty].into_iter().chain(s.needs.iter().map(|(_, t)| *t)).collect();
                (s.needs.iter().map(|(g, _)| *g).collect(), self.types.shape(&roots))
            })
            .collect()
    }

    fn def_of(&self, p: &Plain) -> Option<Rc<Def>> {
        match self.spaces[p.space?].values.get(&p.short_name) {
            Some(Entry::Def(def)) => Some(def.clone()),
            _ => None,
        }
    }

    /// A value that is not a function cannot use itself, also through other definitions.
    fn check_value_cycles(&mut self, all: &[Definition]) -> Checked<()> {
        let index: HashMap<_, _> = all.iter().enumerate().map(|(i, d)| ((d.plain.space, &d.plain.short_name), i)).collect();
        let uses = |i: usize| -> Vec<usize> {
            let p = &all[i].plain;
            let used = |n: &Name| {
                let get = |s: &Space, n: &str| s.values.get_key_value(n).map(|(n, _)| n.clone());
                let found = self.lookup(get, p.space?, n)?;
                index.get(&(Some(found.space), &found.item)).copied()
            };
            free_names(&p.value).iter().filter_map(used).collect()
        };
        for group in groups(all.len(), uses) {
            if is_cycle(&group, uses) {
                for i in group {
                    let p = &all[i].plain;
                    check_cycle(&p.short_name, &p.value, if all[i].annotation.is_some() { p.value.pos } else { p.pos })?;
                }
            }
        }
        Ok(())
    }

    fn tests(&mut self, all: &[Definition]) -> Vec<(Name, Name)> {
        let test = self.prelude_decl("Test");
        let mut tests = Vec::new();
        for d in all.iter().filter(|d| !d.generated && !d.plain.name.contains('#')) {
            let Some(def) = self.def_of(&d.plain) else { continue };
            let is_test = matches!(self.types.view(def.scheme.ty), Type::Con(d, _) if Some(d) == test);
            if is_test && def.scheme.needs.is_empty() {
                tests.push((def.name.clone(), def.slot.clone()));
            }
        }
        tests
    }

    // ---- the entry ----

    /// An entry is a computation that is run, a function that handles requests, or a value that is shown.
    fn check_entry(&mut self, name: &Name, pos: Pos, all: &[Definition], outcome: &mut Outcome) -> Checked<()> {
        let written = Expr::var(format!("{ROOT}{name}"), pos);
        let found = all.iter().find(|d| d.plain.name == *name);
        let Some((d, def)) = found.and_then(|d| Some((d, self.def_of(&d.plain)?))) else { return fail("E0458", pos) };
        let def_pos = if d.annotation.is_some() { d.plain.value.pos } else { d.plain.pos };
        self.space = Some(self.root);
        let ty = self.instantiate(Level::TOP, &def.scheme).ty;

        if self.is_request_handler(ty) {
            return self.check_server(&written, def_pos, outcome);
        }
        if !def.scheme.needs.is_empty() {
            return fail("E0459", pos);
        }
        outcome.entry = Some(def.slot.clone());
        match self.types.view(ty) {
            Type::Con(d, args) if d == self.builtin.eff && args.len() == 2 => {
                let left = self.effects_left(args[0], def_pos, "E0540")?;
                if left.fails || left.random {
                    outcome.entry = Some(self.handle_left(&written, left, false, "#main-entry", def_pos)?);
                }
            }
            _ => match self.entry_code(&Expr::app(Expr::var("#prelude.inspect", pos), vec![written], pos)) {
                Ok(code) => outcome.inspect = Some(self.add_code("#main-inspect", code)),
                Err(_) if matches!(self.types.view(ty), Type::Fun(..)) => return fail("E0545", pos),
                Err(_) if !self.types.free_vars(ty).is_empty() => return fail("E0460", pos),
                Err(_) => return fail("E0545", pos),
            },
        }
        Ok(())
    }

    /// The code of an expression made for the entry. No type may be left open in it.
    fn entry_code(&mut self, e: &Expr) -> Checked<CoreRef> {
        self.begin_definition();
        let (_, code) = self.infer(e)?;
        self.finish_applications()?;
        let pending = std::mem::take(&mut self.current.pending);
        self.select_all(&pending, &Deferrable::None, None)?;
        self.end_definition();
        Ok(code)
    }

    fn add_code(&mut self, slot: &str, code: CoreRef) -> Name {
        let slot = self.slots.add(slot.to_string());
        self.slots.code.insert(slot.clone(), code);
        slot
    }

    /// A function from a Request, or to a computation of a Response.
    fn is_request_handler(&mut self, ty: TypeId) -> bool {
        let Type::Fun(from, to) = self.types.view(ty) else { return false };
        let to = match self.types.view(to) {
            Type::Con(_, args) => args.last().copied(),
            Type::App(_, x) => Some(x),
            _ => None,
        };
        let mut is = |t: TypeId, name: &str| matches!(self.types.view(t), Type::Con(d, _) if self.prelude_decl(name) == Some(d));
        is(from, "Request") || to.is_some_and(|t| is(t, "Response"))
    }

    /// The entry is used at `Request -> Eff {..} Response`.
    fn check_server(&mut self, written: &ExprRef, def_pos: Pos, outcome: &mut Outcome) -> Checked<()> {
        let pos = written.pos;
        let [request, response] = ["Request", "Response"].map(|n| self.prelude_decl(n).expect("a type of the prelude"));
        self.begin_definition();
        let row = self.types.fresh(Level::DEFINITION);
        let (request, response) = (self.types.con(request, &[]), self.types.con(response, &[]));
        let computation = self.types.con(self.builtin.eff, &[row, response]);
        let expected = self.types.fun(request, computation);
        let (ty, code) = self.infer(written)?;
        if self.types.unify(ty, expected).is_err() {
            return fail("E0571", pos);
        }
        self.finish_applications()?;
        let pending = std::mem::take(&mut self.current.pending);
        self.select_all(&pending, &Deferrable::None, None)?;
        let left = self.effects_left(row, def_pos, "E0572")?;
        self.end_definition();
        let slot = if left.fails || left.random {
            self.handle_left(written, left, true, "#server-entry", def_pos)?
        } else {
            self.add_code("#server-entry", code)
        };
        outcome.entry = Some(slot);
        outcome.is_server = true;
        Ok(())
    }

    /// The effects that an entry leaves to the host: only Io, Http, Fail and Random are allowed.
    fn effects_left(&mut self, row: TypeId, pos: Pos, not_allowed: &'static str) -> Checked<EffectsLeft> {
        let (effects, tail) = self.types.split_row(row);
        if self.types.is_var(tail) {
            let empty = self.types.add(Type::EmptyRow);
            self.types.unify(tail, empty).expect("a variable");
        }
        let mut left = EffectsLeft { fails: false, random: false };
        for l in effects {
            let Type::Con(d, _) = self.types.view(l) else { return fail(not_allowed, pos) };
            if self.prelude_decl("Fail") == Some(d) {
                left.fails = true;
            } else if self.prelude_decl("Random") == Some(d) {
                left.random = true;
            } else if d != self.builtin.io && self.prelude_decl("Http") != Some(d) {
                return fail(not_allowed, pos);
            }
        }
        match self.types.view(tail) {
            Type::EmptyRow => Ok(left),
            _ => fail("E0541", pos),
        }
    }

    /// The entry with the effects Random and Fail handled by functions of the prelude.
    fn handle_left(
        &mut self,
        written: &ExprRef,
        left: EffectsLeft,
        is_server: bool,
        slot: &str,
        def_pos: Pos,
    ) -> Checked<Name> {
        let pos = written.pos;
        let mut e = written.clone();
        if is_server {
            e = Expr::app(e, vec![Expr::var("%1", pos)], pos);
        }
        if left.random {
            e = Expr::app(Expr::var("#prelude.Random.with-io", pos), vec![e], pos);
        }
        if left.fails {
            e = Expr::app(Expr::var("#prelude.#entry-fail", pos), vec![e], pos);
        }
        if is_server {
            e = Expr::new(ExprKind::Lambda(vec![Expr::var("_", pos)], e), pos);
        }
        match self.entry_code(&e) {
            Ok(code) => Ok(self.add_code(slot, code)),
            Err(e) if left.fails && e.code.starts_with("E046") => fail("E0575", def_pos),
            Err(e) => Err(e),
        }
    }
}

type Fingerprint = (Vec<GroupId>, Vec<Shape>);

#[derive(Clone, Copy)]
struct EffectsLeft {
    fails: bool,
    random: bool,
}
