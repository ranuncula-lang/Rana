//! `rana -e SOURCE` (`tools/Repl.scala`): one input as in the REPL. An expression is evaluated and shown, definitions
//! are checked. The input is parsed alone first, so that it cannot close what is written around it.

use crate::cases::Case;
use crate::check::types::Name;
use crate::diag::{Error, Kind, Note, Pos, Warning};
use crate::driver::{Failed, Loaded, Mode, Prelude, HINTED};
use crate::source::{Source, Sources};
use crate::syntax::ast::Item;
use crate::syntax::lexer::{self, Tok, Token};
use crate::syntax::parser;

const SOURCE: &str = "<repl>";
/// The expression is the entry.
const ENTRY: &str = "repl-input";
const HELP: &str = ";; expr: evaluate and print (run it if Io) / name: expr: define / :type expr / :defs / :reset / :quit\n";

/// What `rana -e` does with an input.
pub enum Input {
    /// Nothing is run; this is the answer.
    Answer { text: String, warnings: Vec<Warning> },
    /// A program for the input.
    Run(Box<Loaded>),
}

/// `run` and `check` do the same with an input: an expression is evaluated.
pub fn read(prelude: &Prelude, input: &str, sources: &mut Sources) -> Result<Input, Failed> {
    let answer = |text: &str| Ok(Input::Answer { text: text.to_string(), warnings: Vec::new() });
    match input.trim_matches(|c| c <= ' ') {
        "" | ":quit" | ":q" | ":defs" => return answer(""),
        ":reset" => return answer(";; definitions cleared\n"),
        ":help" => return answer(HELP),
        command => {
            if let Some(e) = command.strip_prefix(":type ").filter(|_| command.chars().count() > 6) {
                return show_type(prelude, e, sources);
            }
        }
    }
    match classify(input, sources) {
        Ok(Class::Nothing) => answer(""),
        Ok(Class::Definitions(names)) => {
            let loaded = load(prelude, &definitions(input), Mode::Check, sources)?;
            Ok(Input::Answer { text: format!(";; {}\n", names.join(" ")), warnings: loaded.warnings })
        }
        Ok(Class::Expression) => {
            let before = format!("project {{ entry: Main.{ENTRY}, }},\n{ENTRY}: (\n");
            let wrapped = Wrapped { before, input: without_comma(input), after: "\n),\n" };
            load(prelude, &wrapped, Mode::Run, sources).map(|l| Input::Run(Box::new(l)))
        }
        // a value whose type name comes first can be read as a type; the check of a whole program has a hint for that
        Err(e) if HINTED.contains(&e.code) => match load(prelude, &definitions(input), Mode::Check, sources) {
            Err(failed) if failed.has_hint() => Err(failed),
            _ => Err(e.into()),
        },
        Err(e) => Err(e.into()),
    }
}

fn show_type(prelude: &Prelude, input: &str, sources: &mut Sources) -> Result<Input, Failed> {
    let Class::Expression = classify(input, sources)? else {
        return Err(Error::new(Kind::Syntax, "E0807", None, "`:type` takes one expression").into());
    };
    let wrapped = Wrapped { before: format!("{ENTRY}: (\n"), input: without_comma(input), after: "\n),\n" };
    let loaded = load(prelude, &wrapped, Mode::Check, sources)?;
    let entry = format!("Main.{ENTRY}");
    let ty = loaded.outcome.report.iter().find(|(name, _)| **name == *entry).map(|(_, ty)| ty.clone());
    let text = ty.unwrap_or_else(|| loaded.report()) + "\n";
    Ok(Input::Answer { text, warnings: loaded.warnings })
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
    let case = Case { texts: vec![(SOURCE.into(), chars.into_iter().collect())], base: ".".into(), mode: Mode::Test };
    match prelude.load(&case, sources) {
        Ok(loaded) => Ok((loaded, warnings)),
        Err(mut failed) => {
            failed.warnings.splice(0..0, warnings);
            Err(failed)
        }
    }
}

// ---------------- a program around the input ----------------

struct Wrapped {
    before: String,
    input: String,
    after: &'static str,
}

fn definitions(input: &str) -> Wrapped {
    Wrapped { before: String::new(), input: with_comma(input), after: "\n" }
}

/// Checks the program. The places of the messages are changed to places in the input.
fn load(prelude: &Prelude, wrapped: &Wrapped, mode: Mode, sources: &mut Sources) -> Result<Loaded, Failed> {
    let Wrapped { before, input, after } = wrapped;
    let case = Case { texts: vec![(SOURCE.into(), format!("{before}{input}{after}"))], base: ".".into(), mode };
    let program = sources.len();
    let result = prelude.load(&case, sources);
    let shown = sources.add(Source::new(SOURCE, input));
    let (start, len) = (before.chars().count(), input.chars().count());
    let blank = input.chars().take_while(|c| c.is_ascii_whitespace()).count();
    let place = |pos: Pos| match pos.source {
        // what is around the input stands for its start
        n if n == program => {
            let offset = pos.offset.checked_sub(start).filter(|o| *o <= len).unwrap_or(blank);
            Pos { source: shown, offset }
        }
        _ => pos,
    };
    let place_warnings = |warnings: Vec<Warning>| -> Vec<Warning> {
        let mut placed: Vec<Warning> = Vec::new();
        for w in warnings {
            let w = Warning { pos: place(w.pos), ..w };
            if !placed.contains(&w) {
                placed.push(w);
            }
        }
        placed
    };
    match result {
        Ok(loaded) => Ok(Loaded { warnings: place_warnings(loaded.warnings), ..loaded }),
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

/// An error for a closing bracket without an opening one, or for a bracket or string that stays open.
fn check_brackets(input: &str, source: usize) -> Result<(), Error> {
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
    let error = |code, offset, msg: String| Err(Error::new(Kind::Syntax, code, Pos { source, offset }, msg));
    match (unmatched, open.last()) {
        (Some((i, c)), _) => error("E0809", i, format!("this `{c}` closes no bracket")),
        (_, Some((_, i))) => error("E0808", *i, "the input ends before this bracket, string or `\\(` is closed".into()),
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
