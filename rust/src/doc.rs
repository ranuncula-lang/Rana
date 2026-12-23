//! `rana doc` (`tools/Doc.scala`): the `;;;` comments right before the definitions, with the names and the types, as
//! Markdown.

use crate::check::program::ENTRY_SOURCE;
use crate::builtins;
use crate::cases::Case;
use crate::diag::{safe, Error};
use crate::driver::{self, Failed, Mode, Prelude};
use crate::project::parse_alone;
use crate::source::{Source, Sources};
use crate::syntax::ast::{Ident, Item};
use std::collections::{HashMap, HashSet};
use std::fmt::Write;

/// A definition in a source.
struct Definition {
    /// the namespaces around it
    path: Vec<String>,
    name: Ident,
    /// the constructors of a type
    ctors: Option<Vec<String>>,
}

impl Definition {
    fn full_name(&self) -> String {
        full_name(&self.path, &self.name.name)
    }
}

fn full_name(path: &[String], name: &str) -> String {
    path.iter().map(String::as_str).chain([name]).collect::<Vec<_>>().join(".")
}

/// The documentation of the sources of a program and its libraries. `with_private`: also of names that start with `_`.
pub fn of_program(prelude: &Prelude, case: &Case, with_private: bool, sources: &mut Sources) -> Result<String, Failed> {
    let first = sources.len();
    let loaded = prelude.load(&Case::new(case.texts.clone(), &case.base, Mode::Check), sources)?;
    let mut types: HashMap<&str, Vec<&str>> = HashMap::new();
    for (name, text) in &loaded.outcome.report {
        types.entry(name).or_default().push(text);
    }
    let types_of = |name: &str| types.get(name).cloned().unwrap_or_default().into_iter().map(String::from).collect();
    // bindings outside a namespace are in `Main`, if there is only one file
    let loose = if case.texts.len() == 1 { vec!["Main".to_string()] } else { Vec::new() };
    let mut out = String::new();
    for number in first..sources.len() {
        let source = sources.get(number);
        if &*source.name == ENTRY_SOURCE {
            continue;
        }
        let (title, items) = (safe(&source.name, false), parse_alone(sources, number, false)?);
        let page = Page { source, loose: &loose, with_private, types_of: &types_of };
        page.write(&mut out, &title, &items);
    }
    Ok(out)
}

/// The documentation of the prelude and of the built-in functions.
pub fn of_prelude(prelude: &Prelude, with_private: bool) -> Result<String, Error> {
    let sources = driver::sources();
    let items = parse_alone(&sources, 0, true)?;
    let checker = std::cell::RefCell::new(prelude.checker().clone());
    let types_of = |name: &str| checker.borrow_mut().type_text(name).into_iter().collect();
    let mut out = String::new();
    let page = Page { source: sources.get(0), loose: &[], with_private, types_of: &types_of };
    let documented = page.write(&mut out, "Prelude", &items);
    write_builtins(&mut out, &documented);
    Ok(out)
}

/// The comments of the definitions of the prelude, by name.
pub fn prelude_comments() -> HashMap<String, Vec<String>> {
    let sources = driver::sources();
    let mut definitions = Vec::new();
    let items = parse_alone(&sources, 0, true).expect("the prelude");
    items.iter().for_each(|item| collect(&[], item, &mut definitions));
    let mut comments = HashMap::new();
    for d in definitions {
        comments.entry(d.full_name()).or_insert_with(|| comment_above(sources.get(0), d.name.pos.offset));
    }
    comments
}

struct Page<'a> {
    source: &'a Source,
    /// the namespace of the bindings outside a namespace
    loose: &'a [String],
    with_private: bool,
    types_of: &'a dyn Fn(&str) -> Vec<String>,
}

