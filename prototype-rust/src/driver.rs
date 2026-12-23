//! From sources to a checked program: reads and parses them, desugars them, and checks them after the prelude.

use crate::check::program::Outcome;
use crate::cases::Case;
use crate::check::record::Record;
use crate::check::Checker;
use crate::code::Program;
use crate::compile;
use crate::check::types::Name;
use crate::diag::{Error, Kind, Note, Pos, Warning};
use crate::lower::Scope;
use crate::opt::Optimizer;
use crate::project::{self, Project};
use crate::source::{Source, Sources};
use crate::syntax::ast::{Ident, Item, Namespace};
use crate::syntax::lexer::{self, Part, Tok, Token};
use crate::syntax::parser::{self, TypeNames};
use crate::stored::{self, Library};
use crate::{lower, nest};
use std::borrow::Cow;
use std::collections::HashSet;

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
    code: Library,
    /// how many names desugaring has made
    fresh: usize,
}

/// A program without errors.
pub struct Loaded {
    pub checker: Checker,
    pub outcome: Outcome,
    pub warnings: Vec<Warning>,
    scope: Scope,
}

/// The checked definitions of a program, for `Definitions::load_more`.
pub struct Definitions {
    checker: Checker,
    scope: Scope,
    types: TypeNames,
    /// every part of every name in their sources
    names: HashSet<Name>,
}

impl Definitions {
    pub fn new(loaded: Loaded, tokens: &[Token]) -> Self {
        let mut definitions =
            Definitions { checker: loaded.checker, scope: loaded.scope, types: TypeNames::default(), names: HashSet::new() };
        definitions.note(tokens);
        definitions
    }

    /// Adds what `load_more` has checked. `tokens`: those of its source.
    pub fn add(&mut self, loaded: Loaded, tokens: &[Token]) {
        (self.checker, self.scope) = (loaded.checker, loaded.scope);
        self.note(tokens);
    }

    fn note(&mut self, tokens: &[Token]) {
        self.checker.warnings.clear();
        self.types.collect(tokens);
        add_names(tokens, &mut self.names);
    }

    /// Whether `items` can be checked after the definitions, with the same result as a check of everything together.
    pub fn can_take(&self, items: &[Item], tokens: &[Token]) -> bool {
        let is_new = |item: &Item| match item {
            Item::Value { name, .. } | Item::Annotation { name, .. } => !self.has(&name.name),
            _ => false,
        };
        // the functions of `extern` are numbered from the start of the program, and bindings outside a namespace are an
        // error after `Main: { }`
        items.iter().all(is_new) && !tokens.iter().any(|t| t.tok == Tok::Keyword("extern")) && !self.has("Main")
    }

    /// Whether the name is used or defined.
    pub fn has(&self, name: &str) -> bool {
        self.names.contains(name)
    }

    /// Checks another source of definitions of `Main`. `entry`: the full name of the one to run.
    pub fn load_more(&self, tokens: &[Token], entry: Option<Name>, sources: &mut Sources) -> Result<Loaded, Failed> {
        nest::start();
        let mut types = self.types.clone();
        types.collect(tokens);
        let items = parser::parse(tokens, &types, sources, false)?;
        let pos = tokens[0].pos;
        let main = Namespace { name: Ident { name: "Main".into(), pos }, items };
        let names = sources.names().skip(self.checker.sources.len()).collect();
        let (mut tree, warnings, scope) = lower::program(vec![main], self.scope.clone(), names)?;
        tree.needs_entry = entry.is_some();
        tree.entry = entry.map(|name| (name, pos));
        tree.base = self.checker.modules.base.as_str().into();
        let mut checker = self.checker.clone();
        let result = checker.check_more(tree);
        let Checked { outcome, warnings, scope } = finish(&checker, result, scope, warnings, sources)?;
        Ok(Loaded { checker, outcome, warnings, scope })
    }
}

