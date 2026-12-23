//! The names of the prelude and of the built-ins, and the answers about names: hover, definition and completion.

use super::text::{uri_of, word_start, Encoding};
use super::unit::{shown_name, Meaning, Unit};
use super::Files;
use rana_machine::message::Json;
use rana_machine::object;
use rana_machine::doc::{comment_above, prelude_comments, NOT_LISTED};
use rana_machine::driver::Prelude;
use rana_machine::source::Source;
use std::collections::{HashMap, HashSet};

/// The kinds of `CompletionItem`.
const VARIABLE: usize = 6;
const MODULE: usize = 9;

/// The names that every program has.
pub struct Initial {
    types: HashMap<String, String>,
    /// those that are not hidden, sorted
    names: Vec<String>,
    comments: HashMap<String, Vec<String>>,
}

impl Initial {
    pub fn new(prelude: &Prelude) -> Self {
        let mut checker = prelude.checker().clone();
        let all: HashSet<String> = checker.values.keys().chain(checker.builtins.keys()).map(|n| n.to_string()).collect();
        let types: HashMap<_, _> = all.into_iter().filter_map(|n| checker.type_text(&n).map(|ty| (n, ty))).collect();
        let is_shown = |n: &&String| !n.starts_with(['#', '_']) && !last(n).starts_with('_') && !NOT_LISTED.contains(&n.as_str());
        let mut names: Vec<String> = types.keys().filter(is_shown).cloned().collect();
        names.sort();
        Initial { types, names, comments: prelude_comments() }
    }

    fn type_of(&self, name: &str) -> Option<&str> {
        self.types.get(name).map(String::as_str)
    }
}

/// The last part of a full name.
fn last(name: &str) -> &str {
    name.rsplit_once('.').map_or(name, |(_, last)| last)
}

/// What the answers are made from.
pub struct Names<'a> {
    pub files: &'a Files,
    pub initial: &'a Initial,
    pub encoding: Encoding,
}

impl Names<'_> {
    fn source(&self, path: &str) -> Source {
        Source::new(path, &self.files.text(path))
    }

    /// The type and the comment of the name at an offset.
    pub fn hover(&self, unit: Option<&Unit>, path: &str, offset: usize) -> Json {
        let Some(unit) = unit else { return Json::Null };
        let Some(meaning) = unit.meaning(path, &self.source(path), offset) else { return Json::Null };
        let (lines, comment) = match meaning {
            Meaning::Local { place: (path, offset), name, ty } => {
                let name = shown_name(&self.source(&path), offset, &name).unwrap_or(name);
                (vec![format!("{name}: {ty}")], Vec::new())
            }
            Meaning::Global(name) => {
                let mut lines: Vec<_> = unit.types_of(&name).iter().map(|ty| format!("{name}: {ty}")).collect();
                let place = unit.definitions().find(|(n, _)| *n == name).map(|(_, place)| place);
                if lines.is_empty() {
                    lines.push(name);
                }
                (lines, place.map_or(Vec::new(), |(path, offset)| comment_above(&self.source(&path), offset)))
            }
            Meaning::Prelude(name) => {
                let line = self.initial.type_of(&name).map_or(name.clone(), |ty| format!("{name}: {ty}"));
                (vec![line], self.initial.comments.get(&name).cloned().unwrap_or_default())
            }
        };
        let mut text = format!("```rana\n{}\n```", lines.join("\n"));
        if !comment.is_empty() {
            text += &format!("\n\n{}", comment.join("\n"));
        }
        object! { "contents": object! { "kind": "markdown", "value": text } }
    }

    /// Where the name at an offset is defined.
    pub fn definition(&self, unit: Option<&Unit>, path: &str, offset: usize) -> Json {
        let Some(unit) = unit else { return Json::Null };
        let place = match unit.meaning(path, &self.source(path), offset) {
            Some(Meaning::Local { place, .. }) => Some(place),
            Some(Meaning::Global(name)) => unit.definitions().find(|(n, _)| *n == name).map(|(_, place)| place),
            _ => None,
        };
        let Some((path, offset)) = place else { return Json::Null };
        object! { "uri": uri_of(&path), "range": self.encoding.word_range(&self.source(&path), offset) }
    }

    /// The names that can stand at an offset.
    pub fn completion(&self, unit: Option<&Unit>, path: &str, offset: usize) -> Json {
        let text = self.source(path);
        let start = word_start(&text, offset);
        let typed = text.slice(start, offset);
        let mut items = Items { range: self.encoding.range(&text, start, offset), seen: HashSet::new(), list: Vec::new() };
        let definitions: Vec<_> = unit.into_iter().flat_map(Unit::definitions).filter(|(n, _)| !n.starts_with('#')).collect();
        let type_of = |full_name: &str| unit.and_then(|u| u.types_of(full_name).first().copied());
        if let Some(dot) = typed.rfind('.') {
            let program: Vec<_> = definitions.iter().map(|(name, _)| (*name, type_of(name))).collect();
            self.names_in(&typed[..=dot], &aliases(&self.files.text(path)), &program, &mut items);
        } else {
            // the last definition that starts before the offset
            let before = definitions.iter().filter(|(_, (p, at))| p == path && *at <= offset);
            let around = before.max_by_key(|(_, (_, at))| *at);
            if let Some(unit) = unit {
                let from = around.map_or(0, |(_, (_, at))| *at);
                for (name, ty) in unit.locals(path, &text, from, offset) {
                    items.add(&name, VARIABLE, Some(&ty));
                }
            }
            let namespace = around.and_then(|(name, _)| name.rsplit_once('.')).map_or("", |(namespace, _)| namespace);
            for (name, _) in &definitions {
                match seen_from(namespace, name) {
                    Seen::Name(short) => items.add(short, VARIABLE, type_of(name)),
                    Seen::Namespace(first) => items.add(first, MODULE, None),
                }
            }
            for name in &self.initial.names {
                match name.split_once('.') {
                    None => items.add(name, VARIABLE, self.initial.type_of(name)),
                    Some((namespace, _)) => items.add(namespace, MODULE, None),
                }
            }
        }
        object! { "isIncomplete": false, "items": items.list }
    }

    /// Adds the names that start with `typed`, which ends with a dot: full names, names behind an alias, and names as
    /// they are written inside a namespace. `program`: the full names of the program, and their types.
    fn names_in(&self, typed: &str, aliases: &[(String, String)], program: &[(&str, Option<&str>)], items: &mut Items) {
        let is_inside = |name: &str, prefix: &str| name.len() > prefix.len() && name.starts_with(prefix);
        let initial = || self.initial.names.iter().map(|name| (name.as_str(), self.initial.type_of(name)));
        for (name, ty) in initial().filter(|(name, _)| is_inside(name, typed)) {
            items.add(name, VARIABLE, ty);
        }
        for (alias, target) in aliases {
            let Some(rest) = typed.strip_prefix(alias.as_str()).filter(|rest| rest.starts_with('.')) else { continue };
            let prefix = format!("{target}{rest}");
            for (name, ty) in initial().chain(program.iter().copied()).filter(|(name, _)| is_inside(name, &prefix)) {
                items.add(&format!("{alias}{}", &name[target.len()..]), VARIABLE, ty);
            }
        }
        for (full_name, ty) in program {
            let starts = std::iter::once(0).chain(full_name.match_indices('.').map(|(dot, _)| dot + 1));
            for name in starts.map(|start| &full_name[start..]).filter(|name| is_inside(name, typed)) {
                items.add(name, VARIABLE, *ty);
            }
        }
    }
}

