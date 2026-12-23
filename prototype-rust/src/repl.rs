//! `rana repl` and `rana -e SOURCE` (`tools/Repl.scala`): an expression is evaluated and shown, definitions are kept
//! for the inputs after them. An input is parsed alone first, so that it cannot close what is written around it.

use crate::cases::Case;
use crate::check::types::Name;
use crate::diag::{Error, Kind, Note, Pos, Warning};
use crate::driver::{Definitions, Failed, Loaded, Mode, Prelude, HINTED};
use crate::source::{Source, Sources};
use crate::syntax::ast::Item;
use crate::syntax::lexer::{self, Tok, Token};
use crate::syntax::parser;
use std::collections::HashSet;

const SOURCE: &str = "<repl>";
/// The expression is the entry.
const ENTRY: &str = "repl-input";
const HELP: &str = ";; expr: evaluate and print (run it if Io) / name: expr: define / :type expr / :defs / :reset / :quit\n";

/// What an input asks for.
pub enum Input {
    /// Nothing is run; this is the answer.
    Answer { text: String, warnings: Vec<Warning> },
    /// A program for the input.
    Run(Box<Loaded>),
    /// `:quit`
    Quit,
}

/// Whether a bracket, a string or a `\(` is open at the end of the text, which then goes on in the next line.
pub fn is_open(text: &str) -> bool {
    brackets(text).open.is_some()
}

/// The definitions of the inputs so far.
pub struct Session<'a> {
    prelude: &'a Prelude,
    /// the inputs with definitions: the names, sorted, and the text
    kept: Vec<(Vec<Name>, String)>,
    /// `kept`, checked. `None` if there is nothing
    checked: Option<Definitions>,
    /// the warnings that the user has seen
    shown: HashSet<String>,
}

impl<'a> Session<'a> {
    pub fn new(prelude: &'a Prelude) -> Self {
        Session { prelude, kept: Vec::new(), checked: None, shown: HashSet::new() }
    }

    /// Checks an input. `sources` gets its sources, and must be the same for every input.
    pub fn read(&mut self, input: &str, sources: &mut Sources) -> Result<Input, Failed> {
        let mut result = self.read_input(input, sources);
        let warnings = match &mut result {
            Ok(Input::Answer { warnings, .. }) | Err(Failed { warnings, .. }) => warnings,
            Ok(Input::Run(loaded)) => &mut loaded.warnings,
            Ok(Input::Quit) => return result,
        };
        warnings.retain(|w| self.shown.insert(w.render(sources)));
        result
    }

    fn read_input(&mut self, input: &str, sources: &mut Sources) -> Result<Input, Failed> {
        let answer = |text: &str| Ok(Input::Answer { text: text.to_string(), warnings: Vec::new() });
        match input.trim_matches(|c| c <= ' ') {
            "" => return answer(""),
            ":quit" | ":q" => return Ok(Input::Quit),
            ":defs" => return answer(&self.kept.iter().map(|(_, text)| format!("{text}\n")).collect::<String>()),
            ":reset" => {
                (self.kept, self.checked) = (Vec::new(), None);
                return answer(";; definitions cleared\n");
            }
            ":help" => return answer(HELP),
            command => {
                if let Some(e) = command.strip_prefix(":type ").filter(|_| command.chars().count() > 6) {
                    return self.show_type(e, sources);
                }
            }
        }
        match classify(input, sources) {
            Ok(Class::Nothing) => answer(""),
            Ok(Class::Definitions(names)) => self.define(names, input, sources),
            Ok(Class::Expression) => self.check_expression(input, Mode::Run, sources).map(|l| Input::Run(Box::new(l))),
            // a value whose type name comes first can be read as a type; the check of a whole program has a hint for that
            Err(e) if HINTED.contains(&e.code) => {
                let text = with_comma(input);
                match load(self.prelude, &around(&self.kept, &text), Mode::Check, sources) {
                    Err(failed) if failed.has_hint() => Err(failed),
                    _ => Err(e.into()),
                }
            }
            Err(e) => Err(e.into()),
        }
    }

