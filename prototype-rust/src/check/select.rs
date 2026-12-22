//! The choice of implementations. At the end of a definition each placeholder (a use of a name with implementations)
//! is resolved: a type that is known where the declaration has its hole chooses an implementation, and a type
//! variable there makes a dictionary argument of the definition.

use super::core::*;
use super::state::*;
use super::tree::Pos;
use super::types::*;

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
        let Placeholder { group, ty, pos, .. } = self.placeholders[p];
        let group = group.expect("a use of a name with implementations");
        if let Some(own) = inside {
            if self.groups[group].impls.contains(&own) && self.uses_itself(own, ty) {
                return self.choose(p, own, inside).map(|_| ());
            }
        }
        if self.hole_is_variable(group, ty) {
            if self.types.holes(self.groups[group].ty).len() > 1 {
                return fail("E0565", pos);
            }
            if !self.some_implementation_fits(group, ty) {
                return fail("E0463", pos);
            }
            if !self.can_defer(ty, deferrable) {
                return fail("E0464", pos);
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
            [] => fail("E0466", pos),
            _ => fail("E0467", pos),
        }
    }

    /// The placeholder becomes a dictionary argument of the definition. Two uses at the same type share one.
    fn pass_dictionary(&mut self, p: PlaceholderId, group: GroupId, ty: TypeId, arguments: &mut Vec<Need>) {
        let known = arguments.iter().position(|(g, t)| *g == group && self.types.same(*t, ty));
        let index = known.unwrap_or_else(|| {
            arguments.push((group, ty));
            arguments.len() - 1
        });
        let Placeholder { hole, dicts, .. } = self.placeholders[p];
        let argument = self.dictionary(dicts, index);
        self.fill(hole, Core::Local(argument).into());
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
        if self.impls[chosen].state == ImplState::Pending {
            self.finish_implementation(chosen)?;
        }
        if self.impls[chosen].state == ImplState::Solving && inside == Some(chosen) {
            return self.use_inside_itself(p, chosen).map(|_| Vec::new());
        }
        // implementations that use each other: what `chosen` needs is known from the round before
        let is_known = self.impls[chosen].state == ImplState::Done;
        let Placeholder { hole, ty, pos, dicts, depth, .. } = self.placeholders[p];
        let scheme = self.impls[chosen].scheme.clone();
        let instance = self.instantiate(self.current.level, &scheme);
        self.types.unify(instance.ty, ty).expect("an implementation that matches");
        if is_known && !instance.needs.is_empty() && depth + 1 > MAX_DEPTH {
            return fail("E0462", pos);
        }
        let mut needed = Vec::new();
        for (group, ty) in instance.needs {
            let q = self.new_placeholder(Some(group), ty, pos, depth + 1);
            self.placeholders[q].dicts = dicts;
            needed.push(q);
        }
        let args = needed.iter().map(|q| self.hole_of(*q)).collect();
        self.fill(hole, Core::apply(Core::Global(self.impls[chosen].slot.clone()), args));
        Ok(needed)
    }

    /// An implementation used in its own body gets its own dictionary arguments, so it must be at the same type.
    fn use_inside_itself(&mut self, p: PlaceholderId, own: ImplId) -> Checked<()> {
        let Placeholder { ty, pos, .. } = self.placeholders[p];
        let Implementation { scheme, generics, rigids, .. } = self.impls[own].clone();
        let instance = self.instantiate_type(scheme.ty);
        self.types.unify(instance.ty, ty).expect("an implementation that matches");
        for (g, r) in generics.iter().zip(rigids) {
            if instance.var(*g).is_some_and(|v| self.types.prune(v) != r) {
                return fail("E0461", pos);
            }
        }
        self.impls[own].self_uses.push(p);
        Ok(())
    }

    /// Resolves the placeholders in the body of an implementation, which gives the implementations it needs.
    pub fn finish_implementation(&mut self, id: ImplId) -> Checked<()> {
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

    /// No type may have two implementations of a name.
    pub fn check_overlap(&mut self, group: GroupId, ty: TypeId, pos: Pos) -> Checked<()> {
        for other in self.groups[group].impls.clone() {
            let other = self.impls[other].scheme.ty;
            if self.types.same_shape(other, ty) {
                return fail("E0469", pos);
            }
            let overlap = self.trial(|c| {
                let (a, b) = (c.instantiate_type(other).ty, c.instantiate_type(ty).ty);
                c.types.unify(a, b).is_ok()
            });
            if overlap {
                return fail("E0470", pos);
            }
        }
        Ok(())
    }
}