struct Items {
    /// what a chosen name takes the place of
    range: Json,
    seen: HashSet<String>,
    list: Vec<Json>,
}

impl Items {
    fn add(&mut self, name: &str, kind: usize, ty: Option<&str>) {
        if !self.seen.insert(name.to_string()) {
            return;
        }
        let edit = object! { "range": self.range.clone(), "newText": name };
        let mut item = vec![("label".to_string(), name.into()), ("kind".to_string(), kind.into()), ("textEdit".to_string(), edit)];
        item.extend(ty.map(|ty| ("detail".to_string(), ty.into())));
        self.list.push(Json::Object(item));
    }
}

/// How a definition is written in a namespace.
enum Seen<'a> {
    Name(&'a str),
    /// the first part of its name
    Namespace(&'a str),
}

fn seen_from<'a>(namespace: &str, full_name: &'a str) -> Seen<'a> {
    let (own, short) = full_name.rsplit_once('.').unwrap_or(("", full_name));
    let is_around = own.is_empty() || namespace.strip_prefix(own).is_some_and(|rest| rest.is_empty() || rest.starts_with('.'));
    if is_around {
        return Seen::Name(short);
    }
    // the parts that both have are left out
    let mut rest = full_name;
    for part in namespace.split('.') {
        match rest.strip_prefix(part).and_then(|r| r.strip_prefix('.')) {
            Some(inner) => rest = inner,
            None => break,
        }
    }
    Seen::Namespace(rest.split('.').next().unwrap_or(rest))
}

/// The aliases of namespaces, `Alias: Full.Name,`, and what they stand for. The text can have errors, so it is not
/// parsed.
fn aliases(text: &str) -> Vec<(String, String)> {
    let is_part = |part: &str| {
        part.starts_with(|c: char| c.is_ascii_uppercase())
            && part.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '?' | '!'))
    };
    let without_comment = |line| str::split(line, ';').next().unwrap_or(line);
    let items = text.split('\n').map(without_comment).flat_map(|line| line.split(['{', '}', '\t', '\r', ',']));
    let alias = |item: &str| {
        let (alias, target) = item.split_once(':')?;
        let (alias, target) = (alias.trim(), target.trim());
        (is_part(alias) && target.split('.').all(is_part)).then(|| (alias.to_string(), target.to_string()))
    };
    items.filter_map(alias).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aliases_are_found_in_text() {
        let found = aliases("G: Geo.Flat, x: Y,\nMain: { J: Json, ; K: L,\n a: 1 }");
        assert_eq!(found, [("G".to_string(), "Geo.Flat".to_string()), ("J".to_string(), "Json".to_string())]);
    }

    #[test]
    fn a_name_is_seen_from_a_namespace() {
        let seen = |namespace, name| match seen_from(namespace, name) {
            Seen::Name(name) => name.to_string(),
            Seen::Namespace(first) => format!("{first}."),
        };
        assert_eq!(seen("Main.A", "Main.x"), "x");
        assert_eq!(seen("Main", "Main.A.x"), "A.");
        assert_eq!(seen("Main", "Mainly.x"), "Mainly.");
        assert_eq!(seen("Main.A.B", "Main.C.x"), "C.");
    }
}
