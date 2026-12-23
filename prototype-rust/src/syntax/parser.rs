//! The parser. Every item of a block ends with a `,`. The right side of a binding is a type annotation or a value;
//! to tell, the parser needs the names of all types that the program defines (`TypeNames`), which are collected from
//! the tokens before.

use super::ast::*;
use super::lexer::{Part, Tok, Token};
use super::{fail, is_lower_start, is_upper_name, last_segment, Parsed};
use crate::check::core::Literal;
use crate::check::tree::{self, Pattern, PatternArg, PatternKind};
use crate::check::types::Name;
use crate::diag::{Error, Kind, Pos};
use crate::nest;
use crate::source::Sources;
use std::collections::HashSet;

/// The names of types of the language, the built-ins and the prelude.
const KNOWN_TYPES: [&str; 27] = [
    "Num", "Float", "Text", "Bytes", "Array", "Io", "Regex", "Seed", "Map", "Set", "Type", "Bool", "Maybe", "Result",
    "List", "Order", "Unit", "Error", "Run", "Pair", "Test", "Eff", "Request", "Response", "Http", "Json", "Url",
];

pub struct TypeNames(HashSet<Name>);

impl Default for TypeNames {
    fn default() -> Self {
        TypeNames(KNOWN_TYPES.iter().map(|n| (*n).into()).collect())
    }
}

impl TypeNames {
    /// Adds the names after `type`, `alias` and `effect`.
    pub fn collect(&mut self, tokens: &[Token]) {
        let Some(_level) = nest::enter() else { return };
        for (i, t) in tokens.iter().enumerate() {
            match &t.tok {
                Tok::Keyword("type" | "alias" | "effect") => {
                    if let Some(Token { tok: Tok::Name(n), .. }) = tokens.get(i + 1) {
                        self.0.insert(n.clone());
                    }
                }
                Tok::Interpolation(parts) => {
                    for p in parts {
                        if let Part::Code(tokens, _) = p {
                            self.collect(tokens);
                        }
                    }
                }
                _ => (),
            }
        }
    }

    fn has(&self, name: &str) -> bool {
        is_upper_name(name) && self.0.contains(last_segment(name))
    }
}

/// `!` marks a strict field and can only be written in the constructors of `type`.
fn check_bangs(tokens: &[Token]) -> Parsed<()> {
    let mut depth = 0;
    // the depth of the definition of a type
    let mut in_type: Option<i64> = None;
    for t in tokens {
        match &t.tok {
            // after a bracket that closes nothing, the Scala version finds no type
            Tok::Keyword("type") if in_type.is_none() => in_type = Some(depth).filter(|d| *d >= 0),
            tok if tok.is_open() => depth += 1,
            tok if tok.is_close() => {
                depth -= 1;
                in_type = in_type.filter(|d| depth >= *d);
            }
            Tok::Comma => in_type = in_type.filter(|d| depth != *d),
            Tok::Sym("!") if in_type.is_none() => {
                return fail("E0390", t.pos, "`!` marks a strict field and can only be written before the type of a field of a constructor in `type` (`type Point: | Point !Num !Num,`)")
            }
            _ => (),
        }
    }
    Ok(())
}

/// The items of a source. `internal`: names can be written as in the prelude.
pub fn parse(tokens: &[Token], types: &TypeNames, sources: &Sources, internal: bool) -> Parsed<Vec<Item>> {
    check_bangs(tokens)?;
    Parser { tokens, next: 0, types, sources, internal }.source(false)
}

/// The items of an input of `rana -e`, which can be expressions.
pub fn parse_input(tokens: &[Token], types: &TypeNames, sources: &Sources) -> Parsed<Vec<Item>> {
    check_bangs(tokens)?;
    Parser { tokens, next: 0, types, sources, internal: false }.source(true)
}

/// A type alone, as in the table of the built-ins.
pub fn parse_type(tokens: &[Token], types: &TypeNames, sources: &Sources) -> Parsed<Type> {
    Parser { tokens, next: 0, types, sources, internal: true }.ty()
}

struct Parser<'a> {
    /// the last is `Tok::End`, which is never passed
    tokens: &'a [Token],
    next: usize,
    types: &'a TypeNames,
    sources: &'a Sources,
    internal: bool,
}

const COMMA_MISSING: &str = "expected `,` here (every item of a block, including the last one, ends with `,`)";

impl<'a> Parser<'a> {
    // ---- tokens ----

