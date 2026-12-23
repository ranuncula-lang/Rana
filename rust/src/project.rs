//! Reads the sources of a program and the libraries of its `project { }`, and finds its namespaces.

use crate::cases::Case;
use crate::check::types::Name;
use crate::console::reason;
use crate::diag::{Error, Kind, Pos, Warning};
use crate::path;
use crate::source::{Source, Sources};
use crate::syntax::ast::{Ident, Item, Namespace, ProjectEntry};
use crate::syntax::lexer::{self, Token};
use crate::syntax::{fail, parser};
use std::collections::{HashMap, HashSet};

pub const VERSION: &str = "0.17.0-rc.1";

/// The first two numbers of the version: that of the language.
pub fn language_version() -> &'static str {
    VERSION.match_indices('.').nth(1).map_or(VERSION, |(end, _)| &VERSION[..end])
}

/// The name of the language with its version.
pub fn language() -> String {
    format!("Ranuncula {} Beta", language_version())
}

type Read<T> = Result<T, Error>;

/// A program after parsing.
pub struct Project {
    pub namespaces: Vec<Namespace>,
    pub entry: Option<Ident>,
    pub warnings: Vec<Warning>,
}

/// The bytes of a file as text. Invalid UTF-8 is the error E0104 at its place, for which the source is added.
pub fn decode(name: &str, bytes: &[u8], sources: &mut Sources) -> Read<String> {
    std::str::from_utf8(bytes).map(String::from).or_else(|e| {
        let i = e.valid_up_to();
        let before = String::from_utf8_lossy(&bytes[..i]);
        let source = sources.add(Source::new(name, &format!("{before} ")));
        let offset = before.chars().count();
        fail("E0104", Pos { source, offset }, format!("the source is not valid UTF-8 (byte 0x{:02X})", bytes[i]))
    })
}

/// The sources in a folder that end with `extension`, except those that start with `_`, sorted by name.
pub fn files_in(folder: &str, extension: &str) -> Vec<String> {
    let entries = std::fs::read_dir(folder).into_iter().flatten().flatten().filter(|f| f.path().is_file());
    let names = entries.filter_map(|f| f.file_name().into_string().ok());
    let mut names: Vec<String> = names.filter(|n| n.ends_with(extension) && !n.starts_with('_')).collect();
    names.sort_by(|a, b| a.encode_utf16().cmp(b.encode_utf16()));
    names.iter().map(|n| path::join(folder, n)).collect()
}

/// Reads the sources of a program.
pub fn read(case: &Case, sources: &mut Sources) -> Read<Project> {
    let mut reader = Reader { sources, types: parser::TypeNames::default(), warnings: Vec::new(), open: &case.open };
    reader.read(&case.texts, &case.base)
}

/// The items of one source without the others: the types that it defines decide how its right sides are read.
pub fn parse_alone(sources: &Sources, number: usize, internal: bool) -> Read<Vec<Item>> {
    crate::nest::start();
    let tokens = lexer::tokens(sources.get(number), number, internal)?;
    let mut types = parser::TypeNames::default();
    types.collect(&tokens);
    let items = parser::parse(&tokens, &types, sources, internal);
    crate::nest::check().and(items)
}

/// The tokens of a file.
struct File {
    name: String,
    tokens: Vec<Token>,
}

struct Library {
    /// as it is written
    path: Name,
    files: Vec<File>,
}

struct Reader<'a> {
    sources: &'a mut Sources,
    types: parser::TypeNames,
    warnings: Vec<Warning>,
    /// `Case::open`
    open: &'a HashMap<String, String>,
}

