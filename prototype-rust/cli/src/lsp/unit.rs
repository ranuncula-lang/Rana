//! What a check finds: the messages for each file, and the names with their places and types.

use super::text::{absolute, uri_of, word_at, Encoding};
use super::Files;
use crate::files::folder_of;
use rana_machine::message::Json;
use rana_machine::object;
use rana_machine::cases::Case;
use rana_machine::check::program::ENTRY_SOURCE;
use rana_machine::check::record::{Record, Target, Use};
use rana_machine::check::types::{TypeId, Types};
use rana_machine::diag::{safe, Error, Kind, Pos};
use rana_machine::driver::{self, Failed, Mode, Prelude};
use rana_machine::project::files_in;
use rana_machine::source::{Source, Sources};

/// A place in a file: its path, and the offset.
pub type Place = (String, usize);

/// What a name refers to.
#[derive(Clone)]
pub enum Meaning {
    /// a binding inside an expression, with its type
    Local { place: Place, name: String, ty: String },
    /// a definition of the program, by its full name
    Global(String),
    /// a name of the prelude, as it is written
    Prelude(String),
}

/// The files that are checked together, and their names.
pub struct Unit {
    /// their paths, by the number of the source
    paths: Vec<Option<String>>,
    types: Types,
    record: Record,
}

/// The result of a check.
pub struct Checked {
    /// the files that were read, with their messages
    pub messages: Vec<(String, Vec<Json>)>,
    /// `None` if there are no names because of a syntax error
    pub unit: Option<Unit>,
}

/// The names and the paths of the files of the program that a file belongs to, and the folder where its paths start:
/// all sources of its folder if there are several, else the file alone.
fn program_of(path: &str) -> (Vec<(String, String)>, String) {
    let folder = folder_of(path);
    let files: Vec<String> = files_in(&folder, ".rana").iter().map(|f| absolute(f)).collect();
    let files = if files.len() >= 2 && files.iter().any(|f| f == path) { files } else { vec![path.to_string()] };
    let name = |path: &String| path.rsplit('/').next().unwrap_or_default().to_string();
    (files.into_iter().map(|path| (name(&path), path)).collect(), folder)
}

/// Checks the program that the file `path` belongs to.
pub fn check(prelude: &Prelude, files: &Files, path: &str, encoding: Encoding) -> Checked {
    let (program, folder) = program_of(path);
    let texts = program.iter().map(|(name, path)| (name.clone(), files.text(path))).collect();
    let mut sources = driver::sources();
    let first = sources.len();
    let case = Case { open: files.open.clone(), ..Case::new(texts, &folder, Mode::Check) };
    let (result, checker) = prelude.record(&case, &mut sources);

    // after the files of the program come those of its libraries, whose names are paths
    let path_of = |number: usize| match program.get(number.checked_sub(first)?) {
        Some((_, path)) => Some(path.clone()),
        None => Some(&sources.get(number).name).filter(|name| ***name != *ENTRY_SOURCE).map(|name| absolute(name)),
    };
    let paths: Vec<_> = (0..sources.len()).map(path_of).collect();
    // a syntax error can stop before all files are read
    let mut messages: Vec<(String, Vec<Json>)> = Vec::new();
    for path in program.iter().map(|(_, path)| path).chain(paths.iter().flatten()) {
        if !messages.iter().any(|(p, _)| p == path) {
            messages.push((path.clone(), Vec::new()));
        }
    }
    let writer = Writer { paths: &paths, sources: &sources, encoding };
    let mut add = |path: &str, message: Json| {
        if let Some((_, messages)) = messages.iter_mut().find(|(p, _)| p == path) {
            messages.push(message);
        }
    };
    let (warnings, error) = match result {
        Ok(warnings) => (warnings, None),
        Err(Failed { error, warnings }) => (warnings, Some(error)),
    };
    for w in warnings {
        if let Some((path, message)) = writer.message(w.pos, Kind::Warning, w.code, &w.msg) {
            add(path, message);
        }
    }
    if let Some(e) = error {
        // an error without a place is shown at the start of the file
        let start = Pos { source: first + program.iter().position(|(_, p)| p == path).unwrap_or(0), offset: 0 };
        let message = e.pos.and_then(|pos| writer.message(pos, e.kind, e.code, &e.msg));
        if let Some((path, message)) = message.or_else(|| writer.message(start, e.kind, e.code, &e.msg)) {
            add(path, writer.with_notes(message, &e));
        }
    }
    let record = checker.record.unwrap_or_default();
    let has_names = !record.definitions.is_empty() || !record.uses.is_empty();
    let unit = has_names.then_some(Unit { paths, types: checker.types, record });
    Checked { messages, unit }
}

struct Writer<'a> {
    paths: &'a [Option<String>],
    sources: &'a Sources,
    encoding: Encoding,
}