fn add_names(tokens: &[Token], names: &mut HashSet<Name>) {
    let Some(_level) = nest::enter() else { return };
    for t in tokens {
        match &t.tok {
            Tok::Name(name) => names.extend(name.split('.').map(Name::from)),
            Tok::Interpolation(parts) => {
                parts.iter().for_each(|p| if let Part::Code(tokens, _) = p { add_names(tokens, names) });
            }
            _ => (),
        }
    }
}

/// What a check gives besides the checker.
struct Checked {
    outcome: Outcome,
    warnings: Vec<Warning>,
    scope: Scope,
}

fn finish(checker: &Checker, result: Result<Outcome, Error>, scope: Scope, mut warnings: Vec<Warning>, sources: &mut Sources) -> Result<Checked, Failed> {
    let result = nest::check().and(result);
    // a warning can be about the code that shows the value of the entry (`ENTRY_SOURCE`)
    for name in checker.sources.iter().skip(sources.len()) {
        sources.add(Source::new(name, ""));
    }
    warnings.extend(checker.warnings.iter().cloned());
    match result {
        Ok(outcome) => Ok(Checked { outcome, warnings, scope }),
        Err(error) => Err(Failed { error, warnings }),
    }
}

impl Loaded {
    /// The names of the program and their types, as `rana check` prints them.
    pub fn report(&self) -> String {
        let lines: Vec<_> = self.outcome.report.iter().map(|(name, text)| format!("{name}: {text}")).collect();
        lines.join("\n")
    }
}

/// An error, and the warnings found before it.
pub struct Failed {
    pub error: Error,
    pub warnings: Vec<Warning>,
}

impl Failed {
    /// Whether the error has the note about a right side that was read as a type annotation.
    pub fn has_hint(&self) -> bool {
        self.error.notes.iter().any(|n| n.msg.contains(HINT))
    }
}

const HINT: &str = "is read as a type annotation, because its right side starts with a type name";