    fn peek(&self) -> &'a Token {
        &self.tokens[self.next]
    }

    fn peek_at(&self, k: usize) -> &'a Token {
        &self.tokens[(self.next + k).min(self.tokens.len() - 1)]
    }

    fn sees(&self, sym: &str) -> bool {
        matches!(self.peek().tok, Tok::Sym(s) if s == sym)
    }

    fn sees_keyword(&self, word: &str) -> bool {
        matches!(self.peek().tok, Tok::Keyword(w) if w == word)
    }

    fn advance(&mut self) -> &'a Token {
        let t = self.peek();
        if self.next + 1 < self.tokens.len() {
            self.next += 1;
        }
        t
    }

    fn expected<T>(&self, what: &str) -> Parsed<T> {
        let t = self.peek();
        if t.tok == Tok::Keyword("if") && what == "an expression" {
            return fail("E0126", t.pos, "`if` only starts the guard of a `case` arm (`| p if condition -> e`); to choose between two values, write `case condition | True -> a | False -> b`");
        }
        fail("E0262", t.pos, format!("expected {what}, but found `{}`", t.tok.text()))
    }

    fn expect(&mut self, sym: &str, what: &str) -> Parsed<()> {
        if !self.sees(sym) {
            return self.expected(what);
        }
        self.advance();
        Ok(())
    }

    /// A name that `is_right` accepts, or the error.
    fn ident(&mut self, is_right: impl Fn(&str) -> bool, code: &'static str, msg: &str) -> Parsed<Ident> {
        let t = self.advance();
        match &t.tok {
            Tok::Name(n) if is_right(n) => Ok(Ident { name: n.clone(), pos: t.pos }),
            _ => fail(code, t.pos, msg),
        }
    }

    // ---- items and their commas ----

    /// Where the last token ended.
    fn last_end(&self) -> Pos {
        let pos = self.peek().pos;
        match self.next {
            0 => pos,
            i => Pos { offset: self.tokens[i - 1].end, ..pos },
        }
    }

    fn expect_comma(&mut self) -> Parsed<()> {
        let t = self.peek();
        match &t.tok {
            Tok::Comma => {
                self.advance();
                Ok(())
            }
            tok if t.starts_line || matches!(tok, Tok::Sym("}") | Tok::End) => fail("E0119", self.last_end(), COMMA_MISSING),
            tok => fail("E0123", t.pos, format!("expected `,` or the rest of the item, but found `{}` (every item of a block ends with `,`)", tok.text())),
        }
    }

    /// Reads an item. If it has an error, but a line before the error starts like a new item, the error is the
    /// missing `,` before that line.
    fn with_comma_hint<T>(&mut self, read: impl FnOnce(&mut Self) -> Parsed<T>) -> Parsed<T> {
        let start = self.next;
        read(self).map_err(|e| match e.pos {
            Some(pos) if e.kind == Kind::Syntax && e.code != "E0119" => match self.missing_comma(start, pos) {
                Some(pos) => Error::new(Kind::Syntax, "E0119", pos, COMMA_MISSING),
                None => e,
            },
            _ => e,
        })
    }

    fn missing_comma(&self, start: usize, error: Pos) -> Option<Pos> {
        let starts_item = |j: usize| match &self.tokens[j].tok {
            Tok::Name(_) => matches!(self.tokens.get(j + 1), Some(Token { tok: Tok::Sym(":" | "<-" | "@"), .. })),
            Tok::Keyword("type" | "alias" | "effect" | "project") => j + 1 < self.tokens.len(),
            _ => false,
        };
        let mut depth = 0;
        for (j, t) in self.tokens.iter().enumerate().skip(start + 1) {
            if t.pos.offset > error.offset || t.tok == Tok::End {
                return None;
            }
            if t.tok.is_open() {
                depth += 1;
            } else if t.tok.is_close() {
                depth -= 1;
            } else if depth == 0 && t.starts_line && starts_item(j) {
                return Some(Pos { offset: self.tokens[j - 1].end, ..error });
            }
        }
        None
    }

    fn no_extra_comma(&self) -> Parsed<()> {
        if self.peek().tok == Tok::Comma {
            return fail("E0124", self.peek().pos, "this `,` ends no item (write `,` once after each item)");
        }
        Ok(())
    }

    /// The items of a `{ }` up to the `}`. Each ends with `,`.
    fn lines<T>(&mut self, mut one: impl FnMut(&mut Self) -> Parsed<T>) -> Parsed<Vec<T>> {
        let mut items = Vec::new();
        loop {
            self.no_extra_comma()?;
            match self.peek().tok {
                Tok::Sym("}") => {
                    self.advance();
                    return Ok(items);
                }
                Tok::End => return self.expected("`}`"),
                _ => items.push(self.with_comma_hint(|p| {
                    let item = one(p)?;
                    p.expect_comma()?;
                    Ok(item)
                })?),
            }
        }
    }

    fn source(&mut self, with_expressions: bool) -> Parsed<Vec<Item>> {
        let mut items = Vec::new();
        loop {
            self.no_extra_comma()?;
            let no_bracket = |p: &Self| match p.peek().tok {
                Tok::Sym("}") => fail("E0294", p.peek().pos, "this `}` has no matching `{`"),
                _ => Ok(()),
            };
            if self.peek().tok == Tok::End {
                return Ok(items);
            }
            no_bracket(self)?;
            items.push(self.with_comma_hint(|p| {
                let item = p.item(with_expressions)?;
                no_bracket(p)?;
                p.expect_comma()?;
                Ok(item)
            })?);
        }
    }

    // ---- looking ahead ----

    /// The number of the token that closes the bracket at `start`.
    fn matching(&self, start: usize) -> Option<usize> {
        let mut depth = 0;
        for (j, t) in self.tokens.iter().enumerate().skip(start) {
            if t.tok.is_open() {
                depth += 1;
            } else if t.tok.is_close() {
                if depth == 1 {
                    return Some(j);
                }
                depth -= 1;
            } else if t.tok == Tok::End {
                return None;
            }
        }
        None
    }

    /// Whether a `(pattern): value` starts here.
    fn sees_destructuring(&self) -> bool {
        self.sees("(") && self.matching(self.next).is_some_and(|j| self.tokens.get(j + 1).is_some_and(|t| t.tok == Tok::Sym(":")))
    }

    /// The tokens of the right side that starts here.
    fn right_side(&self) -> &'a [Token] {
        let mut depth = 0;
        let rest = &self.tokens[self.next..];
        let end = rest.iter().position(|t| {
            if t.tok.is_open() {
                depth += 1;
            } else if t.tok.is_close() {
                depth -= 1;
            }
            depth < 0 || depth == 0 && matches!(t.tok, Tok::Comma | Tok::End | Tok::Keyword("deprecated"))
        });
        &rest[..end.unwrap_or(rest.len())]
    }

    /// Whether the right side that starts here is a type annotation.
    fn is_annotation(&self) -> Parsed<bool> {
        let right = self.right_side();
        let Some(first) = right.first() else {
            return fail("E0281", self.peek().pos, "the right side of the binding is empty");
        };
        match &first.tok {
            Tok::Sym("\\" | "{") | Tok::Keyword("case" | "do" | "extern" | "handle") => return Ok(false),
            Tok::Sym("(") if self.peek_at(1).tok == Tok::Keyword("has") => return Ok(true),
            Tok::Sym("(") if self.matching(self.next) == Some(self.next + right.len() - 1) => return Ok(false),
            _ => (),
        }
        let mut depth = 0;
        for t in right {
            if t.tok.is_open() {
                depth += 1;
            } else if t.tok.is_close() {
                depth -= 1;
            } else if depth == 0 && matches!(t.tok, Tok::Sym("->") | Tok::Keyword("where")) {
                return Ok(true);
            }
        }
        Ok(matches!(&first.tok, Tok::Name(n) if self.types.has(n)))
    }

    // ---- types ----

    fn ty(&mut self) -> Parsed<Type> {
        let left = self.type_application()?;
        if !self.sees("->") {
            return Ok(left);
        }
        let _level = nest::level()?;
        let pos = self.advance().pos;
        Ok(Type::Arrow(left.into(), self.ty()?.into(), pos))
    }

    fn type_application(&mut self) -> Parsed<Type> {
        let head = self.type_atom()?;
        let mut args = Vec::new();
        while self.sees_type_atom() {
            args.push(self.type_atom()?);
        }
        let pos = head.pos();
        Ok(if args.is_empty() { head } else { Type::App(head.into(), args, pos) })
    }

    fn sees_type_atom(&self) -> bool {
        match &self.peek().tok {
            Tok::Name(n) => &**n != "|>",
            tok => matches!(tok, Tok::Sym("(" | "{")),
        }
    }

    fn type_atom(&mut self) -> Parsed<Type> {
        let _level = nest::level()?;
        let t = self.peek();
        let pos = t.pos;
        match &t.tok {
            Tok::Name(n) if is_upper_name(n) => {
                self.advance();
                Ok(Type::Name(Ident { name: n.clone(), pos }))
            }
            Tok::Name(n) if is_lower_start(n) => {
                self.advance();
                Ok(Type::Var(Ident { name: n.clone(), pos }))
            }
            Tok::Sym("(") if self.peek_at(1).tok == Tok::Keyword("has") => {
                self.advance();
                self.advance();
                let mut names = Vec::new();
                while let Tok::Name(n) = &self.peek().tok {
                    if &**n == "|>" {
                        break;
                    }
                    names.push(Ident { name: n.clone(), pos: self.advance().pos });
                }
                if names.is_empty() {
                    return fail("E0389", self.peek().pos, "write the names after `has`, such as `(has inspect)`");
                }
                self.expect(")", "`)` after the names of `(has ...)`")?;
                Ok(Type::Has(names, pos))
            }
            Tok::Sym("(") => {
                self.advance();
                let ty = self.ty()?;
                self.expect(")", "`)`")?;
                Ok(ty)
            }
            Tok::Sym("{") => {
                self.advance();
                self.effect_row(pos)
            }
            Tok::Num(_) | Tok::Float(_) | Tok::Str(_) | Tok::Interpolation(_) => {
                fail("E0263", pos, "a literal cannot appear in a type (if this is a value, wrap the whole right side in parentheses, like `p: (Point 0 0)`)")
            }
            _ => self.expected("a type"),
        }
    }

    /// The effects after `{`, up to the `}`.
    fn effect_row(&mut self, pos: Pos) -> Parsed<Type> {
        let mut effects = Vec::new();
        let mut tail: Option<Ident> = None;
        loop {
            let t = self.peek();
            match t.tok {
                Tok::Sym("}") => {
                    self.advance();
                    return Ok(Type::Row { effects, tail, pos });
                }
                Tok::Comma => {
                    return fail("E0386", t.pos, "`,` cannot be used in an effect row (separate the effects with spaces, and wrap applied effects in parentheses: `{Io (Fail Error)}`)")
                }
                Tok::Sym("..") => {
                    self.advance();
                    if tail.is_some() {
                        return fail("E0370", t.pos, "an effect row can have only one `..`");
                    }
                    match &self.peek().tok {
                        Tok::Name(n) if is_lower_start(n) => {
                            tail = Some(Ident { name: n.clone(), pos: self.advance().pos });
                        }
                        _ => return fail("E0371", t.pos, "write a type variable after `..` in an effect row"),
                    }
                }
                _ if tail.is_some() => return fail("E0372", t.pos, "`..r` must be the last part of an effect row"),
                _ => effects.push(self.type_atom()?),
            }
        }
    }

    // ---- patterns ----

    fn pattern(&mut self) -> Parsed<Pattern> {
        let _level = nest::level()?;
        let t = self.peek();
        match &t.tok {
            Tok::Name(n) if is_upper_name(n) => {
                self.advance();
                let mut args = Vec::new();
                while self.sees_pattern() {
                    args.push(self.pattern_arg()?);
                }
                Ok(Pattern { kind: PatternKind::Ctor(n.clone(), args), pos: t.pos })
            }
            _ => self.pattern_atom(),
        }
    }

    fn sees_pattern(&self) -> bool {
        match &self.peek().tok {
            Tok::Name(n) => &**n != "|>",
            tok => matches!(tok, Tok::Num(_) | Tok::Float(_) | Tok::Str(_) | Tok::Sym("(" | "[")),
        }
    }

    /// `pattern`, `(field)` or `(field pattern)`.
    fn pattern_arg(&mut self) -> Parsed<PatternArg> {
        if self.sees("(") {
            let t = self.peek_at(1);
            if let Tok::Name(field) = &t.tok {
                if is_lower_start(field) && &**field != "_" {
                    self.advance();
                    self.advance();
                    let pattern = if self.sees(")") { None } else { Some(self.pattern()?) };
                    self.expect(")", "`)`")?;
                    return Ok(PatternArg::Field(field.clone(), t.pos, pattern));
                }
            }
        }
        self.pattern_atom().map(PatternArg::Positional)
    }

    fn pattern_atom(&mut self) -> Parsed<Pattern> {
        let _level = nest::level()?;
        let t = self.peek();
        let pos = t.pos;
        let kind = match &t.tok {
            Tok::Name(n) if &**n == "_" => PatternKind::Wild,
            Tok::Name(n) if is_upper_name(n) => PatternKind::Ctor(n.clone(), Vec::new()),
            Tok::Name(n) if is_lower_start(n) => {
                if n.contains('.') {
                    return fail("E0264", pos, format!("`{n}` in a pattern must not contain `.`"));
                }
                PatternKind::Var(n.clone())
            }
            Tok::Name(n) => return fail("E0268", pos, format!("`{n}` cannot be used in a pattern")),
            Tok::Num(_) | Tok::Float(_) | Tok::Str(_) => {
                let literal = literal(&t.tok).expect("a token of a literal");
                PatternKind::Lit(tree::Expr::new(tree::ExprKind::Lit(literal), pos))
            }
            Tok::Interpolation(_) => return fail("E0265", pos, "a string with `\\( )` cannot be a pattern"),
            Tok::Sym("(") => {
                self.advance();
                let p = self.pattern()?;
                self.expect(")", "`)`")?;
                return Ok(p);
            }
            Tok::Sym("[") => {
                self.advance();
                return Ok(Pattern { kind: self.list_pattern()?, pos });
            }
            _ => return self.expected("a pattern"),
        };
        self.advance();
        Ok(Pattern { kind, pos })
    }

    /// The patterns after `[`, up to the `]`.
    fn list_pattern(&mut self) -> Parsed<PatternKind> {
        let (mut front, mut back) = (Vec::new(), Vec::new());
        let mut rest: Option<(Name, Pos)> = None;
        loop {
            match self.peek().tok {
                Tok::Sym("]") => {
                    self.advance();
                    return Ok(PatternKind::List { front, rest, back });
                }
                Tok::Sym("..") => {
                    let pos = self.advance().pos;
                    if rest.is_some() {
                        return fail("E0266", pos, "a list pattern can contain `..` only once");
                    }
                    match &self.peek().tok {
                        Tok::Name(n) if is_lower_start(n) => rest = Some((n.clone(), self.advance().pos)),
                        _ => return fail("E0267", pos, "write a name or `_` after `..`"),
                    }
                }
                _ if rest.is_none() => front.push(self.pattern_atom()?),
                _ => back.push(self.pattern_atom()?),
            }
        }
    }

    // ---- expressions ----

    /// Whether an expression starts here that goes as far to the right as it can.
    fn sees_prefix(&self) -> bool {
        matches!(self.peek().tok, Tok::Sym("\\") | Tok::Keyword("case" | "do" | "extern" | "handle"))
    }

    fn sees_atom(&self) -> bool {
        match &self.peek().tok {
            Tok::Name(n) => &**n != "|>",
            Tok::Num(_) | Tok::Float(_) | Tok::Str(_) | Tok::Interpolation(_) => true,
            tok => tok.is_open(),
        }
    }

    fn sees_pipe(&self) -> bool {
        matches!(&self.peek().tok, Tok::Name(n) if &**n == "|>")
    }

    // The functions that call each other for nested expressions are kept small, and the parts that not every expression
    // needs are functions that are not inlined: a browser has little space for calls (see `nest.rs`).

    fn expr(&mut self) -> Parsed<Expr> {
        let first = self.application()?;
        if self.sees_pipe() { self.pipes(first) } else { Ok(first) }
    }

    #[inline(never)]
    fn pipes(&mut self, mut left: Expr) -> Parsed<Expr> {
        // each `|>` puts what is before it one level deeper
        let mut levels = Vec::new();
        while self.sees_pipe() {
            levels.push(nest::level()?);
            let pipe = self.pipe();
            let right = self.application()?;
            let pos = pipe.pos;
            left = Expr { kind: ExprKind::App(pipe.into(), vec![left, right]), pos };
        }
        Ok(left)
    }

    fn pipe(&mut self) -> Expr {
        Expr { kind: ExprKind::Var("|>".into()), pos: self.advance().pos }
    }

    #[inline(always)]
    fn application(&mut self) -> Parsed<Expr> {
        if self.sees_prefix() {
            return self.prefix();
        }
        let head = if self.sees_pipe() {
            self.pipe()
        } else if self.sees_keyword("resume") {
            self.resume()?
        } else if self.sees_atom() {
            self.atom()?
        } else {
            return self.expected("an expression");
        };
        if self.sees_atom() || self.sees_prefix() || self.sees("@") { self.arguments(head) } else { Ok(head) }
    }

    #[inline(never)]
    fn resume(&mut self) -> Parsed<Expr> {
        let _level = nest::level()?;
        let pos = self.advance().pos;
        if !self.sees_atom() {
            return fail("E0374", pos, "write the value to resume with after `resume` (`resume v`)");
        }
        Ok(Expr { kind: ExprKind::Resume(self.atom()?.into()), pos })
    }

    /// The arguments of `head`, and the types after `@`.
    #[inline(never)]
    fn arguments(&mut self, mut head: Expr) -> Parsed<Expr> {
        let _level = nest::level()?;
        let mut args = Vec::new();
        loop {
            if self.sees_atom() {
                args.push(self.atom()?);
            } else if self.sees("@") {
                match args.pop() {
                    Some(last) => args.push(self.type_after_at(last)?),
                    None => head = self.type_after_at(head)?,
                }
            } else {
                if self.sees_prefix() {
                    args.push(self.prefix()?);
                }
                let pos = head.pos;
                return Ok(if args.is_empty() { head } else { Expr { kind: ExprKind::App(head.into(), args), pos } });
            }
        }
    }

    #[inline(never)]
    fn type_after_at(&mut self, e: Expr) -> Parsed<Expr> {
        let pos = self.advance().pos;
        let ty = self.type_atom()?;
        let _level = nest::level()?;
        Ok(Expr { kind: ExprKind::At(e.into(), ty), pos })
    }

    fn prefix(&mut self) -> Parsed<Expr> {
        let _level = nest::level()?;
        let t = self.advance();
        let pos = t.pos;
        let kind = match t.tok {
            Tok::Sym("\\") => self.lambda(pos),
            Tok::Keyword("case") => self.case(pos),
            Tok::Keyword("do") => self.do_block(pos),
            Tok::Keyword("handle") => self.handle(pos),
            _ => match (&self.advance().tok, &self.advance().tok) {
                (Tok::Str(module), Tok::Str(function)) => {
                    Ok(ExprKind::Extern { module: module.clone(), function: function.clone() })
                }
                _ => fail("E0273", pos, "write `extern \"module.wasm\" \"function\"`"),
            },
        };
        Ok(Expr { kind: kind?, pos })
    }

    #[inline(never)]
    fn lambda(&mut self, pos: Pos) -> Parsed<ExprKind> {
        let params = self.params()?;
        if params.is_empty() {
            return fail("E0270", pos, "a lambda needs at least one parameter");
        }
        Ok(ExprKind::Lambda(params, self.expr()?.into()))
    }

    #[inline(never)]
    fn case(&mut self, pos: Pos) -> Parsed<ExprKind> {
        let _level = nest::level()?;
        let value = self.expr()?;
        let mut arms = Vec::new();
        while self.sees("|") {
            arms.push(self.arm()?);
        }
        if arms.is_empty() {
            return fail("E0271", pos, "`case` needs at least one arm `| pattern -> expression`");
        }
        Ok(ExprKind::Case(value.into(), arms))
    }

    #[inline(never)]
    fn do_block(&mut self, pos: Pos) -> Parsed<ExprKind> {
        let _level = nest::level()?;
        self.expect("{", "`{` after `do`")?;
        let stmts = self.lines(Self::stmt)?;
        if stmts.is_empty() {
            return fail("E0272", pos, "`do { }` is empty");
        }
        Ok(ExprKind::Do(stmts))
    }

    #[inline(never)]
    fn handle(&mut self, pos: Pos) -> Parsed<ExprKind> {
        let _level = nest::level()?;
        let computation = self.expr()?;
        let mut arms = Vec::new();
        while self.sees("|") {
            arms.push(self.handle_arm()?);
        }
        if arms.is_empty() {
            return fail("E0376", pos, "`handle` needs at least one arm `| Effect.op patterns -> expression`");
        }
        Ok(ExprKind::Handle(computation.into(), arms))
    }

    /// The parameters after `\`, up to the `.`.
    #[inline(never)]
    fn params(&mut self) -> Parsed<Vec<Param>> {
        let mut params = Vec::new();
        loop {
            let t = self.peek();
            match &t.tok {
                Tok::Sym(".") => {
                    self.advance();
                    return Ok(params);
                }
                Tok::Sym("->") => {
                    return fail("E0373", t.pos, "write `.` after the parameters of a lambda (`\\x y. body`); `->` is used in types and `case` arms")
                }
                Tok::Name(n) if &**n == "_" => params.push(Param::Wild(self.advance().pos)),
                Tok::Name(n) if is_lower_start(n) && !n.contains('.') => {
                    params.push(Param::Name(Ident { name: n.clone(), pos: self.advance().pos }));
                }
                Tok::Sym("(") => params.push(self.param_in_parens()?),
                Tok::Name(n) if is_upper_name(n) => {
                    return fail("E0269", t.pos, format!("a lambda parameter cannot be the constructor `{n}` (destructure with `\\({n} ...)`)"))
                }
                _ => return self.expected("a parameter or `.`"),
            }
        }
    }

    /// `(x Type)` or `(pattern)`.
    fn param_in_parens(&mut self) -> Parsed<Param> {
        let t = self.peek_at(1);
        match &t.tok {
            Tok::Name(n) if is_lower_start(n) && self.peek_at(2).tok != Tok::Sym(")") && !n.contains('.') => {
                self.advance();
                self.advance();
                let ty = self.ty()?;
                self.expect(")", "`)`")?;
                Ok(Param::Typed(Ident { name: n.clone(), pos: t.pos }, ty))
            }
            _ => self.pattern_atom().map(Param::Pattern),
        }
    }

    fn arm(&mut self) -> Parsed<Arm> {
        let pos = self.peek().pos;
        let mut patterns = Vec::new();
        while self.sees("|") {
            self.advance();
            patterns.push(self.pattern()?);
        }
        let guard = if self.sees_keyword("if") {
            self.advance();
            Some(self.expr()?)
        } else {
            None
        };
        self.expect("->", "`->` after the pattern")?;
        Ok(Arm { patterns, guard, body: self.expr()?, pos })
    }

    #[inline(never)]
    fn handle_arm(&mut self) -> Parsed<HandleArm> {
        let _level = nest::level()?;
        let pos = self.advance().pos;
        let t = self.peek();
        let op = match &t.tok {
            Tok::Name(n) if &**n == "pure" || n.contains('.') && !is_upper_name(n) => {
                self.advance();
                Ident { name: n.clone(), pos: t.pos }
            }
            _ => return fail("E0375", t.pos, "an arm of `handle` starts with an operation `Effect.op` or `pure`"),
        };
        let mut patterns = Vec::new();
        while self.sees_pattern() {
            patterns.push(self.pattern_atom()?);
        }
        self.expect("->", "`->` after the patterns")?;
        Ok(HandleArm { op, patterns, body: self.expr()?, pos })
    }

    #[inline(never)]
    fn stmt(&mut self) -> Parsed<Stmt> {
        let _level = nest::level()?;
        let t = self.peek();
        match (&t.tok, &self.peek_at(1).tok) {
            (Tok::Name(n), Tok::Sym(sym @ ("<-" | ":"))) if is_lower_start(n) => {
                let name = Ident { name: n.clone(), pos: t.pos };
                self.advance();
                self.advance();
                if *sym == "<-" {
                    Ok(Stmt::Bind(name, self.expr()?))
                } else if self.is_annotation()? {
                    Ok(Stmt::Annotation(name, self.ty()?))
                } else {
                    Ok(Stmt::Let(name, self.expr()?))
                }
            }
            (Tok::Sym("("), _) if self.sees_destructuring() => {
                let p = self.pattern_atom()?;
                self.expect(":", "`:`")?;
                Ok(Stmt::Destructure(p, self.expr()?, t.pos))
            }
            (Tok::Name(n), Tok::Sym(":")) if is_upper_name(n) => {
                fail("E0355", t.pos, "a namespace can only be bound directly inside a file or a namespace (not inside `{ }` or `do { }`)")
            }
            _ => self.expr().map(Stmt::Expr),
        }
    }

    fn atom(&mut self) -> Parsed<Expr> {
        let _level = nest::level()?;
        let t = self.peek();
        let pos = t.pos;
        if let Tok::Name(n) = &t.tok {
            if n.starts_with(|c: char| c.is_ascii_digit()) {
                return version_form(n, pos);
            }
        }
        self.advance();
        let kind = match &t.tok {
            Tok::Name(n) => Ok(ExprKind::Var(n.clone())),
            Tok::Num(_) | Tok::Float(_) | Tok::Str(_) => Ok(ExprKind::Lit(literal(&t.tok).expect("a token of a literal"))),
            Tok::Interpolation(parts) => self.pieces(parts, pos).map(ExprKind::Interpolation),
            Tok::Sym("(") => self.parens(pos),
            Tok::Sym("[") => return self.list_or_range(pos),
            Tok::Sym("%{") => self.map(),
            Tok::Sym("{") => self.block(pos),
            Tok::Sym("#record(") => self.record(),
            Tok::Sym("#copy(") => self.copy(),
            Tok::Sym("#re(") => self.regex(pos),
            _ => return self.expected("an expression"),
        };
        Ok(Expr { kind: kind?, pos })
    }

    /// `( )`, after the `(` at `pos`.
    #[inline(never)]
    fn parens(&mut self, pos: Pos) -> Parsed<ExprKind> {
        if self.sees(")") {
            return fail("E0274", pos, "`()` is not a value (the unit value is `Unit`)");
        }
        let e = self.expr()?;
        if !self.sees(")") {
            return self.not_closed(pos);
        }
        self.advance();
        Ok(ExprKind::Paren(e.into()))
    }

    #[inline(never)]
    fn not_closed<T>(&self, pos: Pos) -> Parsed<T> {
        let end = self.peek();
        let line = self.sources.line_number(end.pos);
        fail("E0125", pos, format!("this `(` is not closed: expected `)`, but found `{}` on line {line}", end.tok.text()))
    }

    /// The keys and values after `%{`.
    #[inline(never)]
    fn map(&mut self) -> Parsed<ExprKind> {
        let mut items = Vec::new();
        while !self.sees("}") {
            items.push(self.element("}")?);
        }
        self.advance();
        Ok(ExprKind::Map(items))
    }

    /// `{ }`, after the `{` at `pos`.
    #[inline(never)]
    fn block(&mut self, pos: Pos) -> Parsed<ExprKind> {
        let mut items = self.lines(|p| p.item(true))?;
        match items.pop() {
            None => fail("E0278", pos, "`{ }` is empty (it needs an expression as its last item)"),
            Some(Item::Expr(last)) => Ok(ExprKind::Block(items, last.into())),
            Some(_) => fail("E0279", pos, "the last item of `{ }` must be an expression, not a binding"),
        }
    }

    #[inline(never)]
    fn record(&mut self) -> Parsed<ExprKind> {
        let ctor = self.ctor_name("#record(")?;
        Ok(ExprKind::Record { ctor, fields: self.field_values()? })
    }

    #[inline(never)]
    fn copy(&mut self) -> Parsed<ExprKind> {
        let ctor = self.ctor_name("#copy(")?;
        if !self.sees_atom() {
            return self.expected("the value to copy");
        }
        let value = self.atom()?.into();
        Ok(ExprKind::Copy { ctor, value, fields: self.field_values()? })
    }

    #[inline(never)]
    fn regex(&mut self, pos: Pos) -> Parsed<ExprKind> {
        let x = self.advance();
        let Tok::Str(s) = &x.tok else {
            return fail("E0275", pos, "`#re( )` takes exactly one string literal without `\\( )`");
        };
        self.expect(")", "`)`")?;
        Ok(ExprKind::Regex(Ident { name: s.clone(), pos: x.pos }))
    }

    /// The parts of a string at `pos`.
    #[inline(never)]
    fn pieces(&self, parts: &'a [Part], pos: Pos) -> Parsed<Vec<Piece>> {
        let _level = nest::level()?;
        let mut pieces = Vec::with_capacity(parts.len());
        for part in parts {
            pieces.push(match part {
                Part::Text(s) => Piece::Text(s.clone()),
                Part::Code(tokens, offset) => {
                    let mut inner = Parser { tokens, next: 0, ..*self };
                    let e = inner.expr()?;
                    if inner.peek().tok != Tok::End {
                        return inner.expected("`)` (an interpolation `\\( )` holds one expression)");
                    }
                    Piece::Code(e, Pos { offset: *offset, ..pos })
                }
            });
        }
        Ok(pieces)
    }

    /// `[a b c]`, `[a .. b]` or `[a ..= b]`, after the `[` at `pos`.
    #[inline(never)]
    fn list_or_range(&mut self, pos: Pos) -> Parsed<Expr> {
        let mut items = Vec::new();
        loop {
            let t = self.peek();
            match t.tok {
                Tok::Sym("]") => {
                    self.advance();
                    // as in the Scala version, a list whose only element is a range is that range
                    if let [Expr { kind: ExprKind::Range { .. }, .. }] = items[..] {
                        return Ok(items.remove(0));
                    }
                    return Ok(Expr { kind: ExprKind::List(items), pos });
                }
                Tok::Sym(sym @ (".." | "..=")) => {
                    self.advance();
                    let two_ends = "a range `[a .. b]` has exactly two ends";
                    let (Some(from), true) = (items.pop(), items.is_empty()) else {
                        return fail("E0378", t.pos, two_ends);
                    };
                    if !self.sees_atom() {
                        return fail("E0377", t.pos, "a range needs its end: `[a .. b]` or `[a ..= b]`");
                    }
                    let to = self.atom()?;
                    if !self.sees("]") {
                        return fail("E0378", self.peek().pos, two_ends);
                    }
                    self.advance();
                    let kind = ExprKind::Range { from: from.into(), to: to.into(), inclusive: sym == "..=" };
                    return Ok(Expr { kind, pos: t.pos });
                }
                _ => items.push(self.element("]")?),
            }
        }
    }

    /// An element of `[ ]` or `%{ }`.
    fn element(&mut self, close: &str) -> Parsed<Expr> {
        if self.sees_prefix() {
            self.prefix()
        } else if self.sees_atom() {
            self.atom()
        } else {
            self.expected(&format!("an element or `{close}`"))
        }
    }

    fn ctor_name(&mut self, form: &str) -> Parsed<Ident> {
        self.ident(is_upper_name, "E0276", &format!("`{form}` must start with a constructor name"))
    }

    /// The fields `(name value)` up to the `)`.
    fn field_values(&mut self) -> Parsed<Vec<FieldValue>> {
        let _level = nest::level()?;
        let mut fields = Vec::new();
        loop {
            match self.peek().tok {
                Tok::Sym(")") => {
                    self.advance();
                    return Ok(fields);
                }
                Tok::Sym("(") => {
                    self.advance();
                    let field = self.ident(is_lower_start, "E0277", "write a field as `(name expression)`")?;
                    let value = self.expr()?;
                    self.expect(")", "`)`")?;
                    fields.push(FieldValue { field, value });
                }
                _ => return self.expected("`(field expression)` or `)`"),
            }
        }
    }

    // ---- bindings ----

    /// An item of a file, a namespace or (`in_block`) a `{ }`.
    fn item(&mut self, in_block: bool) -> Parsed<Item> {
        let _level = nest::level()?;
        let t = self.peek();
        let after = &self.peek_at(1).tok;
        match (&t.tok, after) {
            (Tok::Keyword("deprecated"), _) => {
                fail("E0295", t.pos, "an item cannot start with `deprecated` (write `deprecated \"...\"` before the `,` of a binding or a type definition)")
            }
            (Tok::Name(ns), Tok::Name(n)) if &**ns == "ns" && is_upper_name(n) => {
                fail("E0299", t.pos, format!("`ns` is not part of Ranuncula 0.16 (bind a namespace with `{n}: {{ ... }},`)"))
            }
            (Tok::Name(n), Tok::Sym(":")) if is_upper_name(n) && !n.contains('.') => {
                self.advance();
                self.advance();
                self.namespace(Ident { name: n.clone(), pos: t.pos })
            }
            (Tok::Keyword("project"), _) => self.project(),
            (Tok::Keyword("type"), _) => self.type_def().map(Item::Type),
            (Tok::Keyword("effect"), _) => self.effect_def().map(Item::Effect),
            (Tok::Keyword("alias"), _) => self.alias(),
            (Tok::Name(n), Tok::Sym("@")) => {
                self.advance();
                self.implementation(Ident { name: n.clone(), pos: t.pos })
            }
            (Tok::Name(n), Tok::Sym(":")) => self.binding(Ident { name: n.clone(), pos: t.pos }),
            (Tok::Sym("("), _) if self.sees_destructuring() => self.destructuring(t.pos),
            _ if in_block => self.expr().map(Item::Expr),
            (Tok::Name(n), _) if is_upper_name(n) => {
                fail("E0289", t.pos, format!("expected a binding; `{n}` starts with an uppercase letter (types are defined with `type`)"))
            }
            (Tok::Keyword(k), Tok::Sym(":")) => fail("E0297", t.pos, format!("`{k}` is a reserved word and cannot be a name")),
            _ => fail("E0290", t.pos, "expected a binding `name: value` (an expression cannot stand alone here)"),
        }
    }

    #[inline(never)]
    fn alias(&mut self) -> Parsed<Item> {
        self.advance();
        let name = self.ident(is_upper_name, "E0288", "a type name starts with an uppercase letter")?;
        let params = self.type_params();
        self.expect(":", "`:`")?;
        Ok(Item::Alias { name, params, ty: self.ty()?, deprecated: self.deprecation()? })
    }

    #[inline(never)]
    fn destructuring(&mut self, pos: Pos) -> Parsed<Item> {
        let pattern = self.pattern_atom()?;
        self.expect(":", "`:`")?;
        Ok(Item::Destructure { pattern, value: self.expr()?, pos })
    }

    /// `name @Type: value`, from the `@`.
    #[inline(never)]
    fn implementation(&mut self, name: Ident) -> Parsed<Item> {
        self.not_upper(&name.name, name.pos)?;
        self.advance();
        let mut types = vec![self.type_atom()?];
        while self.sees("@") {
            self.advance();
            types.push(self.type_atom()?);
        }
        let ty = if types.len() == 1 {
            types.remove(0)
        } else {
            let several = Type::Name(Ident { name: "#ats".into(), pos: name.pos });
            Type::App(several.into(), types, name.pos)
        };
        self.expect(":", "`:` after the implementation's type")?;
        Ok(Item::Implementation { name, ty, value: self.expr()? })
    }

    fn not_upper(&self, name: &str, pos: Pos) -> Parsed<()> {
        if is_upper_name(name) {
            return fail("E0282", pos, format!("`{name}`: a binding name must not start with an uppercase letter (types are defined with `type`)"));
        }
        Ok(())
    }

    /// What stands after `Name:`.
    #[inline(never)]
    fn namespace(&mut self, name: Ident) -> Parsed<Item> {
        let t = self.peek();
        match &t.tok {
            Tok::Sym("{") => {
                let _level = nest::level()?;
                self.advance();
                Ok(Item::Namespace(Namespace { name, items: self.lines(|p| p.item(false))? }))
            }
            Tok::Name(target)
                if is_upper_name(target) && matches!(self.peek_at(1).tok, Tok::Comma | Tok::Sym("}") | Tok::End) =>
            {
                self.advance();
                Ok(Item::NamespaceAlias { name, target: Ident { name: target.clone(), pos: t.pos } })
            }
            _ => {
                let name = name.name;
                fail("E0388", t.pos, format!("`{name}: ...`: a name starting with an uppercase letter binds a namespace (`{name}: {{ ... }}`) or an alias of a namespace (`{name}: Full.Name`); types are defined with `type`"))
            }
        }
    }

    /// `name: Type` or `name: value`.
    fn binding(&mut self, name: Ident) -> Parsed<Item> {
        self.check_bound_name(&name)?;
        if !self.is_annotation()? {
            return Ok(Item::Value { name, value: self.expr()?, deprecated: self.deprecation()? });
        }
        self.annotation(name)
    }

    /// Checks the name of a binding, and goes on after its `:`.
    #[inline(never)]
    fn check_bound_name(&mut self, name: &Ident) -> Parsed<()> {
        let has_dot = name.name.contains('.');
        self.advance();
        if !(has_dot && self.internal) {
            self.not_upper(&name.name, name.pos)?;
        }
        if has_dot && !self.internal {
            return fail("E0283", name.pos, format!("the binding name `{0}` must not contain `.` (a full name can be written only on the left of an implementation, `{0} @Type: ...`)", name.name));
        }
        self.advance();
        Ok(())
    }

    #[inline(never)]
    fn annotation(&mut self, name: Ident) -> Parsed<Item> {
        let ty = self.ty()?;
        if matches!(
            self.peek().tok,
            Tok::Num(_) | Tok::Float(_) | Tok::Str(_) | Tok::Interpolation(_)
                | Tok::Sym("[" | "%{" | "#record(" | "#copy(" | "#re(" | "\\")
        ) {
            let head = match &ty {
                Type::App(head, ..) => head,
                ty => ty,
            };
            let head = if let Type::Name(n) = head { &*n.name } else { "" };
            return fail("E0296", self.peek().pos, format!("`{}: {head} ...` is read as a type annotation, because its right side starts with the type name `{head}`, and a type cannot contain what follows", name.name));
        }
        Ok(Item::Annotation { name, ty, constraints: self.constraints()?, deprecated: self.deprecation()? })
    }

    /// `deprecated "description"`, if it is written.
    fn deprecation(&mut self) -> Parsed<Deprecation> {
        if !self.sees_keyword("deprecated") {
            return Ok(None);
        }
        let pos = self.advance().pos;
        let Tok::Str(description) = &self.advance().tok else {
            return fail("E0280", pos, "write `deprecated \"description\"`");
        };
        if self.sees_keyword("deprecated") {
            return self.deprecated_twice();
        }
        Ok(Some(Ident { name: description.clone(), pos }))
    }

    fn deprecated_twice<T>(&self) -> Parsed<T> {
        fail("E0293", self.peek().pos, "`deprecated` is written twice")
    }

    /// `where a has name... b has name...`, any number of times.
    fn constraints(&mut self) -> Parsed<Vec<Constraint>> {
        let mut all = Vec::new();
        while self.sees_keyword("where") {
            self.advance();
            let before = all.len();
            while let (Tok::Name(var), Tok::Keyword("has")) = (&self.peek().tok, &self.peek_at(1).tok) {
                if !is_lower_start(var) {
                    break;
                }
                let var = Ident { name: var.clone(), pos: self.advance().pos };
                self.advance();
                let mut names = Vec::new();
                while let Tok::Name(n) = &self.peek().tok {
                    if self.peek_at(1).tok == Tok::Keyword("has") {
                        break;
                    }
                    names.push(Ident { name: n.clone(), pos: self.advance().pos });
                }
                if names.is_empty() {
                    return fail("E0284", var.pos, "write the names after `has`");
                }
                all.push(Constraint { var, names });
            }
            if all.len() == before {
                return self.expected("`type-variable has name...` after `where`");
            }
        }
        Ok(all)
    }

    fn type_params(&mut self) -> Vec<Ident> {
        let mut params = Vec::new();
        while let Tok::Name(n) = &self.peek().tok {
            if !is_lower_start(n) {
                break;
            }
            params.push(Ident { name: n.clone(), pos: self.advance().pos });
        }
        params
    }

    #[inline(never)]
    fn project(&mut self) -> Parsed<Item> {
        let pos = self.advance().pos;
        self.expect("{", "`{` after `project`")?;
        Ok(Item::Project(self.lines(Self::project_entry)?, pos))
    }

    fn project_entry(&mut self) -> Parsed<ProjectEntry> {
        let t = self.peek();
        let (Tok::Name(key), Tok::Sym(":")) = (&t.tok, &self.peek_at(1).tok) else {
            return self.expected("`key: value` in `project { }`");
        };
        let key = Ident { name: key.clone(), pos: t.pos };
        self.advance();
        self.advance();
        let invalid = |pos| fail("E0287", pos, "invalid value in `project { }`");
        let v = self.advance();
        let mut entry = ProjectEntry { key, value: Ident { name: "".into(), pos: v.pos }, list: None };
        match v.tok {
            Tok::Sym("[") => {
                let mut list = Vec::new();
                loop {
                    let x = self.advance();
                    match &x.tok {
                        Tok::Str(s) => list.push(Ident { name: s.clone(), pos: x.pos }),
                        Tok::Sym("]") => break,
                        _ => return invalid(x.pos),
                    }
                }
                entry.list = Some(list);
            }
            Tok::Name(_) | Tok::Num(_) | Tok::Float(_) => {
                entry.value.name = self.sources.get(v.pos.source).slice(v.pos.offset, v.end).into();
            }
            _ => return invalid(v.pos),
        }
        Ok(entry)
    }

    #[inline(never)]
    fn effect_def(&mut self) -> Parsed<EffectDef> {
        self.advance();
        let is_name = |n: &str| is_upper_name(n) && !n.contains('.');
        let name = self.ident(is_name, "E0379", "an effect name starts with an uppercase letter and has no `.`")?;
        let params = self.type_params();
        self.expect("{", "`{` after the effect name")?;
        let ops = self.lines(|p| {
            let t = p.peek();
            match (&t.tok, &p.peek_at(1).tok) {
                (Tok::Name(op), Tok::Sym(":")) if is_lower_start(op) && !op.contains('.') => {
                    p.advance();
                    p.advance();
                    Ok((Ident { name: op.clone(), pos: t.pos }, p.ty()?))
                }
                _ => p.expected("an operation `name: type` in `effect { }`"),
            }
        })?;
        Ok(EffectDef { name, params, ops })
    }

    #[inline(never)]
    fn type_def(&mut self) -> Parsed<TypeDef> {
        self.advance();
        let is_name = |n: &str| is_upper_name(n) && !n.contains('.');
        let name = self.ident(is_name, "E0288", "a type name starts with an uppercase letter")?;
        let params = self.type_params();
        self.expect(":", "`:` after the type name")?;
        let mut ctors = vec![self.ctor(&name.name)?];
        while self.sees("|") {
            ctors.push(self.ctor(&name.name)?);
        }
        let mut def = TypeDef { name, params, ctors, derive: Vec::new(), deprecated: None };
        loop {
            if self.sees_keyword("derive") {
                let pos = self.advance().pos;
                let before = def.derive.len();
                while let Tok::Name(n) = &self.peek().tok {
                    def.derive.push(Ident { name: n.clone(), pos: self.advance().pos });
                }
                if def.derive.len() == before {
                    return fail("E0292", pos, "write the names to derive after `derive`");
                }
            } else if self.sees_keyword("deprecated") {
                if def.deprecated.is_some() {
                    return self.deprecated_twice();
                }
                def.deprecated = self.deprecation()?;
            } else {
                return Ok(def);
            }
        }
    }

    /// `| Name field...` of the type `ty`.
    fn ctor(&mut self, ty: &str) -> Parsed<Ctor> {
        if !self.sees("|") {
            let t = self.peek();
            return fail("E0298", t.pos, format!("write `|` before every constructor of a type, also the first one (`type {ty}: | {} ...`)", t.tok.text()));
        }
        self.advance();
        let is_name = |n: &str| is_upper_name(n) && !n.contains('.');
        let name = self.ident(is_name, "E0291", "a constructor name starts with an uppercase letter")?;
        let mut fields = Vec::new();
        loop {
            if self.sees("(") {
                let t = self.peek_at(1);
                if let Tok::Name(f) = &t.tok {
                    if is_lower_start(f) && !matches!(self.peek_at(2).tok, Tok::Sym(")" | "->")) {
                        self.advance();
                        self.advance();
                        fields.push(self.named_field(Ident { name: f.clone(), pos: t.pos })?);
                        continue;
                    }
                }
            }
            let strict = self.sees("!");
            if strict {
                let pos = self.advance().pos;
                if !self.sees_type_atom() {
                    return fail("E0391", pos, "write a type after `!` (`!Num`, `!(List Num)`)");
                }
            } else if !self.sees_type_atom() {
                return Ok(Ctor { name, fields });
            }
            fields.push(Field { name: None, ty: self.type_atom()?, strict });
        }
    }

    /// The type after `(name`, up to the `)`.
    fn named_field(&mut self, name: Ident) -> Parsed<Field> {
        let strict = self.sees("!");
        if strict {
            self.advance();
        }
        let ty = if strict { self.type_atom()? } else { self.ty()? };
        if strict && !self.sees(")") {
            return fail("E0392", self.peek().pos, format!("after `!` comes one type; wrap an applied type in parentheses: `({} !(List Num))`", name.name));
        }
        self.expect(")", "`)`")?;
        Ok(Field { name: Some(name), ty, strict })
    }
}

fn literal(tok: &Tok) -> Option<Literal> {
    match tok {
        Tok::Num(q) => Some(Literal::Num(q.exact_text().into())),
        Tok::Float(x) => Some(Literal::Float(x.to_bits())),
        Tok::Str(s) => Some(Literal::Text(s.clone())),
        _ => None,
    }
}

#[inline(never)]
fn version_form<T>(name: &str, pos: Pos) -> Parsed<T> {
    fail("E0115", pos, format!("`{name}`: the version form can only be the value of `spec` in `project {{ }}`"))
}