    /// Checks definitions and keeps them. They take the place of the inputs that define one of their names.
    fn define(&mut self, names: Vec<Name>, input: &str, sources: &mut Sources) -> Result<Input, Failed> {
        let text = with_comma(input);
        let warnings = match self.add(&text, sources) {
            Some(warnings) => warnings,
            None => {
                let is_kept = |(old, _): &&(Vec<Name>, String)| !old.iter().any(|n| names.contains(n));
                let kept: Vec<_> = self.kept.iter().filter(is_kept).cloned().collect();
                let program = around(&kept, &text);
                let mut loaded = load(self.prelude, &program, Mode::Check, sources)?;
                let warnings = std::mem::take(&mut loaded.warnings);
                self.checked = Some(Definitions::new(loaded, &tokens(&program.text(), sources)?));
                self.kept = kept;
                warnings
            }
        };
        let answer = format!(";; {}\n", names.join(" "));
        self.kept.push((names, text));
        Ok(Input::Answer { text: answer, warnings })
    }

    /// Checks only the new definitions. `None` if everything has to be checked again: because they can change what is
    /// checked already, or for the message of an error.
    fn add(&mut self, text: &str, sources: &mut Sources) -> Option<Vec<Warning>> {
        let checked = self.checked.as_mut()?;
        let tokens = tokens(text, sources).ok()?;
        let items = parser::parse_input(&tokens, &parser::TypeNames::default(), sources).ok()?;
        if !checked.can_take(&items, &tokens) {
            return None;
        }
        let mut loaded = checked.load_more(&tokens, None, sources).ok()?;
        let warnings = std::mem::take(&mut loaded.warnings);
        checked.add(loaded, &tokens);
        Some(warnings)
    }

    /// Checks an expression as the definition `ENTRY`.
    fn check_expression(&self, input: &str, mode: Mode, sources: &mut Sources) -> Result<Loaded, Failed> {
        let expression = without_comma(input);
        let project = if mode == Mode::Run { format!("project {{ entry: Main.{ENTRY}, }},\n") } else { String::new() };
        let program = |project: &str| Wrapped {
            before: self.kept.iter().map(|(_, text)| text.as_str()).collect(),
            between: format!("{project}{ENTRY}: (\n"),
            input: &expression,
            after: "\n),\n",
        };
        if let Some(loaded) = self.checked.as_ref().and_then(|c| check_after(c, &program(""), mode, sources)) {
            return Ok(loaded);
        }
        load(self.prelude, &program(&project), mode, sources)
    }

    fn show_type(&self, input: &str, sources: &mut Sources) -> Result<Input, Failed> {
        let Class::Expression = classify(input, sources)? else {
            return Err(Error::new(Kind::Syntax, "E0807", None, "`:type` takes one expression").into());
        };
        let loaded = self.check_expression(input, Mode::Check, sources)?;
        let entry = format!("Main.{ENTRY}");
        let ty = loaded.outcome.report.iter().find(|(name, _)| **name == *entry).map(|(_, ty)| ty.clone());
        let text = ty.unwrap_or_else(|| loaded.report()) + "\n";
        Ok(Input::Answer { text, warnings: loaded.warnings })
    }
}

/// Checks only what comes after the definitions. `None` if there is a message, whose place the check of the whole
/// program finds.
fn check_after(checked: &Definitions, program: &Wrapped, mode: Mode, sources: &mut Sources) -> Option<Loaded> {
    let tokens = tokens(&program.last(), sources).ok()?;
    if !checked.can_take(&[], &tokens) || checked.has(ENTRY) {
        return None;
    }
    let entry = (mode == Mode::Run).then(|| format!("Main.{ENTRY}").into());
    let loaded = checked.load_more(&tokens, entry, sources).ok()?;
    (loaded.warnings.is_empty() && !loaded.outcome.is_server).then_some(loaded)
}

fn tokens(text: &str, sources: &mut Sources) -> Result<Vec<Token>, Error> {
    crate::nest::start();
    let number = sources.add(Source::new(SOURCE, text));
    let tokens = lexer::tokens(sources.get(number), number, false);
    crate::nest::check().and(tokens)
}

/// `rana test -e SOURCE`: the input is a source whose tests are run. Expressions in it are left out with a warning.
pub fn read_tests(prelude: &Prelude, input: &str, sources: &mut Sources) -> Result<(Loaded, Vec<Warning>), Failed> {
    let input = with_comma(input) + "\n";
    let (items, number) = parse(&input, sources)?;
    let mut chars: Vec<char> = input.chars().collect();
    let mut warnings = Vec::new();
    for (i, item) in items.iter().enumerate() {
        if let Item::Expr(e) = item {
            let end = items.get(i + 1).map_or(chars.len(), |next| next.pos().offset);
            chars[e.pos.offset..end].iter_mut().filter(|c| **c != '\n').for_each(|c| *c = ' ');
            let msg = "`rana test -e` runs only the `Test` bindings of its input; this expression is not evaluated";
            warnings.push(Warning { pos: Pos { source: number, offset: e.pos.offset }, code: "W0016", msg: msg.into() });
        }
    }
    let case = Case::new(vec![(SOURCE.into(), chars.into_iter().collect())], ".", Mode::Test);
    match prelude.load(&case, sources) {
        Ok(loaded) => Ok((loaded, warnings)),
        Err(mut failed) => {
            failed.warnings.splice(0..0, warnings);
            Err(failed)
        }
    }
}

