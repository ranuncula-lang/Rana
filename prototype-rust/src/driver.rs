//! From sources to a checked program: reads and parses them, desugars them, and checks them after the prelude.

use crate::check::program::Outcome;
use crate::check::types::Name;
use crate::check::core::CoreRef;
use crate::check::Checker;
use crate::code::Program;
use crate::compile;
use crate::diag::{Error, Kind, Note, Pos, Warning};
use crate::opt::Optimizer;
use crate::project::{self, Project};
use crate::source::{Source, Sources};
use crate::syntax::ast::Ident;
use crate::syntax::lexer::{self, Tok, Token};
use crate::syntax::parser;
use crate::{lower, nest};
use std::collections::HashMap;

pub const PRELUDE: &str = include_str!("../../rana/shared/src/main/rana/prelude.rana");

/// What a run does: run the entry, report the types, or run the tests.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Run,
    Check,
    Test,
}

/// The checked prelude, which every program starts from.
pub struct Prelude {
    checker: Checker,
    /// its optimized code, by slot
    code: HashMap<Name, CoreRef>,
    /// how many names desugaring has made
    fresh: usize,
}

/// A program without errors.
pub struct Loaded {
    pub checker: Checker,
    pub outcome: Outcome,
    pub warnings: Vec<Warning>,
}

/// An error, and the warnings found before it.
pub struct Failed {
    pub error: Error,
    pub warnings: Vec<Warning>,
}

impl From<Error> for Failed {
    fn from(error: Error) -> Self {
        Failed { error, warnings: Vec::new() }
    }
}

/// The sources that every program starts from: the prelude and the types of the built-ins.
pub fn sources() -> Sources {
    let mut sources = Sources::default();
    sources.add(Source::new("<prelude>", PRELUDE));
    sources.add(Source::new("<built-in>", ""));
    sources
}

impl Prelude {
    /// Checks and optimizes the prelude.
    pub fn new() -> Result<Self, Error> {
        let mut sources = Sources::default();
        let number = sources.add(Source::new("<prelude>", PRELUDE));
        let tokens = lexer::tokens(sources.get(number), number, true)?;
        let mut types = parser::TypeNames::default();
        types.collect(&tokens);
        let items = parser::parse(&tokens, &types, &sources, true)?;
        let (tree, fresh) = lower::prelude_tree(items, &mut sources)?;
        let mut checker = Checker::new();
        checker.check_prelude(tree)?;
        let nothing = HashMap::new();
        let mut optimizer = Optimizer::new(&checker, &nothing);
        let slots = checker.slots.order.iter();
        let code = slots.filter_map(|slot| Some((slot.clone(), optimizer.global(slot)?))).collect();
        checker.locals = optimizer.locals;
        nest::check()?;
        Ok(Prelude { checker, code, fresh })
    }

    pub fn checker(&self) -> &Checker {
        &self.checker
    }

    /// Checks a program: the names of its sources and their texts, and the folder where the paths of libraries and
    /// modules start. `sources` is what `sources()` returns, and gets the sources of the program.
    pub fn load(&self, texts: &[(String, String)], base: &str, mode: Mode, sources: &mut Sources) -> Result<Loaded, Failed> {
        let first = sources.len();
        self.load_once(texts, base, mode, sources).map_err(|mut failed| {
            let e = &mut failed.error;
            let is_suspect = ["E0296", "E0451", "E0407", "E0262", "E0408", "E0409"].contains(&e.code);
            if let Some(pos) = e.pos.filter(|_| is_suspect) {
                e.notes.extend(self.annotation_hint(texts, base, sources, first, pos));
            }
            failed
        })
    }

    fn load_once(&self, texts: &[(String, String)], base: &str, mode: Mode, sources: &mut Sources) -> Result<Loaded, Failed> {
        let first = sources.len();
        let Project { namespaces, entry, mut warnings } = project::read(texts, base, sources)?;
        let names = sources.names().skip(first).collect();
        let (mut tree, found) = lower::program(namespaces, self.fresh, names)?;
        warnings.extend(found);
        tree.entry = entry.clone().map(|e| (e.name, e.pos));
        tree.needs_entry = mode == Mode::Run;
        tree.base = base.into();
        let mut checker = self.checker.clone();
        let result = checker.check_program(tree).and_then(|outcome| nest::check().map(|()| outcome));
        warnings.extend(checker.warnings.iter().cloned());
        let outcome = match result {
            Ok(outcome) => outcome,
            Err(error) => return Err(Failed { error, warnings }),
        };
        if let Some(Ident { name, pos }) = entry.filter(|_| mode == Mode::Run && outcome.is_server) {
            let msg = format!("the entry `{name}` is the handler of a server (`Request -> Eff {{..}} Response`); start it with `rana serve`, or make a Worker with `rana bundle --target workers`");
            return Err(Failed { error: Error::new(Kind::Type, "E0573", pos, msg), warnings });
        }
        Ok(Loaded { checker, outcome, warnings })
    }

