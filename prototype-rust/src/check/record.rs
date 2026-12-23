//! What an editor asks about: where the names of a program are defined and used, with their types.

use super::infer::Typed;
use super::names::{full_name, last_part, FoundValue};
use super::state::{Binding, Checked, Checker};
use super::tree::{ItemKind, Namespace, Pos};
use super::types::{Name, TypeId};

/// What a name refers to.
#[derive(Clone, PartialEq, Debug)]
pub enum Target {
    /// a binding inside an expression, by its place
    Local(Pos),
    /// a definition of the program, by its full name
    Global(Name),
    Prelude,
}

#[derive(Clone)]
pub struct Use {
    pub pos: Pos,
    /// as it is written, or as it was inserted
    pub name: Name,
    pub target: Target,
    pub ty: TypeId,
}

/// A binding inside an expression.
#[derive(Clone)]
pub struct Local {
    pub pos: Pos,
    pub name: Name,
    pub ty: TypeId,
}

/// The rounds of the check find the same uses and bindings again; the last ones have the final types.
#[derive(Clone, Default)]
pub struct Record {
    pub uses: Vec<Use>,
    pub locals: Vec<Local>,
    /// the full names of values and types, and their places
    pub definitions: Vec<(Name, Pos)>,
    /// `Outcome::report`, also when the entry has an error
    pub report: Vec<(Name, String)>,
}

impl Checker {
    pub(super) fn record_definitions(&mut self, namespaces: &[Namespace]) {
        let Some(record) = &mut self.record else { return };
        fn add(ns: &Namespace, is_kind: fn(&ItemKind) -> bool, definitions: &mut Vec<(Name, Pos)>) {
            let items = ns.items.iter().filter(|i| is_kind(&i.kind) && !i.name.starts_with('#'));
            definitions.extend(items.map(|i| (full_name(&ns.path, &i.name), i.pos)));
            for item in &ns.items {
                if let ItemKind::Namespace(inner) = &item.kind {
                    add(inner, is_kind, definitions);
                }
            }
        }
        let is_value = |k: &ItemKind| matches!(k, ItemKind::Def { .. } | ItemKind::Declaration(_));
        let is_type = |k: &ItemKind| matches!(k, ItemKind::Type(_) | ItemKind::Effect(_));
        namespaces.iter().for_each(|ns| add(ns, is_value, &mut record.definitions));
        namespaces.iter().for_each(|ns| add(ns, is_type, &mut record.definitions));
    }

    pub(super) fn record_locals(&mut self, bindings: &[Binding]) {
        let Some(record) = &mut self.record else { return };
        let written = bindings.iter().filter(|b| !b.name.starts_with('#'));
        record.locals.extend(written.map(|b| Local { pos: b.pos, name: b.name.clone(), ty: b.ty }));
    }

    pub(super) fn record_local_use(&mut self, name: &Name, pos: Pos, binding: Pos, ty: TypeId) {
        if let Some(record) = &mut self.record {
            record.uses.push(Use { pos, name: name.clone(), target: Target::Local(binding), ty });
        }
    }

    /// Checks the use of a name that is not local, and records it.
    pub(super) fn infer_found(&mut self, found: Option<FoundValue>, name: &Name, pos: Pos) -> Checked<Typed> {
        let space = found.as_ref().and_then(|f| f.space);
        let typed = self.infer_entry(found.map(|f| f.entry), name, pos, true)?;
        if let Some(record) = &mut self.record {
            let target = match space {
                Some(s) => Target::Global(full_name(&self.spaces[s].path, last_part(name))),
                None => Target::Prelude,
            };
            record.uses.push(Use { pos, name: name.clone(), target, ty: typed.0 });
        }
        Ok(typed)
    }
}
