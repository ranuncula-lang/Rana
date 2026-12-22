//! Top-level definitions: with an annotation, without one, and implementations.

use super::core::*;
use super::names::last_part;
use super::select::Deferrable;
use super::state::*;
use super::tree::*;
use super::types::*;
use std::rc::Rc;

/// An annotated definition.
pub struct Annotated<'a> {
    /// the full name
    pub name: Name,
    /// the name inside its namespace; None in the prelude
    pub short_name: Option<Name>,
    pub scheme: Rc<Scheme>,
    /// the implementations that `where` names
    pub declared: &'a [Where],
    pub value: ExprRef,
    pub slot: Name,
    /// the code of a constructor, used instead of the inferred one
    pub ctor: Option<CoreRef>,
}

impl Annotated<'_> {
    /// The name inside its namespace. In the prelude, that is the whole name.
    fn short_name(&self) -> &str {
        self.short_name.as_deref().unwrap_or(&self.name)
    }
}

/// A definition without annotation.
#[derive(Clone)]
pub struct Plain {
    pub name: Name,
    pub pos: Pos,
    pub value: ExprRef,
    pub slot: Name,
    pub ctor: Option<CoreRef>,
    /// where the name of the definition is; None in the prelude
    pub space: Option<SpaceId>,
    pub short_name: Name,
}

impl Checker {
    /// Checks a definition against its annotation, whose type variables are rigid in the body.
    pub fn check_annotated(&mut self, d: &Annotated) -> Checked<Rc<Def>> {
        for (name, pos) in d.declared.iter().flat_map(|w| &w.names) {
            if self.group_named(name).is_some_and(|g| self.types.holes(self.groups[g].ty).len() > 1) {
                return fail("E0566", *pos, format!("`where ... has {name}`: `{name}` has two or more kinds of holes, so it cannot be a constraint (A58)"));
            }
        }
        self.begin_definition();
        // inside a definition of the prelude, a use of its name waits like one of a name with implementations: which
        // dictionary arguments it takes is known at the end. (In a program it is known from the round before.)
        let group = self.groups.add(Group { name: d.name.clone(), space: None, ty: d.scheme.ty, impls: Vec::new() });
        let tentative = self.tentative.add(Tentative { group, uses: Vec::new() });
        if self.space.is_none() {
            self.set_value(None, &d.name, Entry::Tentative(tentative));
        }
        let generics: Vec<_> = self.instantiate_type(d.scheme.ty).vars.iter().map(|(g, _)| *g).collect();
        let pairs = self.fix(&generics);
        let annotation = self.types.substitute(d.scheme.ty, &pairs);
        let (ty, code) = self.infer(&d.value)?;
        let name = d.short_name();
        let what = format_args!("the type of the definition of `{name}` does not match its annotation");
        self.annotation_at(annotation, ty, d.value.pos, what)?;
        self.finish_applications()?;

        let self_uses = self.tentative[tentative].uses.clone();
        for u in &self_uses {
            self.placeholders[*u].is_self = true;
            let Placeholder { ty, pos, .. } = self.placeholders[*u];
            self.unify_at(ty, annotation, pos, format_args!("the types of the recursive uses of `{name}` do not match"))?;
        }
        let pending = std::mem::take(&mut self.current.pending);
        let rigids = pairs.iter().map(|(_, r)| *r).collect();
        let arguments = self.select_all(&pending, &Deferrable::Rigid(rigids), None)?;
        self.check_declared(name, d.declared, &arguments, d.value.pos)?;

        let back: Vec<_> = pairs.iter().map(|(g, r)| (*r, *g)).collect();
        let needs: Vec<_> = arguments.iter().map(|(g, t)| (*g, self.types.substitute(*t, &back))).collect();
        self.fill_self_uses(&self_uses, &d.slot, needs.len());
        self.end_definition();
        self.set_code(&d.slot, code, &d.ctor, needs.len());
        Ok(Rc::new(Def { name: d.name.clone(), slot: d.slot.clone(), scheme: Scheme { ty: d.scheme.ty, needs } }))
    }

    /// Checks definitions without annotations that use each other. Inside the group they are not generalized.
    pub fn check_plain(&mut self, group: &[Plain]) -> Checked<Vec<Rc<Def>>> {
        self.begin_definition();
        let mut own = Vec::new();
        for d in group {
            let ty = self.types.fresh(Level::DEFINITION);
            let id = self.own.add(Own { ty, uses: Vec::new() });
            self.set_value(d.space, &d.short_name, Entry::Own(id));
            own.push(id);
        }
        let (mut types, mut codes) = (Vec::new(), Vec::new());
        for d in group {
            self.space = d.space;
            let (ty, code) = self.infer(&d.value)?;
            types.push(ty);
            codes.push(code);
        }
        self.finish_applications()?;
        for ((d, own), ty) in group.iter().zip(&own).zip(&types) {
            let what = format_args!("the types of the recursive uses of `{}` do not match (a recursive function that takes a sum type value needs a type annotation)", d.short_name);
            self.unify_at(self.own[*own].ty, *ty, d.value.pos, what)?;
        }
        let pending = std::mem::take(&mut self.current.pending);
        let needs = self.select_all(&pending, &Deferrable::Generalized, None)?;

        let needed_types = needs.iter().map(|(_, t)| *t);
        let all: Vec<_> = types.iter().copied().chain(needed_types).collect();
        self.close_rows(&all);
        for ty in &types {
            self.types.generalize(*ty, Level::TOP);
        }
        for (needed, ty) in &needs {
            if self.types.free_vars(*ty).iter().any(|v| !self.types.is_generic(*v)) {
                let (name, ty) = (&self.groups[*needed].name, self.types.show(*ty));
                return fail("E0468", group[0].pos, format!("`{name}`: the type `{ty}` is ambiguous, so no implementation can be selected (write `{} @Type` to choose one)", last_part(name)));
            }
        }
        let mut defs = Vec::new();
        for (((d, own), ty), code) in group.iter().zip(own).zip(types).zip(codes) {
            let uses = self.own[own].uses.clone();
            self.fill_self_uses(&uses, &d.slot, needs.len());
            self.set_code(&d.slot, code, &d.ctor, needs.len());
            let scheme = Scheme { ty, needs: needs.clone() };
            let def = Rc::new(Def { name: d.name.clone(), slot: d.slot.clone(), scheme });
            self.set_value(d.space, &d.short_name, Entry::Def(def.clone()));
            defs.push(def);
        }
        self.end_definition();
        Ok(defs)
    }