impl Page<'_> {
    /// Writes what one source defines and returns the names.
    fn write(&self, out: &mut String, title: &str, items: &[Item]) -> HashSet<String> {
        writeln!(out, "# {title}").unwrap();
        let mut definitions = Vec::new();
        for item in items {
            let path = if matches!(item, Item::Namespace(_)) { &[] } else { self.loose };
            collect(path, item, &mut definitions);
        }
        let is_shown = |d: &&Definition| {
            !d.name.name.starts_with('#') && (self.with_private || !d.name.name.starts_with('_'))
        };
        // the comment can be above the annotation or above the definition
        let mut comments: HashMap<String, Vec<String>> = HashMap::new();
        for d in definitions.iter().filter(is_shown) {
            let comment = comments.entry(d.full_name()).or_default();
            if comment.is_empty() {
                *comment = comment_above(self.source, d.name.pos.offset);
            }
        }
        let mut written = HashSet::new();
        let mut namespace: &[String] = &[];
        for d in definitions.iter().filter(is_shown) {
            let name = d.full_name();
            if !written.insert(name.clone()) {
                continue;
            }
            if !d.path.is_empty() && d.path != namespace {
                namespace = &d.path;
                write!(out, "\n## Namespace `{}`\n", namespace.join(".")).unwrap();
            }
            write!(out, "\n### `{}`\n\n```\n", d.name.name).unwrap();
            if d.ctors.is_some() {
                writeln!(out, "{name}: Type").unwrap();
            } else {
                self.write_types(out, &name, false);
            }
            for ctor in d.ctors.iter().flatten() {
                self.write_types(out, &full_name(&d.path, ctor), true);
            }
            out.push_str("```\n");
            let comment: Vec<_> = comments[&name].iter().map(|l| safe(l, true)).collect();
            if !comment.is_empty() {
                write!(out, "\n{}\n", comment.join("\n")).unwrap();
            }
        }
        written
    }

    fn write_types(&self, out: &mut String, name: &str, is_ctor: bool) {
        let mut types = (self.types_of)(name);
        // a constructor with the name of its type: the line of the type is written already
        types.retain(|t| !is_ctor || t != "Type");
        if types.is_empty() {
            writeln!(out, "{name}").unwrap();
        }
        for t in types {
            writeln!(out, "{name}: {t}").unwrap();
        }
    }
}

/// The `;;;` lines right above the line of a name, if the name is the first on its line, or after `type` or `alias`.
pub fn comment_above(source: &Source, offset: usize) -> Vec<String> {
    let (mut number, start) = source.line_of(offset);
    if !["", "type", "alias"].contains(&trim(&source.slice(start, offset))) {
        return Vec::new();
    }
    let mut lines = Vec::new();
    while number > 1 {
        number -= 1;
        let line = source.line(number);
        let Some(text) = trim(&line).strip_prefix(";;;") else { break };
        lines.push(text.strip_prefix(' ').unwrap_or(text).to_string());
    }
    lines.reverse();
    lines
}

/// `trim` of Java.
fn trim(s: &str) -> &str {
    s.trim_matches(|c| c <= ' ')
}

fn collect(path: &[String], item: &Item, out: &mut Vec<Definition>) {
    let (name, ctors) = match item {
        Item::Value { name, .. } | Item::Annotation { name, .. } | Item::Implementation { name, .. } => (name, None),
        Item::Type(d) => (&d.name, Some(d.ctors.iter().map(|c| c.name.name.to_string()).collect())),
        Item::Alias { name, .. } => (name, Some(Vec::new())),
        Item::Namespace(n) => {
            let path: Vec<String> = path.iter().cloned().chain(n.name.name.split('.').map(String::from)).collect();
            return n.items.iter().for_each(|i| collect(&path, i, out));
        }
        _ => return,
    };
    out.push(Definition { path: path.to_vec(), name: name.clone(), ctors });
}

/// Built-in functions for the prelude only.
pub const NOT_LISTED: [&str; 2] = ["Io.utc-offset", "Text.from-code-points"];

/// The built-in functions, which have no source: their names and types by namespace.
fn write_builtins(out: &mut String, documented: &HashSet<String>) {
    out.push_str("\n# Built-in functions\n\nImplemented inside Rana. Their types are shown as declared.\n");
    let namespace_of = |name: &'static str| name.rsplit_once('.').map_or("", |(namespace, _)| namespace);
    let is_listed = |name| !str::contains(name, '#') && !documented.contains(name) && !NOT_LISTED.contains(&name);
    let mut all: Vec<_> = builtins::all().filter(|b| is_listed(b.name)).collect();
    all.sort_by_key(|b| (namespace_of(b.name), b.name));
    let mut last = None;
    for b in all {
        let namespace = namespace_of(b.name);
        if last != Some(namespace) {
            last = Some(namespace);
            let title = if namespace.is_empty() { "Without a namespace".into() } else { format!("Namespace `{namespace}`") };
            write!(out, "\n## {title}\n\n").unwrap();
        }
        writeln!(out, "- `{}: {}`", b.name, b.ty).unwrap();
    }
}
