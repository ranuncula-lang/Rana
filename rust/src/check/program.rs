//! The check of a program: its namespaces, then its definitions, then its entry.

use super::annotate::{is_sum, type_params, Alias, AliasState, NamedType};
use super::core::*;
use super::define::{Annotated, Plain};
use super::depend::{check_cycle, free_names, groups, is_cycle, names_outside_handles};
use super::names::*;
use super::select::Deferrable;
use super::state::*;
use super::tree::*;
use super::types::*;
use crate::diag::{Error, Kind, Warning};
use crate::nest;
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
    /// the names of the program and their types, as `rana check` shows them
    pub report: Vec<(Name, String)>,
}

/// The definitions of a program that have code, in the order they are written.
struct Definitions {
    all: Vec<Definition>,
    implementations: Vec<UserImplementation>,
    /// everything that the report shows, in order
    reported: Vec<Reported>,
}

enum Reported {
    Type(Name),
    Declaration(GroupId),
    Implementation(ImplId),
    /// its number in `Definitions::all`
    Definition(usize),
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
    /// as it is written
    name: Name,
    value: ExprRef,
    space: SpaceId,
    /// kept only if every field can be compared
    conditional: bool,
}

/// The name of the source, without a text, of the code that shows the value of the entry.
pub const ENTRY_SOURCE: &str = "<main>";

/// The rounds of the check of the definitions, at most.
const MAX_ROUNDS: usize = 30;

impl Checker {
    pub fn check_program(&mut self, mut tree: Tree) -> Checked<Outcome> {
        self.add_declarations(&mut tree);
        let mut spaces = Vec::new();
        for ns in &tree.namespaces {
            self.add_space(self.root, ns, &mut spaces)?;
        }
        for ns in tree.namespaces.iter().filter(|ns| PRELUDE_SPACES.contains(&&*ns.name)) {
            let name = &ns.name;
            self.warn(ns.pos, "W0005", format!("the namespace `{name}` hides the namespace `{name}` of the initial environment (`{name}.x` refers to names in this namespace)"));
        }
        self.check_spaces(&tree, &spaces)
    }

    /// Checks more definitions of a program that is checked. What is checked must not use their names.
    pub fn check_more(&mut self, mut tree: Tree) -> Checked<Outcome> {
        self.add_declarations(&mut tree);
        let mut spaces = Vec::new();
        for ns in &tree.namespaces {
            match self.spaces[self.root].child(&ns.name) {
                Some(id) => {
                    self.spaces[id].declare(&ns.items);
                    spaces.push((id, &ns.items[..]));
                }
                None => self.add_space(self.root, ns, &mut spaces)?,
            }
        }
        self.check_spaces(&tree, &spaces)
    }

    fn check_spaces(&mut self, tree: &Tree, spaces: &[(SpaceId, &[Item])]) -> Checked<Outcome> {
        self.modules.base = tree.base.to_string();
        self.record_definitions(&tree.namespaces);
        self.define_types(spaces)?;
        let mut found = self.collect(spaces)?;
        self.drop_incomparable(&mut found.implementations);
        self.check_definitions(&found)?;
        self.check_value_cycles(&found.all)?;

        let mut outcome = Outcome { tests: self.tests(&found.all), report: self.report(&found), ..Outcome::default() };
        if let Some(record) = &mut self.record {
            record.report = outcome.report.clone();
        }
        match &tree.entry {
            Some((name, pos)) => self.check_entry(name, *pos, &found.all, &mut outcome)?,
            None if tree.needs_entry => {
                return Err(Error::new(Kind::Type, "E0457", None, "there is no entry to run (write `project { entry: Main.main, },`)"))
            }
            None => (),
        }
        self.space = None;
        self.sort_warnings();
        Ok(outcome)
    }

    // ---- namespaces ----