impl Writer<'_> {
    fn message(&self, pos: Pos, kind: Kind, code: &str, msg: &str) -> Option<(&str, Json)> {
        let message = object! {
            "range": self.encoding.word_range(self.sources.get(pos.source), pos.offset),
            "severity": if kind == Kind::Warning { 2 } else { 1 },
            "code": code,
            "source": "rana",
            "message": format!("{}: {}", kind.text(), safe(msg, false)),
        };
        Some((self.paths[pos.source].as_deref()?, message))
    }

    fn with_notes(&self, message: Json, e: &Error) -> Json {
        let note = |pos: Pos, msg: &str| {
            let uri = uri_of(self.paths[pos.source].as_deref()?);
            let range = self.encoding.word_range(self.sources.get(pos.source), pos.offset);
            Some(object! { "location": object! { "uri": uri, "range": range }, "message": safe(msg, false) })
        };
        let notes: Vec<Json> = e.notes.iter().filter_map(|n| note(n.pos, &n.msg)).collect();
        match message {
            Json::Object(mut fields) if !notes.is_empty() => {
                fields.push(("relatedInformation".to_string(), notes.into()));
                Json::Object(fields)
            }
            message => message,
        }
    }
}

impl Unit {
    pub fn paths(&self) -> impl Iterator<Item = &String> {
        self.paths.iter().flatten()
    }

    /// After an error, the types of what the check did not reach are those of the check before.
    pub fn keep_types_of(&mut self, old: &Unit) {
        let report = &mut self.record.report;
        let is_missing = |(name, _): &&(_, String)| !report.iter().any(|(n, _)| n == name);
        let missing: Vec<_> = old.record.report.iter().filter(is_missing).cloned().collect();
        report.extend(missing);
    }

    fn place(&self, pos: Pos) -> Option<Place> {
        Some((self.paths[pos.source].clone()?, pos.offset))
    }

    fn show(&self, ty: TypeId) -> String {
        self.types.clone().show(ty)
    }

    /// The types of a definition of the program: a name with implementations has several.
    pub fn types_of(&self, full_name: &str) -> Vec<&str> {
        self.record.report.iter().filter(|(name, _)| **name == *full_name).map(|(_, ty)| ty.as_str()).collect()
    }

    /// The full names of the definitions of the program, and their places.
    pub fn definitions(&self) -> impl Iterator<Item = (&str, Place)> {
        self.record.definitions.iter().filter_map(|(name, pos)| Some((&**name, self.place(*pos)?)))
    }

    /// The names and the types of the bindings inside expressions of a file between two offsets, the latest first.
    pub fn locals(&self, path: &str, text: &Source, from: usize, to: usize) -> Vec<(String, String)> {
        let mut types = self.types.clone();
        let mut found: Vec<(String, String)> = Vec::new();
        for l in self.record.locals.iter().rev() {
            if !(from..to).contains(&l.pos.offset) || self.paths[l.pos.source].as_deref() != Some(path) {
                continue;
            }
            if let Some(name) = shown_name(text, l.pos.offset, &l.name) {
                if !found.iter().any(|(n, _)| *n == name) {
                    found.push((name, types.show(l.ty)));
                }
            }
        }
        found
    }

    /// What the word at an offset of a file refers to. `text`: that of the file now.
    pub fn meaning(&self, path: &str, text: &Source, offset: usize) -> Option<Meaning> {
        let (start, end) = word_at(text, offset)?;
        let word = text.slice(start, end);
        let is_here = |pos: Pos| pos.offset == start && self.paths[pos.source].as_deref() == Some(path);
        let Record { uses, locals, definitions, .. } = &self.record;
        // desugaring can insert names at the place of a word: a use of the word itself comes first
        let uses = || uses.iter().rev().filter(|u| is_here(u.pos));
        let of_use = |u: &Use| match &u.target {
            Target::Local(pos) => Some(Meaning::Local { place: self.place(*pos)?, name: u.name.to_string(), ty: self.show(u.ty) }),
            Target::Global(full_name) => Some(Meaning::Global(full_name.to_string())),
            Target::Prelude => Some(Meaning::Prelude(u.name.to_string())),
        };
        if let Some(u) = uses().find(|u| *u.name == *word) {
            return of_use(u);
        }
        let mut here = locals.iter().rev().filter(|l| is_here(l.pos));
        if let Some(l) = here.find(|l| shown_name(text, start, &l.name).as_ref() == Some(&word)) {
            return Some(Meaning::Local { place: self.place(l.pos)?, name: l.name.to_string(), ty: self.show(l.ty) });
        }
        if let Some((full_name, _)) = definitions.iter().find(|(_, pos)| is_here(*pos)) {
            return Some(Meaning::Global(full_name.to_string()));
        }
        uses().find(|u| !u.name.starts_with('#') || u.name.starts_with("#root.") || u.name.starts_with("#prelude.")).and_then(of_use)
    }
}

/// The name of a binding as the user knows it: one that desugaring made is the word at its place.
pub fn shown_name(text: &Source, offset: usize, name: &str) -> Option<String> {
    if !name.starts_with('#') {
        return Some(name.to_string());
    }
    let (start, end) = word_at(text, offset)?;
    let word = text.slice(start, end);
    (start == offset && !word.starts_with(['#', '%'])).then_some(word)
}
