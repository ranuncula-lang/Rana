//! The choice of implementations. At the end of a definition each placeholder (a use of a name with implementations)
//! is resolved: a type that is known where the declaration has its hole chooses an implementation, and a type
//! variable there makes a dictionary argument of the definition.

use super::annotate::with_types_after_at;
use super::core::*;
use super::names::last_part;
use super::state::*;
use super::tree::Pos;
use super::types::*;
use crate::nest;

/// An implementation can need others, which need others, up to this depth.
const MAX_DEPTH: usize = 64;

/// Which types with a type variable at the hole can become a dictionary argument.
pub enum Deferrable {
    /// those with a variable that will be generalized (a definition without annotation)
    Generalized,
    /// those whose variables are all among the rigid variables of the annotation
    Rigid(Vec<TypeId>),
    /// none (the entry of a program)
    None,
}

/// What is at the hole of a declaration, for the errors.
#[derive(Clone, Copy)]
enum HoleKind {
    Computation,
    Function,
    Other,
}

impl Checker {
    /// Resolves placeholders, and gives the implementations that become dictionary arguments, in order.
    /// `inside`: the implementation whose body is being resolved, which may use itself.
    pub fn select_all(
        &mut self,
        placeholders: &[PlaceholderId],
        deferrable: &Deferrable,
        inside: Option<ImplId>,
    ) -> Checked<Vec<Need>> {
        let open = |p: &&PlaceholderId| {
            let p = &self.placeholders[**p];
            !p.is_self && self.holes[p.hole].is_none()
        };
        let open: Vec<_> = placeholders.iter().filter(open).copied().collect();
        let mut arguments = Vec::new();
        for p in open {
            self.select(p, deferrable, inside, &mut arguments)?;
        }
        Ok(arguments)
    }

    fn select(
        &mut self,
        p: PlaceholderId,
        deferrable: &Deferrable,
        inside: Option<ImplId>,
        arguments: &mut Vec<Need>,
    ) -> Checked<()> {
        let _level = nest::level()?;
        let Placeholder { group, ty, pos, .. } = self.placeholders[p];
        let group = group.expect("a use of a name with implementations");
        if let Some(own) = inside {
            if self.groups[group].impls.contains(&own) && self.uses_itself(own, ty) {
                return self.choose(p, own, inside).map(|_| ());
            }
        }
        if self.hole_is_variable(group, ty) {
            let holes = self.types.holes(self.groups[group].ty).len();
            if holes > 1 {
                let (name, ty) = (&self.groups[group].name, self.types.show(ty));
                let example = with_types_after_at(last_part(name), holes);
                return fail("E0565", pos, format!("`{name}`: the types of its holes are not all decided here (the type is `{ty}`); write them with `@`, such as `{example}`, or write the type of the argument (`(x Num)` in the parameters of the lambda)"));
            }
            if !self.some_implementation_fits(group, ty) {
                let (name, ty) = (&self.groups[group].name, self.types.show(ty));
                return fail("E0463", pos, format!("no implementation of `{name}` matches the type `{ty}` (it matches none of the implementation types)"));
            }
            if !self.can_defer(ty, deferrable) {
                let (name, ty) = (&self.groups[group].name, self.types.show(ty));
                return fail("E0464", pos, format!("`{name}`: type variables remain in the type `{ty}`, so no implementation can be selected"));
            }
            self.pass_dictionary(p, group, ty, arguments);
            return Ok(());
        }
        match self.matching(group, ty)[..] {
            [chosen] => {
                for needed in self.choose(p, chosen, inside)? {
                    self.select(needed, deferrable, inside, arguments)?;
                }
                Ok(())
            }
            [] => self.no_implementation(p, group, ty),
            ref several => {
                let (name, ty) = (&self.groups[group].name, self.types.show(ty));
                fail("E0467", pos, format!("`{name}`: the type `{ty}` matches {} implementations, and one cannot be chosen", several.len()))
            }
        }
    }

    /// The error for a type that no implementation fits.
    fn no_implementation(&mut self, p: PlaceholderId, group: GroupId, ty: TypeId) -> Checked<()> {
        let Placeholder { pos, packing, .. } = self.placeholders[p];
        let name = self.groups[group].name.clone();
        if !self.unifying(group, ty).is_empty() {
            let ty = self.types.show(ty);
            return fail("E0465", pos, format!("`{name}`: the type `{ty}` is not an instance of any implementation type, so no implementation can be selected"));
        }
        let (kind, at) = self.type_at_hole(group, ty);
        if let Some(Packing { has, value }) = packing {
            let (has, value) = (self.types.decls[has].name.clone(), self.types.show(value));
            return if value == at {
                fail("E0560", pos, format!("`{at}` has no implementation of `{name}`, so it cannot be packed as `{has}`"))
            } else {
                fail("E0561", pos, format!("`{at}` has no implementation of `{name}`, which `{value}` needs to be packed as `{has}`"))
            };
        }
        match (kind, &*name, &*at) {
            (HoleKind::Computation, ..) => fail("E0552", pos, format!("`{name}` has no implementation for the type `{at}` (an `Eff` value is a computation, not its result: take its result with `<-` in a `do`)")),
            (HoleKind::Function, "inspect" | "display", _) => {
                fail("E0554", pos, format!("`{name}` has no implementation for the function type `{at}` (is an argument missing?)"))
            }
            (_, "+", "Text") => fail("E0568", pos, "`+` adds only numbers (A68-27): join texts with `cat`"),
            (_, "List.sum" | "Array.sum", "Text") => {
                fail("E0569", pos, format!("`{name}` has no implementation for the type `Text`: join texts with `Text.join \"\"`"))
            }
            _ => fail("E0466", pos, format!("`{name}` has no implementation for the type `{at}`")),
        }
    }