/// The errors that such a right side can cause.
pub const HINTED: [&str; 6] = ["E0296", "E0451", "E0407", "E0262", "E0408", "E0409"];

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
    /// Checks and optimizes the prelude, for `read`.
    pub fn build() -> Result<Vec<u8>, Error> {
        let (mut checker, fresh) = Self::check()?;
        checker.read_builtin_types()?;
        let nothing = Library::default();
        let mut optimizer = Optimizer::new(&checker, &nothing);
        let slots = checker.slots.order.iter();
        let code = slots.filter_map(|slot| Some((slot.clone(), optimizer.global(slot)?))).collect();
        checker.locals = optimizer.locals;
        nest::check()?;
        Ok(stored::write(&checker, &code, fresh))
    }

    /// The prelude that `build` returned.
    pub fn read(bytes: impl Into<Cow<'static, [u8]>>) -> Self {
        let (checker, code, fresh) = stored::read(bytes.into());
        Prelude { checker, code, fresh }
    }

    pub fn new() -> Result<Self, Error> {
        Self::build().map(Self::read)
    }

    /// Checks the prelude from its source. Also returns how many names desugaring has made.
    pub fn check() -> Result<(Checker, usize), Error> {
        let mut sources = Sources::default();
        let number = sources.add(Source::new("<prelude>", PRELUDE));
        let tokens = lexer::tokens(sources.get(number), number, true)?;
        let mut types = parser::TypeNames::default();
        types.collect(&tokens);
        let items = parser::parse(&tokens, &types, &sources, true)?;
        let (tree, fresh) = lower::prelude_tree(items, &mut sources)?;
        let mut checker = Checker::new();
        checker.check_prelude(tree)?;
        Ok((checker, fresh))
    }

    pub fn checker(&self) -> &Checker {
        &self.checker
    }

    /// Checks a program. `sources` is what `sources()` returns, and gets the sources of the program.
    pub fn load(&self, case: &Case, sources: &mut Sources) -> Result<Loaded, Failed> {
        self.load_with(case, sources, || ())
    }

    /// `load` that says when the program is parsed and desugared.
    pub fn load_with(&self, case: &Case, sources: &mut Sources, parsed: impl FnOnce()) -> Result<Loaded, Failed> {
        let mut checker = self.checker.clone();
        let Checked { outcome, warnings, scope } = self.check_with(&mut checker, case, sources, parsed)?;
        Ok(Loaded { checker, outcome, warnings, scope })
    }

    /// Checks a program for an editor. The checker has the `Record`, also after an error.
    pub fn record(&self, case: &Case, sources: &mut Sources) -> (Result<Vec<Warning>, Failed>, Checker) {
        let mut checker = self.checker.clone();
        checker.record = Some(Record::default());
        let result = self.check_with(&mut checker, case, sources, || ());
        (result.map(|checked| checked.warnings), checker)
    }

    /// Checks a program with a copy of the checker of the prelude.
    fn check_with(&self, checker: &mut Checker, case: &Case, sources: &mut Sources, parsed: impl FnOnce()) -> Result<Checked, Failed> {
        let first = sources.len();
        self.check_once(checker, case, sources, parsed).map_err(|mut failed| {
            let e = &mut failed.error;
            if let Some(pos) = e.pos.filter(|_| HINTED.contains(&e.code)) {
                e.notes.extend(self.annotation_hint(case, sources, first, pos));
            }
            failed
        })
    }

    fn check_once(&self, checker: &mut Checker, case: &Case, sources: &mut Sources, parsed: impl FnOnce()) -> Result<Checked, Failed> {
        nest::start();
        let Project { namespaces, entry, mut warnings } = project::read(case, sources)?;
        let names = sources.names().skip(checker.sources.len()).collect();
        let (mut tree, found, scope) = lower::program(namespaces, Scope::new(self.fresh), names)?;
        warnings.extend(found);
        tree.entry = entry.clone().map(|e| (e.name, e.pos));
        tree.needs_entry = case.mode == Mode::Run;
        tree.base = case.base.as_str().into();
        parsed();
        checker.modules.given = case.modules.clone();
        let result = checker.check_program(tree);
        let checked = finish(checker, result, scope, warnings, sources)?;
        if let Some(Ident { name, pos }) = entry.filter(|_| case.mode == Mode::Run && checked.outcome.is_server) {
            let msg = format!("the entry `{name}` is the handler of a server (`Request -> Eff {{..}} Response`); start it with `rana serve`, or make a Worker with `rana bundle --target workers`");
            return Err(Failed { error: Error::new(Kind::Type, "E0573", pos, msg), warnings: checked.warnings });
        }
        Ok(checked)
    }

    /// The code of a checked program.
    pub fn compile(&self, loaded: &Loaded) -> Result<Program, Error> {
        let mut optimizer = Optimizer::new(&loaded.checker, &self.code);
        let program = compile::compile(&loaded.checker, &loaded.outcome, &mut optimizer);
        nest::check().and(program)
    }

    /// If the program checks once the right side of the binding `name: Type ...` at or before `error` is in
    /// parentheses, a note that says so. `first` is the number of the first source of the program.
    fn annotation_hint(&self, case: &Case, sources: &Sources, first: usize, error: Pos) -> Option<Note> {
        let (name, text) = case.texts.get(error.source.checked_sub(first)?)?;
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
        let fixed_case = Case { modules: case.modules.clone(), open: case.open.clone(), ..Case::new(case.texts.iter().map(fix).collect(), &case.base, Mode::Check) };
        let mut fixed_sources = self::sources();
        debug_assert!(sources.len() >= fixed_sources.len());
        self.check_once(&mut self.checker.clone(), &fixed_case, &mut fixed_sources, || ()).ok()?;
        let words: Vec<&str> = right.split([' ', '\t', '\n', '\r']).filter(|w| !w.is_empty()).collect();
        let mut shown = words.join(" ");
        if shown.chars().count() > 40 {
            shown = shown.chars().take(37).chain("...".chars()).collect();
        }
        let msg = format!("`{bound}: {shown}` {HINT}; if it is meant as a value, wrap the right side in parentheses: `{bound}: ({shown})`");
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