    fn add_space<'a>(
        &mut self,
        parent: SpaceId,
        ns: &'a Namespace,
        found: &mut Vec<(SpaceId, &'a [Item])>,
    ) -> Checked<()> {
        let _level = nest::level()?;
        if CORE_TYPES.contains(&&*ns.name) {
            return fail("E0508", ns.pos, format!("`{}` is a core type of the language and cannot be the name of a namespace", ns.name));
        }
        if self.spaces[parent].child(&ns.name).is_some() {
            return fail("E0454", ns.pos, format!("there are two namespaces named `{}`", ns.path.join(".")));
        }
        let mut space = Space::new(ns.path.clone(), Some(parent));
        space.declare(&ns.items);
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
                let name = &item.name;
                let full = full_name(&self.spaces[*space].path, name);
                if matches!(item.kind, ItemKind::Type(_) | ItemKind::Effect(_)) && RESERVED_TYPES.contains(&&**name) {
                    return fail("E0415", item.pos, format!("`{name}` is a core type of the language and cannot be defined"));
                }
                let named = match &item.kind {
                    ItemKind::Type(value) => {
                        if self.type_names.contains_key(name) {
                            self.warn(item.pos, "W0003", format!("the type `{name}` hides the type `{name}` of the initial environment (the name refers to this definition)"));
                        }
                        let (params, body) = type_params(value);
                        if is_sum(&body) {
                            let d = self.new_decl(full, params, true);
                            sums.push((*space, d, params, body));
                            NamedType::Known(TypeDef::Decl(d))
                        } else {
                            let pos = body.pos;
                            let alias = Alias { params, body, space: *space, state: AliasState::Unread };
                            let id = self.aliases.add(alias);
                            aliases.push((id, name, pos));
                            NamedType::Alias(id)
                        }
                    }
                    ItemKind::Effect(arity) => NamedType::Known(self.new_effect(full, *arity)),
                    _ => continue,
                };
                if let NamedType::Known(TypeDef::Decl(d)) = named {
                    self.decl_spaces.insert(d, *space);
                }
                if self.spaces[*space].types.insert(name.clone(), named).is_some() {
                    return fail("E0419", item.pos, format!("the type `{name}` is defined twice in the same namespace"));
                }
            }
            self.warn_hidden_values(items);
        }
        self.note_deprecated(spaces)?;
        for (space, items) in spaces {
            self.space = Some(*space);
            for item in *items {
                let ItemKind::Declaration(ty) = &item.kind else { continue };
                if self.spaces[*space].values.contains_key(&item.name) {
                    let (space, name) = (self.spaces[*space].path.join("."), &item.name);
                    return fail("E0507", item.pos, format!("in the namespace `{space}`, `{name}` is declared twice"));
                }
                let ty = self.declaration(ty, item.pos)?;
                let hidden = self.outer_value(*space, &item.name);
                if let Some(Entry::Group(outer)) = hidden {
                    if self.types.same_shape(self.groups[outer].ty, ty) {
                        return fail("E0476", item.pos, format!("`{}`, a name with implementations, is already declared with the same type", item.name));
                    }
                }
                self.warn_hides(&item.name, item.pos, hidden);
                let name = full_name(&self.spaces[*space].path, &item.name);
                let group = self.groups.add(Group { name, space: Some(*space), ty, impls: Vec::new() });
                self.set_value(Some(*space), &item.name, Entry::Group(group));
            }
        }
        for (space, d, params, body) in sums {
            self.space = Some(space);
            self.define_ctors(d, params, &body)?;
        }
        for (id, name, pos) in aliases {
            self.read_alias(name, id, pos)?;
        }
        Ok(())
    }

    /// The warnings for definitions with names of the prelude.
    fn warn_hidden_values(&mut self, items: &[Item]) {
        let mut seen = HashSet::new();
        for item in items.iter().filter(|i| matches!(i.kind, ItemKind::Def { .. } | ItemKind::Declaration(_))) {
            let name = &item.name;
            let hides = !name.starts_with('#') && !matches!(self.values.get(name), None | Some(Entry::Group(_)));
            if seen.insert(name) && hides {
                self.warn(item.pos, "W0004", format!("the name `{name}` hides the name `{name}` of the initial environment (the name refers to this definition)"));
            }
        }
    }

    fn note_deprecated(&mut self, spaces: &[(SpaceId, &[Item])]) -> Checked<()> {
        for (space, items) in spaces {
            for item in *items {
                let ItemKind::Deprecated(description) = &item.kind else { continue };
                if self.deprecated.insert((*space, item.name.clone()), description.clone()).is_some() {
                    return fail("E0456", item.pos, format!("`{}` is marked `deprecated` twice", item.name));
                }
            }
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
        let mut found = Definitions { all: Vec::new(), implementations: Vec::new(), reported: Vec::new() };
        for (space, items) in spaces {
            self.space = Some(*space);
            let mut annotations = HashMap::new();
            let mut defined = HashSet::new();
            for item in *items {
                match &item.kind {
                    ItemKind::Annotation { ty, needs } => {
                        let scheme = Scheme { ty: self.annotation(ty)?, needs: Vec::new() };
                        if annotations.insert(&item.name, (Rc::new(scheme), needs, item.pos)).is_some() {
                            return fail("E0440", item.pos, format!("`{}` has two type annotations", item.name));
                        }
                    }
                    ItemKind::Def { .. } => {
                        if matches!(self.spaces[*space].values.get(&item.name), Some(Entry::Group(_))) {
                            return fail("E0505", item.pos, format!("`{0}` is declared with a hole, so write its implementations as `{0} @Type: ...`", item.name));
                        }
                        if !defined.insert(&item.name) {
                            let (space, name) = (self.spaces[*space].path.join("."), &item.name);
                            return fail("E0453", item.pos, format!("in the namespace `{space}`, `{name}` is defined twice"));
                        }
                    }
                    _ => (),
                }
            }
            let without_value = |i: &&Item| matches!(i.kind, ItemKind::Annotation { .. }) && !defined.contains(&i.name);
            if let Some(Item { name, pos, .. }) = items.iter().find(without_value) {
                return fail("E0451", *pos, format!("`{name}` has a type annotation but no binding of its value (write the value as another binding `{name}: ...`; a hole like `_a` in the type declares per-type implementations)"));
            }
            let path = self.spaces[*space].path.clone();
            let types = items.iter().filter(|i| matches!(i.kind, ItemKind::Type(_)));
            found.reported.extend(types.map(|i| Reported::Type(full_name(&path, &i.name))));
            for item in *items {
                match &item.kind {
                    ItemKind::Implementation { ty, value, conditional, .. } => {
                        let implementation = self.collect_implementation(*space, item, ty, value, *conditional)?;
                        found.reported.push(Reported::Implementation(implementation.id));
                        found.implementations.push(implementation);
                    }
                    ItemKind::Def { value, generated } => {
                        let annotation = annotations.remove(&item.name).map(|(scheme, needs, _)| (scheme, needs));
                        let marked = annotation.as_ref().is_some_and(|(scheme, _)| self.has_inside(scheme.ty));
                        let value = if marked { self.mark_coercions(value) } else { value.clone() };
                        let value = self.expand_definition(&value)?;
                        if !item.name.starts_with('#') {
                            self.warn_hides(&item.name, item.pos, self.outer_value(*space, &item.name));
                        }
                        let name = full_name(&path, &item.name);
                        let ctor = self.ctors.get(&name).filter(|c| c.sum.path.is_some()).cloned();
                        let ctor = ctor.map(|c| self.ctor_code(&c, item.pos));
                        let entry = match &annotation {
                            Some((scheme, _)) => Entry::Annotated(scheme.clone()),
                            None => Entry::Undecided,
                        };
                        self.set_value(Some(*space), &item.name, entry);
                        let slot = self.slots.add(name.to_string());
                        let short_name = item.name.clone();
                        let plain = Plain { name, pos: item.pos, value, slot, ctor, space: Some(*space), short_name };
                        let annotation = annotation.map(|(scheme, needs)| (scheme, needs.clone()));
                        found.reported.push(Reported::Definition(found.all.len()));
                        found.all.push(Definition { plain, generated: *generated, annotation });
                    }
                    ItemKind::Declaration(_) => {
                        if let Some(Entry::Group(g)) = self.spaces[*space].values.get(&item.name) {
                            found.reported.push(Reported::Declaration(*g));
                        }
                    }
                    _ => (),
                }
            }
        }
        Ok(found)
    }

    /// `name @Type: value`.
    fn collect_implementation(
        &mut self,
        space: SpaceId,
        item: &Item,
        ty: &ExprRef,
        value: &ExprRef,
        conditional: bool,
    ) -> Checked<UserImplementation> {
        let name = &item.name;
        let shown = from_root(name);
        let entry = if name.contains('.') && after(PRELUDE, name).is_none() {
            self.value_at(name, item.pos)?.map(|found| found.entry)
        } else {
            self.spaces[space].values.get(name).cloned().or_else(|| self.outer_value(space, name))
        };
        let group = match entry {
            Some(Entry::Group(g)) => g,
            None if name.contains('.') => return fail("E0447", item.pos, format!("the name `{shown}` is not defined")),
            _ => {
                let example = last_part(shown);
                return fail("E0477", item.pos, format!("`{shown}` is not a name with per-type implementations (declare it with a hole, like `{example}: _a -> Text`)"));
            }
        };
        let value = self.expand_definition(value)?;
        let ty = self.implementation_type(group, ty, item.pos)?;
        self.check_place(space, group, shown, ty, item.pos)?;
        self.check_overlap(group, shown, ty, item.pos)?;
        let slot = self.slots.add(format!("{shown} @{}", self.types.show(ty)));
        let id = self.new_implementation(group, ty, slot);
        Ok(UserImplementation { id, group, name: shown.into(), value, space, conditional })
    }

    /// An implementation is written with its type or with the declaration of its name, so that a program cannot have
    /// different ones in different places.
    fn check_place(&mut self, space: SpaceId, group: GroupId, name: &str, ty: TypeId, pos: Pos) -> Checked<()> {
        let is_inside = |c: &Self, s: SpaceId| c.spaces[space].path.starts_with(&c.spaces[s].path);
        let declared = self.groups[group].ty;
        if self.groups[group].space.is_some_and(|s| is_inside(self, s)) {
            return Ok(());
        }
        let types = self.trial(|c| {
            let (declaration, implemented) = (c.instantiate_type(declared), c.instantiate_type(ty).ty);
            c.unify_fitting(declaration.ty, implemented)?;
            let mut shown = Vec::new();
            for (_, t) in declaration.vars.iter().filter(|(g, _)| c.types.is_hole(*g)).copied().collect::<Vec<_>>() {
                match c.types.view(t) {
                    Type::Con(d, _) if c.decl_spaces.get(&d).is_some_and(|s| is_inside(c, *s)) => return Ok(None),
                    _ => shown.push(c.types.show(t)),
                }
            }
            Ok(Some(shown))
        })?;
        let Some(types) = types else { return Ok(()) };
        let written = types.iter().map(|t| match t.contains(' ') && !t.starts_with(['(', '[']) {
            true => format!("({t})"),
            false => t.clone(),
        });
        let (written, types) = (written.collect::<Vec<_>>().join(" @"), types.join("` or `"));
        fail("E0506", pos, format!("orphan implementation: `{name} @{written}` must be written in the namespace that defines `{types}`, or in the one that declares `{name}` (or inside them)"))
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
                let short = Some(short_name.clone());
                let annotated = Annotated { name, short_name: short, scheme: scheme.clone(), declared, value, slot, ctor };
                let def = self.check_annotated(&annotated)?;
                self.set_value(space, &short_name, Entry::Def(def));
            }
            for i in &found.implementations {
                self.space = Some(i.space);
                self.check_implementation(i.id, &i.name, &i.value)?;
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
            names_outside_handles(&p.value).iter().filter_map(used).collect()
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

    fn report(&mut self, found: &Definitions) -> Vec<(Name, String)> {
        let mut report = Vec::new();
        for r in &found.reported {
            report.push(match r {
                Reported::Type(name) => (name.clone(), "Type".to_string()),
                Reported::Declaration(g) => {
                    let Group { name, ty, .. } = self.groups[*g].clone();
                    (name, self.types.show(ty) + "   ;; declaration")
                }
                Reported::Implementation(id) => {
                    let Some(i) = found.implementations.iter().find(|i| i.id == *id) else { continue };
                    let scheme = self.impls[*id].scheme.clone();
                    (self.groups[i.group].name.clone(), self.show_scheme(&scheme) + "   ;; implementation")
                }
                Reported::Definition(i) => {
                    let Some(def) = self.def_of(&found.all[*i].plain) else { continue };
                    if def.name.contains('#') {
                        continue;
                    }
                    (def.name.clone(), self.show_scheme(&def.scheme))
                }
            });
        }
        report
    }

    /// The type of a value of the prelude or of a built-in.
    pub fn type_text(&mut self, name: &str) -> Option<String> {
        let Some(entry) = self.values.get(name).cloned() else {
            let BuiltinType::Read(ty) = self.builtins.get(name)?.ty else { return None };
            return Some(self.types.show(ty));
        };
        match entry {
            Entry::Def(def) => Some(self.show_scheme(&def.scheme)),
            Entry::Annotated(scheme) => Some(self.show_scheme(&scheme)),
            Entry::Group(g) => Some(self.types.show(self.groups[g].ty)),
            _ => None,
        }
    }

    /// A type, and the implementations that a definition needs, for `rana check`.
    fn show_scheme(&mut self, scheme: &Scheme) -> String {
        let (ty, needs) = self.show_needs(scheme);
        if needs.is_empty() { ty } else { format!("{ty}   ;; required implementations: {needs}") }
    }

    fn show_needs(&mut self, scheme: &Scheme) -> (String, String) {
        let mut names = Names::default();
        let ty = self.types.show_with(scheme.ty, &mut names);
        let needs = scheme.needs.iter();
        let needs: Vec<_> = needs
            .map(|(g, t)| format!("{}: {}", self.groups[*g].name, self.types.show_with(*t, &mut names)))
            .collect();
        (ty, needs.join(", "))
    }

    /// The warnings by place. The rounds of the check find the same ones again.
    fn sort_warnings(&mut self) {
        let sources = &self.sources;
        self.warnings.sort_by(|a, b| {
            let key = |w: &'_ Warning| (sources[w.pos.source].clone(), w.pos.offset, w.code);
            key(a).cmp(&key(b)).then_with(|| a.msg.cmp(&b.msg))
        });
        self.warnings.dedup();
    }

    // ---- the entry ----

    /// An entry is a computation that is run, a function that handles requests, or a value that is shown.
    fn check_entry(&mut self, name: &Name, pos: Pos, all: &[Definition], outcome: &mut Outcome) -> Checked<()> {
        let written = Expr::var(format!("{ROOT}{name}"), pos);
        let found = all.iter().find(|d| d.plain.name == *name);
        let Some((d, def)) = found.and_then(|d| Some((d, self.def_of(&d.plain)?))) else {
            return fail("E0458", pos, format!("the entry `{name}` is not defined (write the full name, like `Main.main`)"));
        };
        let def_pos = if d.annotation.is_some() { d.plain.value.pos } else { d.plain.pos };
        self.space = Some(self.root);
        let ty = self.instantiate(Level::TOP, &def.scheme).ty;

        if self.is_request_handler(ty) {
            return self.check_server(name, &written, def_pos, outcome);
        }
        if !def.scheme.needs.is_empty() {
            let needs = self.show_needs(&def.scheme).1;
            return fail("E0459", pos, format!("type variables remain in the entry `{name}`, so implementations cannot be selected (required: {needs})"));
        }
        outcome.entry = Some(def.slot.clone());
        match self.types.view(ty) {
            Type::Con(d, args) if d == self.builtin.eff && args.len() == 2 => {
                let left = self.effects_left(name, args[0], def_pos, false)?;
                if left.needs_handler() {
                    outcome.entry = Some(self.handle_left(name, &written, left, false, "#main-entry", def_pos)?);
                }
            }
            node => {
                outcome.inspect = self.inspect_code(name);
                if outcome.inspect.is_none() {
                    let shown = self.types.show(ty);
                    if !matches!(node, Type::Fun(..)) && !self.types.free_vars(ty).is_empty() {
                        return fail("E0460", pos, format!("the type `{shown}` of the entry `{name}` is not decided, so it cannot be printed (write a type annotation or `@`)"));
                    }
                    return fail("E0545", pos, format!("the entry `{name}` has the type `{shown}`, which is neither `Eff {{Io}} a` nor a type with `inspect`"));
                }
            }
        }
        Ok(())
    }

    /// The code that shows the value of the entry, if its type has `inspect`. It is in a source of its own.
    fn inspect_code(&mut self, name: &Name) -> Option<Name> {
        self.sources.push(ENTRY_SOURCE.into());
        let pos = Pos { source: self.sources.len() - 1, offset: 0 };
        let entry = Expr::var(format!("{ROOT}{name}"), pos);
        let warnings = self.warnings.len();
        match self.entry_code(&Expr::app(Expr::var("#prelude.inspect", pos), vec![entry], pos)) {
            Ok(code) => Some(self.add_code("#main-inspect", code)),
            Err(_) => {
                self.end_definition();
                self.warnings.truncate(warnings);
                None
            }
        }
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
    fn check_server(
        &mut self,
        name: &Name,
        written: &ExprRef,
        def_pos: Pos,
        outcome: &mut Outcome,
    ) -> Checked<()> {
        let pos = written.pos;
        let [request, response] = ["Request", "Response"].map(|n| self.prelude_decl(n).expect("a type of the prelude"));
        self.begin_definition();
        let row = self.types.fresh(Level::DEFINITION);
        let (request, response) = (self.types.con(request, &[]), self.types.con(response, &[]));
        let computation = self.types.con(self.builtin.eff, &[row, response]);
        let expected = self.types.fun(request, computation);
        let (ty, code) = self.infer(written)?;
        if self.types.unify(ty, expected).is_err() {
            let ty = self.types.show(ty);
            return fail("E0571", pos, format!("the entry `{name}` has the type `{ty}`; the handler of a server has the type `Request -> Eff {{..}} Response`"));
        }
        self.finish_applications()?;
        let pending = std::mem::take(&mut self.current.pending);
        self.select_all(&pending, &Deferrable::None, None)?;
        let left = self.effects_left(name, row, def_pos, true)?;
        self.end_definition();
        let slot = if left.needs_handler() {
            self.handle_left(name, written, left, true, "#server-entry", def_pos)?
        } else {
            self.add_code("#server-entry", code)
        };
        outcome.entry = Some(slot);
        outcome.is_server = true;
        Ok(())
    }

    /// The effects that an entry leaves to the host: only Io, Http, Fail and Random are allowed.
    fn effects_left(&mut self, name: &str, row: TypeId, pos: Pos, is_server: bool) -> Checked<EffectsLeft> {
        let (effects, tail) = self.types.split_row(row);
        if self.types.is_var(tail) {
            let empty = self.types.add(Type::EmptyRow);
            self.unify_fitting(tail, empty)?;
        }
        let mut left = EffectsLeft { fails: Vec::new(), random: false };
        for l in effects {
            match self.types.view(l) {
                Type::Con(d, args) if self.prelude_decl("Fail") == Some(d) => left.fails.push(args[0]),
                Type::Con(d, _) if self.prelude_decl("Random") == Some(d) => left.random = true,
                Type::Con(d, _) if d == self.builtin.io || self.prelude_decl("Http") == Some(d) => (),
                _ => {
                    let effect = self.types.show(l);
                    let allowed = "an entry may leave only `Io`, `Http`, `Fail e` and `Random` (handle the others with `handle`)";
                    return if is_server {
                        fail("E0572", pos, format!("the entry `{name}` of a server can raise the effect `{effect}`; {allowed}"))
                    } else {
                        fail("E0540", pos, format!("the entry `{name}` can raise the effect `{effect}`, which is not handled; {allowed}"))
                    };
                }
            }
        }
        match self.types.view(tail) {
            Type::EmptyRow => Ok(left),
            _ => fail("E0541", pos, format!("the effects of the entry `{name}` are not known (write its type, like `{name}: Io Unit`)")),
        }
    }

    /// The entry with the effects Random and Fail handled by functions of the prelude.
    fn handle_left(
        &mut self,
        name: &str,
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
        if !left.fails.is_empty() {
            e = Expr::app(Expr::var("#prelude.#entry-fail", pos), vec![e], pos);
        }
        if is_server {
            e = Expr::new(ExprKind::Lambda(vec![Expr::var("_", pos)], e), pos);
        }
        match self.entry_code(&e) {
            Ok(code) => Ok(self.add_code(slot, code)),
            Err(e) if !left.fails.is_empty() && e.code.starts_with("E046") => {
                let failures: Vec<_> = left.fails.iter().map(|t| self.types.show(*t)).collect();
                let e = failures.join(" ");
                fail("E0575", def_pos, format!("the entry `{name}` can leave the effect `Fail {e}`, but `{e}` has no `inspect`, which shows the failure (derive it with `derive inspect`, or handle the failure with `handle`, such as `Fail.catch`)"))
            }
            Err(e) => Err(e),
        }
    }
}

type Fingerprint = (Vec<GroupId>, Vec<Shape>);

struct EffectsLeft {
    /// the types e of the effects `Fail e`
    fails: Vec<TypeId>,
    random: bool,
}

impl EffectsLeft {
    fn needs_handler(&self) -> bool {
        self.random || !self.fails.is_empty()
    }
}