    /// The type where the declaration has its hole, or the whole type if there is no such place.
    fn type_at_hole(&mut self, group: GroupId, ty: TypeId) -> (HoleKind, String) {
        let declared = self.groups[group].ty;
        let found = self.trial(|c| {
            let instance = c.instantiate_type(declared);
            c.types.unify(instance.ty, ty).ok()?;
            let holes: Vec<_> = instance.vars.iter().filter(|(g, _)| c.types.is_hole(*g)).collect();
            let [(_, at)] = holes[..] else { return None };
            let kind = match c.types.view(*at) {
                Type::Con(d, _) if d == c.builtin.eff => HoleKind::Computation,
                Type::Fun(..) => HoleKind::Function,
                _ => HoleKind::Other,
            };
            Some((kind, c.types.show(*at)))
        });
        found.unwrap_or_else(|| (HoleKind::Other, self.types.show(ty)))
    }

    /// The placeholder becomes a dictionary argument of the definition. Two uses at the same type share one.
    fn pass_dictionary(&mut self, p: PlaceholderId, group: GroupId, ty: TypeId, arguments: &mut Vec<Need>) {
        let known = arguments.iter().position(|(g, t)| *g == group && self.types.same(*t, ty));
        let index = known.unwrap_or_else(|| {
            arguments.push((group, ty));
            arguments.len() - 1
        });
        let Placeholder { hole, dicts, pos, .. } = self.placeholders[p];
        let argument = self.dictionary(dicts, index);
        self.fill(hole, Core::Local(argument, pos).into());
    }

    // ---- comparing a type with the implementations ----

    /// Whether the type `ty` has a type variable where the declaration of the group has a hole.
    fn hole_is_variable(&mut self, group: GroupId, ty: TypeId) -> bool {
        let declared = self.groups[group].ty;
        self.trial(|c| {
            let instance = c.instantiate_type(declared);
            if c.types.unify(instance.ty, ty).is_err() {
                return true;
            }
            instance.vars.iter().any(|(generic, v)| {
                c.types.is_hole(*generic) && matches!(c.types.view(*v), Type::Var(_) | Type::Rigid(_))
            })
        })
    }

    /// The implementations whose types have `ty` as an instance. The variables of `ty` stay as they are.
    pub fn matching(&mut self, group: GroupId, ty: TypeId) -> Vec<ImplId> {
        self.trial(|c| {
            let fixed: Vec<_> = c.types.free_vars(ty).into_iter().map(|v| (v, c.types.rigid(None))).collect();
            let ty = c.types.substitute(ty, &fixed);
            c.unifying(group, ty)
        })
    }

    /// Whether some implementation could be chosen if the variables of `ty` were known.
    fn some_implementation_fits(&mut self, group: GroupId, ty: TypeId) -> bool {
        self.trial(|c| {
            let level = c.current.level;
            let open: Vec<_> = c.types.rigids(ty).into_iter().map(|r| (r, c.types.fresh(level))).collect();
            let ty = c.types.substitute(ty, &open);
            !c.unifying(group, ty).is_empty()
        })
    }

    fn unifying(&mut self, group: GroupId, ty: TypeId) -> Vec<ImplId> {
        let mut found = self.groups[group].impls.clone();
        found.retain(|i| {
            let implemented = self.impls[*i].scheme.ty;
            self.trial(|c| {
                let instance = c.instantiate_type(implemented).ty;
                c.types.unify(instance, ty).is_ok()
            })
        });
        found
    }

    /// Whether an implementation is used in its own body at its own type.
    fn uses_itself(&mut self, own: ImplId, ty: TypeId) -> bool {
        let Implementation { scheme, generics, rigids, .. } = self.impls[own].clone();
        self.trial(|c| {
            let instance = c.instantiate_type(scheme.ty);
            c.types.unify(instance.ty, ty).is_ok()
                && generics.iter().zip(&rigids).all(|(g, r)| match instance.var(*g) {
                    Some(v) => c.types.prune(v) == *r,
                    None => true,
                })
        })
    }

    fn can_defer(&mut self, ty: TypeId, deferrable: &Deferrable) -> bool {
        let vars = self.types.free_vars(ty);
        match deferrable {
            Deferrable::Generalized => vars.iter().any(|v| self.types.level_of(*v) > Level::TOP),
            Deferrable::Rigid(rigids) => vars.is_empty() && self.types.rigids(ty).iter().any(|r| rigids.contains(r)),
            Deferrable::None => false,
        }
    }