// ---------------- a program around the input ----------------

/// A program: definitions, an input, and what is written around it. Every text that the user wrote is a part.
struct Wrapped<'a> {
    before: Vec<&'a str>,
    between: String,
    input: &'a str,
    after: &'static str,
}

/// The program of the definitions `kept` and `text`.
fn around<'a>(kept: &'a [(Vec<Name>, String)], text: &'a str) -> Wrapped<'a> {
    let before = kept.iter().map(|(_, text)| text.as_str()).collect();
    Wrapped { before, between: String::new(), input: text, after: "\n" }
}

impl Wrapped<'_> {
    fn text(&self) -> String {
        let before: String = self.before.iter().flat_map(|text| [text, "\n"]).collect();
        before + &self.last()
    }

    /// Without the definitions.
    fn last(&self) -> String {
        format!("{}{}{}", self.between, self.input, self.after)
    }
}

/// Where a text that the user wrote is in the program.
struct Written {
    source: usize,
    start: usize,
    len: usize,
}

/// Checks the program. The places of the messages are changed to places in what the user wrote.
fn load(prelude: &Prelude, wrapped: &Wrapped, mode: Mode, sources: &mut Sources) -> Result<Loaded, Failed> {
    let case = Case::new(vec![(SOURCE.into(), wrapped.text())], ".", mode);
    let program = sources.len();
    let result = prelude.load(&case, sources);
    let mut end = 0;
    let mut add = |text: &str, before: usize, after: usize| {
        let written = Written { source: sources.add(Source::new(SOURCE, text)), start: end + before, len: text.chars().count() };
        end = written.start + written.len + after;
        written
    };
    let mut parts: Vec<Written> = wrapped.before.iter().map(|text| add(text, 0, 1)).collect();
    parts.push(add(wrapped.input, wrapped.between.chars().count(), 0));
    let blank = wrapped.input.chars().take_while(|c| c.is_ascii_whitespace()).count();
    let place = |pos: Pos| {
        if pos.source != program {
            return pos;
        }
        // the newest part first: a place between two parts belongs to the later one
        let part = parts.iter().rev().find(|p| (p.start..=p.start + p.len).contains(&pos.offset));
        match part {
            Some(p) => Pos { source: p.source, offset: pos.offset - p.start },
            // what is around the input stands for its start
            None => Pos { source: sources.len() - 1, offset: blank },
        }
    };
    let place_warnings = |warnings: Vec<Warning>| warnings.into_iter().map(|w| Warning { pos: place(w.pos), ..w }).collect();
    match result {
        Ok(mut loaded) => {
            loaded.warnings = place_warnings(loaded.warnings);
            Ok(loaded)
        }
        Err(Failed { error, warnings }) => {
            let notes = error.notes.into_iter().map(|n| Note { pos: place(n.pos), ..n }).collect();
            let error = Error { pos: error.pos.map(place), notes, ..error };
            Err(Failed { error, warnings: place_warnings(warnings) })
        }
    }
}

// ---------------- what an input is ----------------

enum Class {
    Nothing,
    Expression,
    /// what they define, sorted
    Definitions(Vec<Name>),
}

