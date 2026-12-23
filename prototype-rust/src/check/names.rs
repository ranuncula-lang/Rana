//! Names: what they look like, and what they refer to in the namespaces of a program and in the prelude.

use super::annotate::NamedType;
use super::state::*;
use super::tree::{Item, ItemKind, Pos};
use super::types::Name;
use crate::diag::Warning;
use std::collections::{HashMap, HashSet};

/// Names that expansion inserts: a name of the prelude, and a full name from the root.
pub const PRELUDE: &str = "#prelude.";
pub const ROOT: &str = "#root.";

/// The types that a program cannot define.
pub const RESERVED_TYPES: [&str; 10] =
    ["Type", "Num", "Float", "Text", "Bytes", "Array", "Io", "->", "Sum", "Fields"];

/// The types whose names cannot be those of namespaces.
pub const CORE_TYPES: [&str; 8] = ["Type", "Num", "Float", "Text", "Bytes", "Array", "Io", "Eff"];

/// The namespaces of the prelude.
pub const PRELUDE_SPACES: [&str; 26] = [
    "Num", "Float", "Text", "Bytes", "Array", "List", "Map", "Set", "Maybe", "Result", "Math", "Io", "Path", "Random",
    "Regex", "Debug", "Test", "Run", "Pair", "Rana", "Http", "Request", "Response", "Json", "Url", "Time",
];

/// What follows a prefix, if anything does.
pub fn after<'a>(prefix: &str, name: &'a str) -> Option<&'a str> {
    name.strip_prefix(prefix).filter(|rest| !rest.is_empty())
}

pub fn last_part(name: &str) -> &str {
    name.rsplit('.').next().unwrap_or(name)
}

/// A name without the prefixes that expansion inserts.
pub fn shown(name: &str) -> &str {
    after(ROOT, name).or_else(|| after(PRELUDE, name)).unwrap_or(name)
}

/// A name without the prefix that marks the root.
pub fn from_root(name: &str) -> &str {
    after(ROOT, name).unwrap_or(name)
}

pub fn full_name(path: &[Name], name: &str) -> Name {
    let mut full = String::new();
    for part in path {
        full.push_str(part);
        full.push('.');
    }
    full.push_str(name);
    full.into()
}

/// `Num`, `_Hidden`, `A.B`, `->`; the others are type variables.
pub fn is_type_name(name: &str) -> bool {
    name == "->" || is_capitalized(name) || (name.contains('.') && is_capitalized(last_part(name)))
}

pub fn is_capitalized(name: &str) -> bool {
    name.strip_prefix('_').unwrap_or(name).starts_with(|c: char| c.is_ascii_uppercase())
}

/// The k of `%k`.
pub fn parameter_number(name: &str) -> Option<usize> {
    let digits = after("%", name)?;
    if digits.starts_with('0') || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    Some(digits.parse().unwrap_or(usize::MAX))
}

/// A namespace of the program.
#[derive(Clone)]
pub struct Space {
    pub path: Vec<Name>,
    pub parent: Option<SpaceId>,
    /// the names of its values, known before the values are checked
    pub declared: HashSet<Name>,
    pub values: HashMap<Name, Entry>,
    pub types: HashMap<Name, NamedType>,
    /// in the order they are written
    pub children: Vec<(Name, SpaceId)>,
}

impl Space {
    pub fn new(path: Vec<Name>, parent: Option<SpaceId>) -> Self {
        Space {
            path,
            parent,
            declared: HashSet::new(),
            values: HashMap::new(),
            types: HashMap::new(),
            children: Vec::new(),
        }
    }

    /// Notes the names of the values in `items`.
    pub fn declare(&mut self, items: &[Item]) {
        let values = items.iter().filter(|i| matches!(i.kind, ItemKind::Def { .. } | ItemKind::Declaration(_)));
        self.declared.extend(values.map(|i| i.name.clone()));
    }

    pub fn child(&self, name: &str) -> Option<SpaceId> {
        self.children.iter().find(|(n, _)| **n == *name).map(|(_, id)| *id)
    }
}

/// Something found in a namespace.
pub struct Found<A> {
    pub item: A,
    pub space: SpaceId,
    /// whether the name was written with a namespace
    qualified: bool,
}

/// A value, and its namespace (None in the prelude).
pub struct FoundValue {
    pub entry: Entry,
    pub space: Option<SpaceId>,
}