    // ---- using an implementation ----

    /// Fills the placeholder with the implementation. Gives new placeholders for the implementations it needs.
    fn choose(&mut self, p: PlaceholderId, chosen: ImplId, inside: Option<ImplId>) -> Checked<Vec<PlaceholderId>> {
        let _level = nest::level()?;
        if self.impls[chosen].state == ImplState::Pending {
            self.finish_implementation(chosen)?;
        }
        if self.impls[chosen].state == ImplState::Solving && inside == Some(chosen) {
            return self.use_inside_itself(p, chosen).map(|_| Vec::new());
        }
        // implementations that use each other: what `chosen` needs is known from the round before
        let is_known = self.impls[chosen].state == ImplState::Done;
        let Placeholder { hole, ty, pos, dicts, depth, packing, .. } = self.placeholders[p];
        let scheme = self.impls[chosen].scheme.clone();
        let instance = self.instantiate(self.current.level, &scheme);
        self.unify_fitting(instance.ty, ty)?;
        if is_known && !instance.needs.is_empty() && depth + 1 > MAX_DEPTH {
            let name = &self.groups[instance.needs[0].0].name;
            return fail("E0462", pos, format!("resolving the implementation of `{name}` does not terminate (the type required by the implementation is not smaller than the original type)"));
        }
        let mut needed = Vec::new();
        for (group, ty) in instance.needs {
            let q = self.new_placeholder(Some(group), ty, pos, depth + 1);
            self.placeholders[q].dicts = dicts;
            self.placeholders[q].packing = packing;
            needed.push(q);
        }
        let args = needed.iter().map(|q| self.hole_of(*q)).collect();
        self.fill(hole, Core::apply(Core::Global(self.impls[chosen].slot.clone(), pos), args, pos));
        Ok(needed)
    }

    /// An implementation used in its own body gets its own dictionary arguments, so it must be at the same type.
    fn use_inside_itself(&mut self, p: PlaceholderId, own: ImplId) -> Checked<()> {
        let Placeholder { ty, pos, group, .. } = self.placeholders[p];
        let Implementation { scheme, generics, rigids, .. } = self.impls[own].clone();
        let instance = self.instantiate_type(scheme.ty);
        self.unify_fitting(instance.ty, ty)?;
        for (g, r) in generics.iter().zip(rigids) {
            if instance.var(*g).is_some_and(|v| self.types.prune(v) != r) {
                let name = &self.groups[group.expect("a use of a name with implementations")].name;
                return fail("E0461", pos, format!("inside an implementation of `{name}`, it cannot call itself at a different type (polymorphic recursion; see the reference section on polymorphic recursion)"));
            }
        }
        self.impls[own].self_uses.push(p);
        Ok(())
    }

    /// Resolves the placeholders in the body of an implementation, which gives the implementations it needs.
    pub fn finish_implementation(&mut self, id: ImplId) -> Checked<()> {
        let _levels = nest::levels(2)?;
        if self.impls[id].state != ImplState::Pending {
            return Ok(());
        }
        self.impls[id].state = ImplState::Solving;
        let Implementation { slot, generics, rigids, pending, body, dicts, .. } = self.impls[id].clone();
        let arguments = self.select_all(&pending, &Deferrable::Rigid(rigids.clone()), Some(id))?;
        let pairs: Vec<_> = rigids.into_iter().zip(generics).collect();
        let needs: Vec<_> = arguments.iter().map(|(g, t)| (*g, self.types.substitute(*t, &pairs))).collect();
        let count = needs.len();
        self.impls[id].scheme.needs = needs;
        let (body, dicts) = (body.expect("a checked body"), dicts.expect("a checked body"));
        let code = self.with_dictionaries(count, body, dicts);
        self.slots.code.insert(slot.clone(), code);
        let self_uses = std::mem::take(&mut self.impls[id].self_uses);
        self.fill_self_uses(&self_uses, &slot, count);
        self.impls[id].state = ImplState::Done;
        Ok(())
    }

    // ---- overlapping implementations ----

    /// No type may have two implementations of a name. `name`: as it is written.
    pub fn check_overlap(&mut self, group: GroupId, name: &str, ty: TypeId, pos: Pos) -> Checked<()> {
        for other in self.groups[group].impls.clone() {
            let other = self.impls[other].scheme.ty;
            if self.types.same_shape(other, ty) {
                let ty = self.types.show(ty);
                return fail("E0469", pos, format!("`{name}` has two implementations for the type `{ty}` (see the reference section on coherence)"));
            }
            let overlap = self.trial(|c| {
                let (a, b) = (c.instantiate_type(other).ty, c.instantiate_type(ty).ty);
                c.types.unify(a, b).is_ok()
            });
            if overlap {
                let [ty, other] = [ty, other].map(|t| self.types.show(t));
                return fail("E0470", pos, format!("`{name}`: the implementation `{ty}` overlaps with the implementation `{other}` (see the reference section on coherence)"));
            }
        }
        Ok(())
    }
}