    pub fn set_value(&mut self, space: Option<SpaceId>, name: &Name, entry: Entry) {
        let values = match space {
            Some(s) => &mut self.spaces[s].values,
            None => &mut self.values,
        };
        values.insert(name.clone(), entry);
    }

    fn set_code(&mut self, slot: &Name, code: CoreRef, ctor: &Option<CoreRef>, dictionaries: usize) {
        let code = match ctor {
            Some(ctor) if dictionaries == 0 => ctor.clone(),
            _ => self.with_dictionaries(dictionaries, code, self.current.dicts),
        };
        self.slots.code.insert(slot.clone(), code);
    }

    /// Rigid variables for the generalized variables of an annotation. Those that are written have the same names in
    /// the annotations inside the body.
    fn fix(&mut self, generics: &[TypeId]) -> Vec<(TypeId, TypeId)> {
        let mut pairs = Vec::new();
        for g in generics {
            let hint = self.types.hint_of(*g);
            let r = self.types.rigid(hint.clone());
            if let Some(name) = hint {
                self.current.type_vars.named.push((name, r));
            }
            pairs.push((*g, r));
        }
        pairs
    }

    /// Every implementation that the body needs for a type variable must be named in `where`.
    fn check_declared(&mut self, name: &str, declared: &[Where], arguments: &[Need], pos: Pos) -> Checked<()> {
        let mut allowed = Vec::new();
        for w in declared {
            for (name, pos) in &w.names {
                let Some(group) = self.group_named(name) else {
                    return fail("E0426", *pos, format!("`where ... has {name}`: `{name}` is not a name with per-type implementations"));
                };
                allowed.push((w.var.clone(), group));
            }
        }
        for (group, ty) in arguments {
            let declaration = self.groups[*group].ty;
            // the name of the rigid variable at the hole: `a`, or `m` of `m a`
            let var = self.trial(|c| {
                let instance = c.instantiate_type(declaration);
                c.types.unify(instance.ty, *ty).ok()?;
                let hole = instance.vars.iter().find(|(g, _)| c.types.is_hole(*g))?.1;
                let head = match c.types.view(hole) {
                    Type::App(f, _) => c.types.view(f),
                    other => other,
                };
                match head {
                    Type::Rigid(name) => Some(name),
                    _ => None,
                }
            });
            if let Some(var) = var.filter(|v| !allowed.contains(&(v.clone(), *group))) {
                let needed = last_part(&self.groups[*group].name);
                return fail("E0425", pos, format!("`{name}` uses `{needed}` for the type variable `{var}`, so its annotation needs `where {var} has {needed}`"));
            }
        }
        Ok(())
    }

    // ---- implementations ----

    pub fn new_implementation(&mut self, group: GroupId, ty: TypeId, slot: Name) -> ImplId {
        let generics = self.types.generic_vars(ty);
        let id = self.impls.add(Implementation {
            slot,
            scheme: Scheme { ty, needs: Vec::new() },
            generics,
            rigids: Vec::new(),
            state: ImplState::Done,
            body: None,
            pending: Vec::new(),
            self_uses: Vec::new(),
            dicts: None,
        });
        self.groups[group].impls.push(id);
        id
    }

    /// Checks the body of an implementation. The implementations it uses are chosen later (`finish_implementation`),
    /// when the types of all implementations are known. `name`: as it is written.
    pub fn check_implementation(&mut self, id: ImplId, name: &str, value: &Expr) -> Checked<()> {
        self.begin_definition();
        let generics = self.impls[id].generics.clone();
        let pairs = self.fix(&generics);
        let ty = self.impls[id].scheme.ty;
        let expected = self.types.substitute(ty, &pairs);
        let (ty, code) = self.infer(value)?;
        let what = format_args!("the type of the implementation of `{name}` does not match");
        self.annotation_at(expected, ty, value.pos, what)?;
        self.finish_applications()?;
        let pending = std::mem::take(&mut self.current.pending);
        let dicts = self.current.dicts;
        let implementation = &mut self.impls[id];
        implementation.rigids = pairs.into_iter().map(|(_, r)| r).collect();
        implementation.pending = pending;
        implementation.body = Some(code);
        implementation.dicts = Some(dicts);
        implementation.state = ImplState::Pending;
        implementation.self_uses.clear();
        self.end_definition();
        Ok(())
    }
}