    /// The code of a checked program.
    pub fn compile(&self, loaded: &Loaded) -> Result<Program, Error> {
        let mut optimizer = Optimizer::new(&loaded.checker, &self.code);
        let program = compile::compile(&loaded.checker, &loaded.outcome, &mut optimizer)?;
        nest::check()?;
        Ok(program)
    }

    /// If the program checks once the right side of the binding `name: Type ...` at or before `error` is in
    /// parentheses, a note that says so. `first` is the number of the first source of the program.
    fn annotation_hint(&self, texts: &[(String, String)], base: &str, sources: &Sources, first: usize, error: Pos) -> Option<Note> {
        let (name, text) = texts.get(error.source.checked_sub(first)?)?;
        let source = Source::new(name, text);
        let tokens = lexer::tokens(&source, error.source, false).ok()?;
        let binding = suspect_binding(&tokens, error.offset)?;
        let (Tok::Name(bound), start) = (&tokens[binding].tok, tokens[binding + 2].pos.offset) else { return None };
        let end = tokens[right_side_end(&tokens, binding + 2)?].pos.offset;
        if error.offset > end {
            return None;
        }
        let right = source.slice(start, end);
        let fixed = format!("{}({right}){}", source.slice(0, start), source.slice(end, source.len()));
        let fix = |(n, t): &(String, String)| (n.clone(), if n == name { fixed.clone() } else { t.clone() });
        let fixed_texts: Vec<_> = texts.iter().map(fix).collect();
        let mut fixed_sources = self::sources();
        debug_assert!(sources.len() >= fixed_sources.len());
        self.load_once(&fixed_texts, base, Mode::Check, &mut fixed_sources).ok()?;
        let words: Vec<&str> = right.split([' ', '\t', '\n', '\r']).filter(|w| !w.is_empty()).collect();
        let mut shown = words.join(" ");
        if shown.chars().count() > 40 {
            shown = shown.chars().take(37).chain("...".chars()).collect();
        }
        let msg = format!("`{bound}: {shown}` is read as a type annotation, because its right side starts with a type name; if it is meant as a value, wrap the right side in parentheses: `{bound}: ({shown})`");
        Some(Note { pos: tokens[binding].pos, msg })
    }
}

/// The last `name: Type` at the start of an item, not after `offset`: the number of its first token.
fn suspect_binding(tokens: &[Token], offset: usize) -> Option<usize> {
    let starts_item = |i: usize| i == 0 || matches!(tokens[i - 1].tok, Tok::Comma | Tok::Sym("{"));
    let is_lower = |n: &str| n.starts_with(|c: char| c.is_lowercase() || c == '_');
    let is_type = |n: &str| n.starts_with(char::is_uppercase) && !n.contains('.');
    let is_suspect = |i: &usize| match &tokens[*i..] {
        [Token { tok: Tok::Name(n), .. }, Token { tok: Tok::Sym(":"), .. }, Token { tok: Tok::Name(ty), .. }, ..] => {
            starts_item(*i) && is_lower(n) && is_type(ty)
        }
        _ => false,
    };
    let count = tokens.iter().take_while(|t| t.pos.offset <= offset).count();
    (0..count).rev().find(is_suspect)
}

/// The number of the token after the right side that starts at `start`, if that token ends the item.
fn right_side_end(tokens: &[Token], start: usize) -> Option<usize> {
    let mut depth = 0;
    for (i, t) in tokens.iter().enumerate().skip(start) {
        match &t.tok {
            tok if tok.is_open() => depth += 1,
            tok if tok.is_close() && depth > 0 => depth -= 1,
            tok if tok.is_close() => return None,
            Tok::Keyword("where") if depth == 0 => return None,
            Tok::Comma | Tok::Keyword("deprecated") if depth == 0 => return Some(i),
            _ => (),
        }
    }
    None
}