impl Checker {
    /// Looks a name up from the namespace `from`: a name with dots from the nearest namespace that holds its first
    /// part, another name in the namespaces from the inside out.
    pub fn lookup<A>(&self, get: impl Fn(&Space, &str) -> Option<A>, from: SpaceId, name: &str) -> Option<Found<A>> {
        if let Some(full) = after(ROOT, name) {
            return self.descend(get, self.root, full);
        }
        if let Some((first, _)) = name.split_once('.') {
            return self.descend(get, self.owner(from, first)?, name);
        }
        let mut space = from;
        while space != self.root {
            if let Some(item) = get(&self.spaces[space], name) {
                return Some(Found { item, space, qualified: false });
            }
            space = self.spaces[space].parent?;
        }
        None
    }

    fn descend<A>(&self, get: impl Fn(&Space, &str) -> Option<A>, start: SpaceId, name: &str) -> Option<Found<A>> {
        let mut space = start;
        let mut rest = name;
        while let Some((first, others)) = rest.split_once('.') {
            space = self.spaces[space].child(first)?;
            rest = others;
        }
        if space == start {
            return None;
        }
        get(&self.spaces[space], rest).map(|item| Found { item, space, qualified: true })
    }

    /// The nearest namespace around `from` that holds the namespace `child`.
    fn owner(&self, from: SpaceId, child: &str) -> Option<SpaceId> {
        let mut space = Some(from);
        while let Some(s) = space {
            if self.spaces[s].child(child).is_some() {
                return Some(s);
            }
            space = self.spaces[s].parent;
        }
        None
    }

    /// `lookup` for a name written at `pos`: a private name (`_x`) can be used only inside its namespace, and the use
    /// of a deprecated one gives a warning.
    pub fn lookup_at<A>(
        &mut self,
        get: impl Fn(&Space, &str) -> Option<A>,
        from: SpaceId,
        name: &str,
        pos: Pos,
    ) -> Checked<Option<Found<A>>> {
        let found = self.lookup(get, from, name);
        if let Some(f) = &found {
            let (path, last) = (&self.spaces[f.space].path, last_part(name));
            if !self.spaces[from].path.starts_with(path) {
                if let Some(description) = self.deprecated.get(&(f.space, last.into())) {
                    let msg = format!("{} is deprecated. {description}", full_name(path, last));
                    self.warnings.push(Warning { pos, code: "W0001", msg });
                }
                if f.qualified && last.starts_with('_') {
                    let (name, space) = (from_root(name), path.join("."));
                    return fail("E0445", pos, format!("`{name}` is a private name (it starts with `_`) and cannot be referenced from outside the namespace `{space}`"));
                }
            }
        }
        Ok(found)
    }

    /// Whether a namespace of the program hides the namespace of the prelude in `name`.
    pub fn hidden_prelude(&self, name: &str) -> bool {
        match (name.split_once('.'), self.space) {
            (Some((first, _)), Some(space)) => self.owner(space, first).is_some(),
            _ => false,
        }
    }

    /// What the name of a value refers to: in the namespaces of the program, then in the prelude.
    pub fn value(&self, name: &str) -> Option<Entry> {
        let Some(space) = self.space else { return self.values.get(name).cloned() };
        match self.lookup(|s, n| s.values.get(n).cloned(), space, name) {
            Some(found) => Some(found.item),
            None => self.prelude_value(name),
        }
    }

    /// `value` for a name written at `pos`.
    pub fn value_at(&mut self, name: &str, pos: Pos) -> Checked<Option<FoundValue>> {
        let found = match self.space {
            Some(space) => self.lookup_at(|s, n| s.values.get(n).cloned(), space, name, pos)?,
            None => None,
        };
        Ok(match found {
            Some(f) => Some(FoundValue { entry: f.item, space: Some(f.space) }),
            None => self.prelude_value(name).map(|entry| FoundValue { entry, space: None }),
        })
    }

    fn prelude_value(&self, name: &str) -> Option<Entry> {
        if after(ROOT, name).is_some() || self.hidden_prelude(name) {
            None
        } else {
            self.values.get(name).cloned()
        }
    }

    /// The group that a name written in a `where` or a `(has ...)` refers to.
    pub fn group_named(&self, name: &str) -> Option<GroupId> {
        match self.value(name) {
            Some(Entry::Group(g)) => Some(g),
            _ => None,
        }
    }
}