impl Reader<'_> {
    fn tokens(&mut self, name: &str, text: &str) -> Read<File> {
        let number = self.sources.add(Source::new(name, text));
        Ok(File { name: name.to_string(), tokens: lexer::tokens(self.sources.get(number), number, false)? })
    }

    fn parse(&self, files: &[File]) -> Read<Vec<Vec<Item>>> {
        files.iter().map(|f| parser::parse(&f.tokens, &self.types, self.sources, false)).collect()
    }

    fn read(&mut self, texts: &[(String, String)], base: &str) -> Read<Project> {
        let files = texts.iter().map(|(name, text)| self.tokens(name, text)).collect::<Read<Vec<_>>>()?;
        files.iter().for_each(|f| self.types.collect(&f.tokens));
        let mut parsed = self.parse(&files)?;
        let libraries = self.libraries(&parsed, base)?;
        if !libraries.is_empty() {
            // the names of the types in libraries decide how a right side is read
            libraries.iter().flat_map(|l| &l.files).for_each(|f| self.types.collect(&f.tokens));
            parsed = self.parse(&files)?;
        }
        let library_namespaces = libraries.iter().map(|l| self.library_namespaces(l)).collect::<Read<Vec<_>>>()?;

        let mut projects = Vec::new();
        let mut namespaces: Vec<Namespace> = Vec::new();
        // the bindings outside a namespace are the namespace `Main`: its number, its file and their place
        let mut loose: Option<(usize, &str, Pos)> = None;
        for (file, items) in files.iter().zip(parsed) {
            let mut others = Vec::new();
            for item in items {
                match item {
                    Item::Project(entries, pos) => projects.push((entries, pos)),
                    Item::Namespace(ns) => namespaces.push(ns),
                    item => others.push(item),
                }
            }
            let Some(pos) = others.first().map(Item::pos) else { continue };
            if let Some((_, other, other_pos)) = loose {
                let msg = format!("bindings outside a namespace are written in two files, `{other}` and `{}` (only one file of a program can have them; wrap the bindings of the other file in `Name: {{ }},`)", file.name);
                return Err(Error::new(Kind::Syntax, "E0615", pos, msg)
                    .with_note(other_pos, "the bindings outside a namespace of the other file begin here"));
            }
            loose = Some((namespaces.len(), &file.name, pos));
            namespaces.push(Namespace { name: Ident { name: "Main".into(), pos: Pos { offset: 0, ..pos } }, items: others });
        }
        self.add_libraries(&mut namespaces, &libraries, library_namespaces)?;
        if let Some((number, file, pos)) = loose {
            let other = namespaces.iter().enumerate().find(|(i, n)| *i != number && &*n.name.name == "Main");
            if let Some((_, other)) = other {
                let msg = format!("`Main: {{ }}` binds the namespace `Main`, which already holds the bindings outside a namespace in `{file}` (move those bindings into `Main: {{ }}`, or use another name)");
                return Err(Error::new(Kind::Syntax, "E0616", other.name.pos, msg)
                    .with_note(pos, "the bindings outside a namespace begin here"));
            }
        }
        let mut seen: HashMap<&str, Pos> = HashMap::new();
        for Ident { name, pos } in namespaces.iter().map(|n| &n.name) {
            match seen.insert(name, *pos) {
                Some(other) if other.source == pos.source => {
                    return fail("E0613", *pos, format!("the namespace `{name}` is written twice in this file (bindings outside a namespace are the namespace `Main`)"))
                }
                Some(_) => return fail("E0611", *pos, format!("the namespace `{name}` is written in two files (write each namespace `Name: {{ }}` in one file)")),
                None => (),
            }
        }
        if let Some((_, pos)) = projects.get(1) {
            return fail("E0602", *pos, "there are two `project { }`s (a program has at most one)");
        }
        let entries = projects.pop().map_or_else(Vec::new, |(entries, _)| entries);
        self.check_project(&entries)?;
        let entry = entries.into_iter().find(|e| &*e.key.name == "entry").map(|e| e.value);
        Ok(Project { namespaces, entry, warnings: std::mem::take(&mut self.warnings) })
    }

    // ---- libraries ----

    fn libraries(&mut self, parsed: &[Vec<Item>], base: &str) -> Read<Vec<Library>> {
        let projects = parsed.iter().flatten().filter_map(|i| if let Item::Project(es, _) = i { Some(es) } else { None });
        let folders = projects.flatten().filter(|e| &*e.key.name == "libs").flat_map(|e| e.list.iter().flatten());
        let mut seen = HashSet::new();
        folders.map(|folder| self.library(folder, base, &mut seen)).collect()
    }

    fn library(&mut self, folder: &Ident, base: &str, seen: &mut HashSet<std::path::PathBuf>) -> Read<Library> {
        let Ident { name, pos } = folder;
        let full = path::join(base, name);
        if !std::path::Path::new(&full).is_dir() {
            return fail("E0618", *pos, format!("the library folder `{name}` does not exist (paths in `libs` start from the folder of the file with `project {{ }}`)"));
        }
        if !seen.insert(std::fs::canonicalize(&full).unwrap_or_else(|_| full.clone().into())) {
            return fail("E0619", *pos, format!("the library folder `{name}` is written twice in `libs`"));
        }
        if let Some(msg) = old_sources(name, &files_in(&full, ".rncl")) {
            self.warnings.push(Warning { pos: *pos, code: "W0017", msg });
        }
        let mut texts = Vec::new();
        for file in files_in(&full, ".rana") {
            let text = match self.open.get(&path::normalize(&file)) {
                Some(text) => text.clone(),
                None => {
                    let bytes = std::fs::read(&file).or_else(|e| fail("E0803", *pos, format!("cannot read the file: {}", reason(&e))))?;
                    decode(&file, &bytes, self.sources)?
                }
            };
            texts.push((file, text));
        }
        let files = texts.iter().map(|(name, text)| self.tokens(name, text)).collect::<Read<_>>()?;
        Ok(Library { path: name.clone(), files })
    }

    /// The files of a library can only have namespaces.
    fn library_namespaces(&self, library: &Library) -> Read<Vec<Namespace>> {
        let path = &library.path;
        let mut found = Vec::new();
        for file in &library.files {
            for item in parser::parse(&file.tokens, &self.types, self.sources, false)? {
                match item {
                    Item::Namespace(ns) => found.push(ns),
                    Item::NamespaceAlias { name, target } => {
                        let (name, pos, target) = (name.name, name.pos, target.name);
                        return fail("E0623", pos, format!("the alias `{name}: {target},` directly in a file of the library `{path}` would be a binding of `Main`; write it inside a namespace of the library, such as `Lib: {{ {name}: {target}, }},`"));
                    }
                    item => {
                        return fail("E0620", item.pos(), format!("a file of the library `{path}` can only have namespace bindings `Name: {{ }},` directly inside it (no `project {{ }}` and no bindings of `Main`)"))
                    }
                }
            }
        }
        Ok(found)
    }

    /// Adds the namespaces of the libraries, which must not be bound by the program or another library.
    fn add_libraries(&self, namespaces: &mut Vec<Namespace>, libraries: &[Library], found: Vec<Vec<Namespace>>) -> Read<()> {
        // the library that binds a name; None is the program
        let mut owners: HashMap<Name, Option<&Name>> = namespaces.iter().map(|n| (n.name.name.clone(), None)).collect();
        for (Library { path, .. }, found) in libraries.iter().zip(found) {
            for ns in found {
                let Ident { name, pos } = &ns.name;
                match owners.get(name) {
                    Some(None) => return fail("E0621", *pos, format!("the namespace `{name}` of the library `{path}` is also bound by the program")),
                    Some(Some(other)) if *other != path => {
                        return fail("E0622", *pos, format!("the namespace `{name}` is bound by two libraries, `{other}` and `{path}`"))
                    }
                    _ => owners.insert(name.clone(), Some(path)),
                };
                namespaces.push(ns);
            }
        }
        Ok(())
    }

    // ---- project ----

    fn check_project(&mut self, entries: &[ProjectEntry]) -> Read<()> {
        let mut seen = HashSet::new();
        for ProjectEntry { key, value, list } in entries {
            let name = &*key.name;
            if !["entry", "spec", "libs"].contains(&name) {
                return fail("E0614", key.pos, format!("unknown item `{name}` in `project {{ }}` (the items are `entry`, `spec` and `libs`)"));
            }
            if !seen.insert(name) {
                return fail("E0608", key.pos, format!("`{name}` is written twice in `project {{ }}`"));
            }
            let is_full_name = value.name.starts_with(|c: char| c.is_ascii_uppercase()) && value.name.contains('.');
            match name {
                "entry" if list.is_some() || !is_full_name => {
                    return fail("E0609", value.pos, "`entry` is the full name of a definition, such as `Main.main`")
                }
                "libs" if list.is_none() => {
                    return fail("E0617", value.pos, "`libs` is a list of folders, such as `libs: [\"../geo-lib\"]`")
                }
                "spec" => {
                    let parts: Vec<&str> = value.name.split('.').collect();
                    let is_number = |p: &&str| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit());
                    if list.is_some() || !(2..=3).contains(&parts.len()) || !parts.iter().all(is_number) {
                        return fail("E0610", value.pos, "`spec` is a version such as `0.16` or `0.16.1`");
                    }
                    self.check_version(value, &parts);
                }
                _ => (),
            }
        }
        Ok(())
    }

    fn check_version(&mut self, spec: &Ident, parts: &[&str]) {
        let own: Vec<&str> = VERSION.split('.').collect();
        let number = |s: &str| s.trim_start_matches('0').to_string();
        let compared = if number(own[0]).is_empty() { 2 } else { 1 };
        if (0..compared).any(|i| number(parts[i]) != number(own[i])) {
            let msg = format!("the project spec {} differs from the version {}.{} of the running Rana", spec.name, own[0], own[1]);
            self.warnings.push(Warning { pos: spec.pos, code: "W0010", msg });
        }
    }
}

/// The warning about sources with the old extension: a file that is named, or files of a folder, which are not read.
pub fn old_extension(target: &str, is_folder: bool) -> Option<String> {
    if is_folder {
        let msg = old_sources(target, &files_in(target, ".rncl"))?;
        return Some(format!("warning [W0017]: {msg}"));
    }
    let msg = "sources end with `.rana` since Rana 0.15 (rename the file); it is read because it is named";
    target.ends_with(".rncl").then(|| format!("warning [W0018]: `{target}`: {msg}"))
}

/// W0017: sources with the extension of 0.14 and before are not read.
fn old_sources(folder: &str, files: &[String]) -> Option<String> {
    let names: Vec<&str> = files.iter().map(|f| f.rsplit('/').next().unwrap_or(f)).collect();
    let first = names.first()?;
    let (are, them) = if names.len() == 1 { ("is", "it") } else { ("are", "them") };
    let list = names.iter().map(|n| format!("`{n}`")).collect::<Vec<_>>().join(", ");
    let renamed = first.strip_suffix(".rncl").unwrap_or(first);
    Some(format!("{list} in the folder `{folder}` {are} not read: sources end with `.rana` since Rana 0.15 (rename {them}, such as with `git mv {first} {renamed}.rana`)"))
}