fn classify(input: &str, sources: &mut Sources) -> Result<Class, Error> {
    let number = sources.add(Source::new(SOURCE, input));
    check_brackets(input, number)?;
    let (items, _) = parse(&with_comma(input), sources).map_err(|mut e| {
        // a place in the `,` that was added is the end of the input
        let end = input.trim_end_matches([' ', '\t', '\n', '\r']).chars().count();
        if let Some(pos) = e.pos.as_mut().filter(|p| p.offset >= end) {
            *pos = Pos { source: number, offset: end };
        }
        e.notes.clear();
        e
    })?;
    match items.as_slice() {
        [] => return Ok(Class::Nothing),
        [Item::Expr(_)] => return Ok(Class::Expression),
        _ => (),
    }
    let mut names: Vec<Name> = Vec::new();
    for item in &items {
        match item {
            Item::Value { name, .. }
            | Item::Annotation { name, .. }
            | Item::Implementation { name, .. }
            | Item::Alias { name, .. }
            | Item::NamespaceAlias { name, .. } => names.push(name.name.clone()),
            Item::Namespace(n) => names.push(n.name.name.clone()),
            Item::Type(d) => names.extend([&d.name].into_iter().chain(d.ctors.iter().map(|c| &c.name)).map(|n| n.name.clone())),
            Item::Effect(d) => names.extend([&d.name].into_iter().chain(d.ops.iter().map(|o| &o.0)).map(|n| n.name.clone())),
            Item::Destructure { .. } => (),
            Item::Expr(_) | Item::Project(..) => {
                let msg = "an input is either one expression or a sequence of definitions (`project { }` and expressions among definitions are not accepted)";
                return Err(Error::new(Kind::Syntax, "E0806", item.pos(), msg));
            }
        }
    }
    names.sort_by(|a, b| a.encode_utf16().cmp(b.encode_utf16()));
    names.dedup();
    Ok(Class::Definitions(names))
}

fn parse(text: &str, sources: &mut Sources) -> Result<(Vec<Item>, usize), Error> {
    crate::nest::start();
    let number = sources.add(Source::new(SOURCE, text));
    let tokens = lexer::tokens(sources.get(number), number, false)?;
    let mut types = parser::TypeNames::default();
    types.collect(&tokens);
    let items = parser::parse_input(&tokens, &types, sources);
    crate::nest::check().and(items).map(|items| (items, number))
}

/// The first closing bracket without an opening one, and the innermost bracket, string or `\(` that stays open.
struct Brackets {
    unmatched: Option<(usize, char)>,
    open: Option<usize>,
}

fn brackets(input: &str) -> Brackets {
    #[derive(PartialEq)]
    enum Open {
        Bracket,
        Text,
        Interpolation,
    }
    let mut open: Vec<(Open, usize)> = Vec::new();
    let mut unmatched = None;
    let mut chars = input.chars().enumerate().peekable();
    while let Some((i, c)) = chars.next() {
        let in_text = matches!(open.last(), Some((Open::Text, _)));
        match c {
            '\\' if in_text => {
                if let Some((_, '(')) = chars.next() {
                    open.push((Open::Interpolation, i));
                }
            }
            '"' if in_text => {
                open.pop();
            }
            _ if in_text => (),
            '"' => open.push((Open::Text, i)),
            ';' => while chars.next_if(|(_, c)| *c != '\n').is_some() {},
            '(' | '[' | '{' => open.push((Open::Bracket, i)),
            ')' | ']' | '}' if open.pop().is_none() => unmatched = unmatched.or(Some((i, c))),
            _ => (),
        }
    }
    Brackets { unmatched, open: open.last().map(|(_, i)| *i) }
}

/// An error for a closing bracket without an opening one, or for a bracket or string that stays open.
fn check_brackets(input: &str, source: usize) -> Result<(), Error> {
    let error = |code, offset, msg: String| Err(Error::new(Kind::Syntax, code, Pos { source, offset }, msg));
    match brackets(input) {
        Brackets { unmatched: Some((i, c)), .. } => error("E0809", i, format!("this `{c}` closes no bracket")),
        Brackets { open: Some(i), .. } => error("E0808", i, "the input ends before this bracket, string or `\\(` is closed".into()),
        _ => Ok(()),
    }
}

/// The last token before the end; `None` if there is none, or if the input has no tokens.
fn last_token(input: &str) -> Option<Token> {
    let mut tokens = lexer::tokens(&Source::new(SOURCE, input), 0, false).ok()?;
    tokens.pop();
    tokens.pop()
}

/// The input with a `,` after its last item, on a new line because a comment can be at the end.
fn with_comma(input: &str) -> String {
    let has_comma = last_token(input).is_some_and(|t| t.tok == Tok::Comma);
    if has_comma || input.trim_matches(|c| c <= ' ').is_empty() { input.to_string() } else { format!("{input}\n,") }
}

fn without_comma(input: &str) -> String {
    match last_token(input) {
        Some(t) if t.tok == Tok::Comma => input.chars().take(t.pos.offset).collect(),
        _ => input.to_string(),
    }
}
