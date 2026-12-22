//! The check of the prelude: a list of items in order, where a definition can use only what is before it (and
//! annotated definitions, themselves).

use super::core::*;
use super::define::{Annotated, Plain};
use super::state::*;
use super::tree::*;
use super::types::*;
use std::collections::HashMap;
use std::rc::Rc;

impl Checker {
    /// Takes what a tree has besides its definitions.
    pub fn add_declarations(&mut self, tree: &mut Tree) {
        self.sources.append(&mut tree.sources);
        for sum in tree.sums.drain(..) {
            match self.sums.iter_mut().find(|s| s.name == sum.name) {
                Some(old) => *old = sum,
                None => self.sums.push(sum),
            }
        }
        self.operations.extend(tree.operations.drain(..));
        self.uncommon_fields.extend(tree.uncommon_fields.drain(..));
        let builtins = tree.builtins.drain(..);
        self.builtins.extend(builtins.map(|b| (b.name, BuiltinValue { is_io: b.is_io, ty: BuiltinType::Written(b.ty) })));
        self.externs.append(&mut tree.externs);
        self.list_ctors();
    }

    pub fn check_prelude(&mut self, mut tree: Tree) -> Checked<()> {
        self.add_declarations(&mut tree);
        let mut annotations = HashMap::new();
        // derived implementations of names that are declared later
        let mut waiting: HashMap<&Name, Vec<&Item>> = HashMap::new();
        for item in &tree.items {
            match &item.kind {
                ItemKind::Type(value) => self.define_type(&item.name, value)?,
                ItemKind::Effect(arity) => {
                    let effect = self.new_effect(item.name.clone(), *arity);
                    self.type_names.insert(item.name.clone(), effect);
                }
                ItemKind::Annotation { ty, needs } => {
                    let scheme = Scheme { ty: self.annotation(ty)?, needs: Vec::new() };
                    annotations.insert(&item.name, (Rc::new(scheme), needs));
                }
                ItemKind::Declaration(ty) => {
                    let ty = self.declaration(ty, item.pos)?;
                    let group = self.groups.add(Group { name: item.name.clone(), space: None, ty, impls: Vec::new() });
                    self.values.insert(item.name.clone(), Entry::Group(group));
                    for item in waiting.remove(&item.name).unwrap_or_default() {
                        self.check_prelude_implementation(group, item)?;
                    }
                }
                ItemKind::Implementation { .. } => match self.values.get(&item.name) {
                    Some(Entry::Group(group)) => self.check_prelude_implementation(*group, item)?,
                    _ => waiting.entry(&item.name).or_default().push(item),
                },
                ItemKind::Def { value, .. } => {
                    let annotation = annotations.get(&item.name).map(|(scheme, needs)| (scheme.clone(), &needs[..]));
                    self.check_prelude_definition(item, value, annotation)?;
                }
                ItemKind::Deprecated(_) => (),
                ItemKind::Namespace(_) => unreachable!("the names of the prelude are flat"),
            }
        }
        assert!(waiting.is_empty(), "an implementation in the prelude has no declaration");
        self.in_prelude = false;
        Ok(())
    }

    fn check_prelude_definition(
        &mut self,
        item: &Item,
        value: &ExprRef,
        annotation: Option<(Rc<Scheme>, &[Where])>,
    ) -> Checked<()> {
        let value = self.expand_definition(value)?;
        let slot = self.slots.add(format!("prelude:{}", item.name));
        match annotation {
            Some((scheme, declared)) => {
                let ctor = self.ctors.get(&item.name).filter(|c| c.sum.path.is_none()).cloned();
                let ctor = ctor.map(|c| self.ctor_code(&c, item.pos));
                let d = Annotated { name: item.name.clone(), short_name: None, scheme, declared, value, slot, ctor };
                let def = self.check_annotated(&d)?;
                self.values.insert(item.name.clone(), Entry::Def(def));
            }
            None => {
                let (name, short_name) = (item.name.clone(), item.name.clone());
                let pos = value.pos;
                self.check_plain(&[Plain { name, pos, value, slot, ctor: None, space: None, short_name }])?;
            }
        }
        Ok(())
    }

    fn check_prelude_implementation(&mut self, group: GroupId, item: &Item) -> Checked<()> {
        let ItemKind::Implementation { ty, value, .. } = &item.kind else { unreachable!("not an implementation") };
        let value = self.expand_definition(value)?;
        let ty = self.implementation_type(group, ty, item.pos)?;
        let slot = self.slots.add(format!("{} @{}", item.name, self.types.show(ty)));
        self.check_overlap(group, &item.name, ty, item.pos)?;
        let id = self.new_implementation(group, ty, slot);
        self.check_implementation(id, &item.name, &value)?;
        self.current.level = Level::DEFINITION;
        self.finish_implementation(id)?;
        self.current.level = Level::TOP;
        Ok(())
    }

    /// The code of a constructor: a constant or a function. Strict fields are evaluated when the value is made.
    pub fn ctor_code(&mut self, c: &CtorRef, pos: Pos) -> CoreRef {
        let ctor = &c.sum.ctors[c.index];
        let make = Core::Con(ctor.name.clone(), pos);
        if !ctor.strict.contains(&true) {
            return make.into();
        }
        let params: Vec<_> = (0..ctor.arity).map(|_| self.new_local()).collect();
        let args = params.iter().map(|p| Core::Local(*p, pos).into()).collect();
        let mut code: CoreRef = Core::App(make.into(), args, pos).into();
        for (p, strict) in params.iter().zip(&ctor.strict).rev() {
            if *strict {
                code = Core::prim("#strict", vec![Core::Local(*p, pos).into(), code], pos);
            }
        }
        Core::Lam(params, code).into()
    }
}
