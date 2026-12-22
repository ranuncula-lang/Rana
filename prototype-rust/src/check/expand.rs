//! The expansion of the forms that need the constructors of types: `case`, destructuring, `#record(` and `#copy(`,
//! and the marks where a value may have to become a `(has name...)` value. No types of values are needed.
//!
//! A `case` becomes applications of the value to one arm for each constructor of its type. The checks for missing and
//! unreachable arms are not ported yet.

use super::core::Literal;
use super::names::*;
use super::state::*;
use super::tree::*;
use super::types::Name;

impl CtorRef {
    fn ctor(&self) -> &Ctor {
        &self.sum.ctors[self.index]
    }

    /// All constructors of its type.
    fn all(&self) -> impl Iterator<Item = CtorRef> + '_ {
        (0..self.sum.ctors.len()).map(|index| CtorRef { sum: self.sum.clone(), index })
    }

    /// A name of the prelude or of the program, as expansion writes it.
    fn inserted(&self, name: &str) -> Name {
        format!("{}{name}", if self.sum.path.is_none() { PRELUDE } else { ROOT }).into()
    }

    fn reference(&self, pos: Pos) -> ExprRef {
        Expr::var(self.inserted(&self.ctor().name), pos)
    }

    /// Its type, with `_` for each parameter.
    fn type_reference(&self, pos: Pos) -> ExprRef {
        let name = Expr::var(self.inserted(&self.sum.name), pos);
        match self.sum.params {
            0 => name,
            n => Expr::app(name, (0..n).map(|_| Expr::var("_", pos)).collect(), pos),
        }
    }
}

/// A pattern whose constructors are resolved.
#[derive(Clone)]
enum Pat {
    Wild,
    Var(Name, Pos),
    Lit(ExprRef),
    Ctor(CtorRef, Vec<Pat>),
    /// a list pattern with items after the rest: matches the list split `count` items before its end
    Back { count: usize, info: Name, pos: Pos, split: Box<Pat> },
}

impl Pat {
    fn is_wild(&self) -> bool {
        matches!(self, Pat::Wild | Pat::Var(..))
    }

    fn vars(&self) -> Vec<(Name, Pos)> {
        match self {
            Pat::Var(n, pos) => vec![(n.clone(), *pos)],
            Pat::Ctor(_, ps) => ps.iter().flat_map(Pat::vars).collect(),
            Pat::Back { split, .. } => split.vars(),
            Pat::Wild | Pat::Lit(_) => Vec::new(),
        }
    }

    /// The pattern with only the variable `name` left.
    fn only(&self, name: &str) -> Pat {
        match self {
            Pat::Var(n, _) if **n != *name => Pat::Wild,
            Pat::Ctor(c, ps) => Pat::Ctor(c.clone(), ps.iter().map(|p| p.only(name)).collect()),
            other => other.clone(),
        }
    }
}

/// An arm of a `case` with its alternatives resolved.
struct ResolvedArm<'a> {
    patterns: Vec<Pat>,
    arm: &'a Arm,
}

impl ResolvedArm<'_> {
    /// One pattern of at most one constructor, without a guard.
    fn simple(&self) -> Option<&Pat> {
        match &self.patterns[..] {
            [p] if self.arm.guard.is_none() => match p {
                Pat::Ctor(_, ps) => ps.iter().all(Pat::is_wild).then_some(p),
                _ => p.is_wild().then_some(p),
            },
            _ => None,
        }
    }
}

/// The patterns with items after the rest in one `case`: they share what is known about the end of the list.
struct BackPatterns {
    info: Name,
    max: usize,
}

type Locals = Vec<Name>;

impl Checker {
    fn new_name(&mut self, base: &str) -> Name {
        self.expansions += 1;
        format!("#{base}{}", self.expansions).into()
    }

    /// Reads the constructors of the types.
    pub fn list_ctors(&mut self) {
        self.ctors.clear();
        for sum in &self.sums {
            for (index, c) in sum.ctors.iter().enumerate() {
                self.ctors.insert(c.name.clone(), CtorRef { sum: sum.clone(), index });
            }
        }
    }

    /// The constructor that a name refers to, if it is one.
    fn ctor_named(&self, locals: &Locals, name: &Name, pos: Pos) -> Checked<Option<CtorRef>> {
        if locals.contains(name) {
            return Ok(None);
        }
        if let Some(n) = after(PRELUDE, name) {
            return Ok(self.ctors.get(n).cloned());
        }
        let Some(space) = self.space else { return Ok(self.ctors.get(name).cloned()) };
        let found = self.lookup_at(|s, n| s.declared.contains(n).then_some(()), space, name, pos)?;
        Ok(match found {
            Some(f) => {
                let full = full_name(&self.spaces[f.space].path, last_part(name));
                self.ctors.get(&full).filter(|c| c.sum.path.is_some()).cloned()
            }
            None if after(ROOT, name).is_some() || self.hidden_prelude(name) => None,
            None => self.ctors.get(name).filter(|c| c.sum.path.is_none()).cloned(),
        })
    }

    fn prelude_ctor(&self, name: &str) -> CtorRef {
        self.ctors[name].clone()
    }

    // ---- expressions ----

    /// Expands the right side of a definition.
    pub fn expand_definition(&mut self, e: &ExprRef) -> Checked<ExprRef> {
        self.expand(&mut Vec::new(), e)
    }

    /// `locals`: the names bound around `e`, which hide constructors.
    fn expand(&mut self, locals: &mut Locals, e: &ExprRef) -> Checked<ExprRef> {
        let pos = e.pos;
        let kind = match &e.kind {
            ExprKind::Var(_) | ExprKind::Lit(_) => return Ok(e.clone()),
            ExprKind::App(f, args) => {
                // `(\(x T). x) value`, made from an annotation in a `do`
                let annotated = match &f.kind {
                    ExprKind::Lambda(types, body) if types.len() == 1 && args.len() == 1 => {
                        body.as_var().is_some_and(|n| &**n == "%1") && names_has_type(&types[0])
                    }
                    _ => false,
                };
                let args = if annotated { vec![self.mark_coercions(&args[0])] } else { args.clone() };
                ExprKind::App(self.expand(locals, f)?, self.expand_all(locals, &args)?)
            }
            ExprKind::Lambda(types, body) => ExprKind::Lambda(types.clone(), self.expand(locals, body)?),
            ExprKind::CaseLambda(n, body) => ExprKind::CaseLambda(*n, self.expand(locals, body)?),
            ExprKind::Bind(n, value, body) => self.with_locals(locals, [n.clone()], |c, locals| {
                Ok(ExprKind::Bind(n.clone(), c.expand(locals, value)?, c.expand(locals, body)?))
            })?,
            ExprKind::Block(defs, body) => {
                let names = defs.iter().map(|d| d.name.clone());
                self.with_locals(locals, names, |c, locals| {
                    let mut expanded = Vec::new();
                    for d in defs {
                        let marked = d.annotation.as_ref().is_some_and(names_has_type);
                        let value = if marked { c.mark_coercions(&d.value) } else { d.value.clone() };
                        expanded.push(LocalDef { value: c.expand(locals, &value)?, ..d.clone() });
                    }
                    Ok(ExprKind::Block(expanded, c.expand(locals, body)?))
                })?
            }
            ExprKind::At(x, ty) => ExprKind::At(self.expand(locals, x)?, ty.clone()),
            ExprKind::Handle(computation, arms) => {
                let computation = self.expand(locals, computation)?;
                let mut expanded = Vec::new();
                for a in arms {
                    expanded.push(HandleArm { function: self.expand(locals, &a.function)?, ..a.clone() });
                }
                ExprKind::Handle(computation, expanded)
            }
            ExprKind::Case(value, arms) => {
                let value = self.expand(locals, value)?;
                return self.expand_case(locals, value, arms, pos);
            }
            ExprKind::Destructure(pattern, value, body) => {
                let value = self.expand(locals, value)?;
                return self.expand_destructuring(locals, pattern, value, body, pos);
            }
            ExprKind::Sugar(kind, items) if &**kind == "record" => return self.expand_record(locals, items, pos),
            ExprKind::Sugar(_, items) => return self.expand_copy(locals, items, pos),
        };
        Ok(Expr::new(kind, pos))
    }

    fn expand_all(&mut self, locals: &mut Locals, es: &[ExprRef]) -> Checked<Vec<ExprRef>> {
        es.iter().map(|e| self.expand(locals, e)).collect()
    }

    fn with_locals<T>(
        &mut self,
        locals: &mut Locals,
        names: impl IntoIterator<Item = Name>,
        f: impl FnOnce(&mut Self, &mut Locals) -> Checked<T>,
    ) -> Checked<T> {
        let outside = locals.len();
        locals.extend(names);
        let answer = f(self, locals);
        locals.truncate(outside);
        answer
    }

    // ---- patterns ----

    fn resolve(&self, locals: &Locals, p: &Pattern, back: &mut BackPatterns) -> Checked<Pat> {
        Ok(match &p.kind {
            PatternKind::Wild => Pat::Wild,
            PatternKind::Var(n) => Pat::Var(n.clone(), p.pos),
            PatternKind::Lit(e) => Pat::Lit(e.clone()),
            PatternKind::Ctor(name, args) => self.resolve_ctor(locals, name, args, p.pos, back)?,
            PatternKind::List { front, rest, back: last } if last.is_empty() => {
                self.resolve_list(locals, front, rest.as_ref(), back)?
            }
            PatternKind::List { front, rest, back: last } => {
                back.max = back.max.max(last.len());
                let any = ("_".into(), p.pos);
                let front = self.resolve_list(locals, front, Some(rest.as_ref().unwrap_or(&any)), back)?;
                let end = self.resolve_list(locals, last, None, back)?;
                let pair = Pat::Ctor(self.prelude_ctor("Pair"), vec![front, end]);
                let split = Pat::Ctor(self.prelude_ctor("Some"), vec![pair]);
                Pat::Back { count: last.len(), info: back.info.clone(), pos: p.pos, split: split.into() }
            }
        })
    }

    /// `[a b ..rest]` as `Cons a (Cons b rest)`.
    fn resolve_list(
        &self,
        locals: &Locals,
        items: &[Pattern],
        rest: Option<&(Name, Pos)>,
        back: &mut BackPatterns,
    ) -> Checked<Pat> {
        let mut list = match rest {
            None => Pat::Ctor(self.prelude_ctor("Nil"), Vec::new()),
            Some((n, _)) if &**n == "_" => Pat::Wild,
            Some((n, pos)) => Pat::Var(n.clone(), *pos),
        };
        for item in items.iter().rev() {
            list = Pat::Ctor(self.prelude_ctor("Cons"), vec![self.resolve(locals, item, back)?, list]);
        }
        Ok(list)
    }

    fn resolve_ctor(
        &self,
        locals: &Locals,
        name: &Name,
        args: &[PatternArg],
        pos: Pos,
        back: &mut BackPatterns,
    ) -> Checked<Pat> {
        let Some(c) = self.ctor_named(locals, name, pos)? else { return fail("E0491", pos) };
        let is_field = |a: &PatternArg| matches!(a, PatternArg::Field(..));
        let is_named = args.iter().any(|a| matches!(a, PatternArg::Field(_, _, Some(_))));
        let field = |f: &Name, at: Pos, p: &Option<Pattern>, back: &mut BackPatterns| match p {
            None => Ok(Pat::Var(f.clone(), at)),
            Some(p) => self.resolve(locals, p, back),
        };
        match &c.ctor().fields {
            Some(names) if !args.is_empty() && args.iter().all(is_field) => {
                let mut given: Vec<Option<Pat>> = vec![None; names.len()];
                for a in args {
                    let PatternArg::Field(f, at, p) = a else { continue };
                    let Some(i) = names.iter().position(|n| n == f) else { return fail("E0487", *at) };
                    if given[i].is_some() {
                        return fail("E0489", *at);
                    }
                    given[i] = Some(field(f, *at, p, back)?);
                }
                let args = given.into_iter().map(|p| p.unwrap_or(Pat::Wild)).collect();
                Ok(Pat::Ctor(c, args))
            }
            Some(_) if args.iter().any(is_field) => fail("E0488", pos),
            _ if is_named => fail("E0503", pos),
            _ if args.len() != c.ctor().arity => fail("E0481", pos),
            _ => {
                let mut resolved = Vec::new();
                for a in args {
                    resolved.push(match a {
                        PatternArg::Positional(p) => self.resolve(locals, p, back)?,
                        PatternArg::Field(f, at, p) => field(f, *at, p, back)?,
                    });
                }
                Ok(Pat::Ctor(c, resolved))
            }
        }
    }

    // ---- matching ----

    /// Matches the value named `value` with a pattern: `success`, or the value named `failure`.
    fn match_code(&mut self, value: &Name, pattern: &Pat, success: ExprRef, failure: &Name, pos: Pos) -> ExprRef {
        let var = |n: &Name| Expr::var(n.clone(), pos);
        match pattern {
            Pat::Wild => success,
            Pat::Var(n, at) => Expr::bind(n.clone(), Expr::var(value.clone(), *at), success, *at),
            Pat::Lit(l) => {
                let is_equal = self.new_name("q");
                let test = Expr::app(Expr::var("#prelude.=", pos), vec![var(value), l.clone()], pos);
                let choice = Expr::app(var(&is_equal), vec![success, var(failure)], pos);
                Expr::bind(is_equal, test, choice, pos)
            }
            Pat::Back { count, info, pos: at, split } => {
                let name = self.new_name("w");
                let args = vec![number(*count, *at), Expr::var(info.clone(), *at), Expr::var(value.clone(), *at)];
                let view = Expr::app(Expr::var("#prelude.#List.back-split", *at), args, *at);
                let matched = self.match_code(&name, split, success, failure, pos);
                Expr::bind(name, view, matched, pos)
            }
            Pat::Ctor(c, fields) => {
                let mut arms = Vec::new();
                for other in c.all() {
                    let arity = other.ctor().arity;
                    let arm = if other.index == c.index {
                        self.match_fields(fields, success.clone(), failure, pos)
                    } else {
                        var(failure)
                    };
                    arms.push(case_lambda(arity, arm, pos));
                }
                Expr::app(var(value), arms, pos)
            }
        }
    }

    /// The body of an arm: names the fields `#s1 #s2 ...` and matches them.
    fn match_fields(&mut self, fields: &[Pat], success: ExprRef, failure: &Name, pos: Pos) -> ExprRef {
        let names: Vec<_> = fields.iter().map(|_| self.new_name("m")).collect();
        let mut body = success;
        for (name, field) in names.iter().zip(fields).rev() {
            body = self.match_code(name, field, body, failure, pos);
        }
        for (i, (name, field)) in names.into_iter().zip(fields).enumerate().rev() {
            let value = Expr::var(format!("#s{}", i + 1), pos);
            body = match field {
                Pat::Ctor(c, _) => annotated(name, c.type_reference(pos), value, body, pos),
                _ => Expr::bind(name, value, body, pos),
            };
        }
        body
    }

    // ---- case ----

    fn expand_case(&mut self, locals: &mut Locals, value: ExprRef, arms: &[Arm], pos: Pos) -> Checked<ExprRef> {
        let mut back = BackPatterns { info: self.new_name("bi"), max: 0 };
        let mut resolved = Vec::new();
        for arm in arms {
            let mut patterns = Vec::new();
            for p in &arm.patterns {
                let p = self.resolve(locals, p, &mut back)?;
                check_vars_once(&p)?;
                patterns.push(p);
            }
            if patterns.iter().any(|p| sorted_vars(p) != sorted_vars(&patterns[0])) {
                return fail("E0502", arm.pos);
            }
            resolved.push(ResolvedArm { patterns, arm });
        }
        let x = self.new_name("c");
        let first = resolved.iter().flat_map(|a| &a.patterns).find_map(|p| self.first_ctor(p));
        let direct = match &first {
            Some(c) if back.max == 0 => self.direct_arms(locals, &x, c, &resolved, pos)?,
            _ => None,
        };
        let body = match direct {
            Some(body) => body,
            None => self.arms_in_order(locals, &x, &resolved, &back, pos)?,
        };
        Ok(bind_value(x, value, first, body, pos))
    }

    /// The constructor that gives the type of the values that a pattern matches.
    fn first_ctor(&self, p: &Pat) -> Option<CtorRef> {
        match p {
            Pat::Ctor(c, _) => Some(c.clone()),
            Pat::Back { .. } => Some(self.prelude_ctor("Cons")),
            _ => None,
        }
    }

    /// The code when each constructor chooses an arm at once: the value applied to the bodies.
    fn direct_arms(
        &mut self,
        locals: &mut Locals,
        x: &Name,
        ctor: &CtorRef,
        arms: &[ResolvedArm],
        pos: Pos,
    ) -> Checked<Option<ExprRef>> {
        let Some(patterns) = arms.iter().map(ResolvedArm::simple).collect::<Option<Vec<_>>>() else { return Ok(None) };
        let chosen = ctor.all().map(|c| {
            patterns.iter().position(|p| match p {
                Pat::Ctor(d, _) => d.index == c.index,
                _ => true,
            })
        });
        let Some(chosen) = chosen.collect::<Option<Vec<_>>>() else { return Ok(None) };
        if (0..arms.len()).any(|i| !chosen.contains(&i)) {
            return Ok(None);
        }
        // the bodies of arms without a constructor, which several constructors can share
        let mut shared: Vec<(usize, Name, ExprRef)> = Vec::new();
        let mut codes = Vec::new();
        for (c, i) in ctor.all().zip(chosen) {
            let arm = arms[i].arm;
            let vars: Vec<_> = patterns[i].vars().into_iter().map(|(n, _)| n).collect();
            let known = shared.iter().find(|(j, _, _)| *j == i).map(|(_, n, _)| n.clone());
            let code = match (patterns[i], known) {
                (_, Some(name)) => Expr::var(name, arm.pos),
                (Pat::Ctor(_, fields), None) => {
                    let mut body = self.with_locals(locals, vars, |c, locals| c.expand(locals, &arm.body))?;
                    for (k, field) in fields.iter().enumerate().rev() {
                        if let Pat::Var(n, at) = field {
                            body = Expr::bind(n.clone(), Expr::var(format!("#s{}", k + 1), *at), body, *at);
                        }
                    }
                    body
                }
                (p, None) => {
                    let name = self.new_name("f");
                    let mut body = self.with_locals(locals, vars, |c, locals| c.expand(locals, &arm.body))?;
                    if let Pat::Var(n, at) = p {
                        body = Expr::bind(n.clone(), Expr::var(x.clone(), *at), body, *at);
                    }
                    shared.push((i, name.clone(), body));
                    Expr::var(name, arm.pos)
                }
            };
            codes.push(case_lambda(c.ctor().arity, code, arm.pos));
        }
        let applied = Expr::app(Expr::var(x.clone(), pos), codes, pos);
        Ok(Some(shared.into_iter().fold(applied, |body, (_, name, value)| Expr::bind(name, value, body, pos))))
    }

    /// The code that tries the arms in order. Each arm has a name for what follows if it does not match.
    fn arms_in_order(
        &mut self,
        locals: &mut Locals,
        x: &Name,
        arms: &[ResolvedArm],
        back: &BackPatterns,
        pos: Pos,
    ) -> Checked<ExprRef> {
        let failures: Vec<_> = arms.iter().map(|_| self.new_name("f")).collect();
        let mut code: Option<ExprRef> = None;
        for (arm, failure) in arms.iter().zip(&failures).rev() {
            let this = self.arm_code(locals, x, arm, failure)?;
            code = Some(match code {
                None => this,
                Some(rest) => Expr::bind(failure.clone(), rest, this, arm.arm.pos),
            });
        }
        let last = failures.last().expect("a case has an arm").clone();
        // no value reaches the end: its name refers to itself
        let end = Expr::var(last.clone(), pos);
        let code = Expr::bind(last, end, code.expect("a case has an arm"), pos);
        if back.max == 0 {
            return Ok(code);
        }
        let args = vec![number(back.max, pos), Expr::var(x.clone(), pos)];
        let info = Expr::app(Expr::var("#prelude.#List.back-info", pos), args, pos);
        Ok(Expr::bind(back.info.clone(), info, code, pos))
    }

    fn arm_code(&mut self, locals: &mut Locals, x: &Name, arm: &ResolvedArm, failure: &Name) -> Checked<ExprRef> {
        let pos = arm.arm.pos;
        let vars = sorted_vars(&arm.patterns[0]);
        let body = self.with_locals(locals, vars.clone(), |c, locals| c.expand(locals, &arm.arm.body))?;
        if let [pattern] = &arm.patterns[..] {
            let body = self.guarded(locals, arm.arm, &vars, body, failure)?;
            return Ok(self.match_code(x, pattern, body, failure, pos));
        }
        // the alternatives share the body, a function of the variables
        let name = self.new_name("a");
        let mut function = body;
        let mut call = Expr::var(name.clone(), pos);
        if !vars.is_empty() {
            for (k, v) in vars.iter().enumerate().rev() {
                function = Expr::bind(v.clone(), Expr::var(format!("%{}", k + 1), pos), function, pos);
            }
            let types = vars.iter().map(|_| Expr::var("_", pos)).collect();
            function = Expr::new(ExprKind::Lambda(types, function), pos);
            call = Expr::app(call, vars.iter().map(|v| Expr::var(v.clone(), pos)).collect(), pos);
        }
        let mut code: Option<ExprRef> = None;
        for pattern in arm.patterns.iter().rev() {
            // the last alternative fails as the arm does, the others go on with the next one. A guard that does not
            // hold ends the arm, as in the Scala version
            let next = if code.is_some() { self.new_name("f") } else { failure.clone() };
            let call = self.guarded(locals, arm.arm, &vars, call.clone(), failure)?;
            let this = self.match_code(x, pattern, call, &next, pos);
            code = Some(match code {
                None => this,
                Some(rest) => Expr::bind(next, rest, this, pos),
            });
        }
        Ok(Expr::bind(name, function, code.expect("an arm has a pattern"), pos))
    }

    /// `body` if the guard of the arm holds.
    fn guarded(
        &mut self,
        locals: &mut Locals,
        arm: &Arm,
        vars: &[Name],
        body: ExprRef,
        failure: &Name,
    ) -> Checked<ExprRef> {
        let Some(guard) = &arm.guard else { return Ok(body) };
        let name = self.new_name("g");
        let guard = self.with_locals(locals, vars.iter().cloned(), |c, locals| c.expand(locals, guard))?;
        let args = vec![body, Expr::var(failure.clone(), arm.pos)];
        let choice = Expr::app(Expr::var(name.clone(), arm.pos), args, arm.pos);
        Ok(annotated(name, Expr::var("#prelude.Bool", arm.pos), guard, choice, arm.pos))
    }

    // ---- destructuring ----

    /// Each variable of the pattern gets its own match, so that the value is taken apart only when it is used.
    fn expand_destructuring(
        &mut self,
        locals: &mut Locals,
        pattern: &Pattern,
        value: ExprRef,
        body: &ExprRef,
        pos: Pos,
    ) -> Checked<ExprRef> {
        let mut back = BackPatterns { info: "".into(), max: 0 };
        let pattern = self.resolve(locals, pattern, &mut back)?;
        check_vars_once(&pattern)?;
        check_always_matches(&pattern, pos)?;
        let x = self.new_name("c");
        let vars = pattern.vars();
        let names = vars.iter().map(|(n, _)| n.clone());
        let mut code = self.with_locals(locals, names, |c, locals| c.expand(locals, body))?;
        for (n, at) in vars.into_iter().rev() {
            let (failure, part) = (self.new_name("f"), self.new_name("v"));
            let matched = self.match_code(&x, &pattern.only(&n), Expr::var(n.clone(), at), &failure, at);
            let extract = Expr::bind(failure.clone(), Expr::var(failure, at), matched, at);
            let bound = Expr::bind(n, Expr::var(part.clone(), at), code, at);
            code = Expr::bind(part, extract, bound, at);
        }
        let first = self.first_ctor(&pattern);
        Ok(bind_value(x, value, first, code, pos))
    }

    // ---- #record( and #copy( ----

    /// The constructor at the start of the form.
    fn form_ctor(&self, locals: &Locals, item: Option<&(ExprRef, bool)>, pos: Pos) -> Checked<CtorRef> {
        let Some((e, _)) = item else { return fail("E0516", pos) };
        let Some(name) = e.as_var() else { return fail("E0514", e.pos) };
        match self.ctor_named(locals, name, e.pos)? {
            None => fail("E0513", e.pos),
            Some(c) if c.ctor().fields.is_none() => fail("E0512", e.pos),
            Some(c) => Ok(c),
        }
    }

    /// The items `(field value)`, in the order of the fields of the constructor.
    fn form_fields(
        &mut self,
        locals: &mut Locals,
        ctor: &CtorRef,
        items: &[(ExprRef, bool)],
    ) -> Checked<Vec<Option<(Pos, ExprRef)>>> {
        let names = ctor.ctor().fields.as_deref().unwrap_or_default();
        let mut given = vec![None; names.len()];
        for (item, is_field) in items {
            let (f, value) = match &item.kind {
                ExprKind::App(f, args) if *is_field && args.len() == 1 => (f, &args[0]),
                _ => return fail("E0511", item.pos),
            };
            let value = self.expand(locals, value)?;
            let Some(i) = names.iter().position(|n| Some(n) == f.as_var()) else { return fail("E0487", f.pos) };
            if given[i].is_some() {
                return fail("E0515", f.pos);
            }
            given[i] = Some((f.pos, value));
        }
        Ok(given)
    }

    fn expand_record(&mut self, locals: &mut Locals, items: &[(ExprRef, bool)], pos: Pos) -> Checked<ExprRef> {
        let c = self.form_ctor(locals, items.first(), pos)?;
        let fields = self.form_fields(locals, &c, &items[1..])?;
        let args = fields.into_iter().map(|f| f.map(|(_, value)| value)).collect::<Option<Vec<_>>>();
        let Some(args) = args else { return fail("E0517", pos) };
        let make = c.reference(items[0].0.pos);
        Ok(if args.is_empty() { make } else { Expr::app(make, args, pos) })
    }

    fn expand_copy(&mut self, locals: &mut Locals, items: &[(ExprRef, bool)], pos: Pos) -> Checked<ExprRef> {
        let [first, (value, _), rest @ ..] = items else { return fail("E0519", pos) };
        let c = self.form_ctor(locals, Some(first), pos)?;
        let fields = self.form_fields(locals, &c, rest)?;
        let names = c.ctor().fields.clone().unwrap_or_default();
        for (name, field) in names.iter().zip(&fields) {
            if let Some((at, _)) = field {
                if self.uncommon_fields.contains(&*format!("{}.{name}", c.sum.name)) {
                    return fail("E0518", *at);
                }
            }
        }
        let value = self.expand(locals, value)?;
        let x = self.new_name("c");
        let mut arms = Vec::new();
        for a in c.all() {
            let mut args = Vec::new();
            for (i, name) in a.ctor().fields.iter().flatten().enumerate() {
                let changed = names.iter().position(|n| n == name).and_then(|j| fields[j].clone());
                args.push(match changed {
                    Some((_, value)) => value,
                    None => Expr::var(format!("#s{}", i + 1), pos),
                });
            }
            let make = a.reference(pos);
            let made = if a.ctor().arity == 0 { make } else { Expr::app(make, args, pos) };
            arms.push(case_lambda(a.ctor().arity, made, pos));
        }
        let body = Expr::app(Expr::var(x.clone(), pos), arms, pos);
        Ok(bind_value(x, value, Some(c), body, pos))
    }

    // ---- (has name...) ----

    /// Marks the places in an expression whose values meet the annotation of the expression, if the annotation has a
    /// type `(has ...)` inside: the values there are converted (see `late.rs`).
    pub fn mark_coercions(&self, e: &ExprRef) -> ExprRef {
        let pos = e.pos;
        let kind = match &e.kind {
            ExprKind::Lambda(types, body) => ExprKind::Lambda(types.clone(), self.mark_coercions(body)),
            ExprKind::CaseLambda(n, body) => ExprKind::CaseLambda(*n, self.mark_coercions(body)),
            ExprKind::Bind(n, value, body) => ExprKind::Bind(n.clone(), value.clone(), self.mark_coercions(body)),
            ExprKind::Block(defs, body) => ExprKind::Block(defs.clone(), self.mark_coercions(body)),
            ExprKind::Destructure(p, value, body) => {
                ExprKind::Destructure(p.clone(), value.clone(), self.mark_coercions(body))
            }
            ExprKind::Case(value, arms) => {
                let arms = arms.iter().map(|a| Arm { body: self.mark_coercions(&a.body), ..a.clone() }).collect();
                ExprKind::Case(value.clone(), arms)
            }
            ExprKind::App(f, args) => {
                if let Some([k, m]) = e.args_of("#prelude.then").filter(|args| args[0].is_lambda()) {
                    ExprKind::App(f.clone(), vec![self.mark_coercions(k), mark(m)])
                } else if is_list_literal(e) {
                    return self.mark_items(e);
                } else if e.args_of("#prelude.Map.of").is_some_and(|args| args.len() == 1) {
                    ExprKind::App(f.clone(), vec![self.mark_items(&args[0])])
                } else {
                    return mark(e);
                }
            }
            ExprKind::Var(n) if &**n == "#prelude.Nil" => return e.clone(),
            _ => return mark(e),
        };
        Expr::new(kind, pos)
    }

    /// Marks the items of a list literal: a chain of `Cons`, or the concatenation of a list of them.
    fn mark_items(&self, e: &ExprRef) -> ExprRef {
        let ExprKind::App(f, args) = &e.kind else { return e.clone() };
        let args = if let Some([x, rest]) = e.args_of("#prelude.Cons") {
            let x = self.mark_coercions(x);
            let x = if x.args_of("#coerce").is_some() { x } else { mark(&x) };
            vec![x, self.mark_items(rest)]
        } else if let Some([chunks]) = e.args_of("#prelude.#List.concat") {
            vec![self.mark_chunks(chunks)]
        } else {
            args.clone()
        };
        Expr::app(f.clone(), args, e.pos)
    }

    fn mark_chunks(&self, e: &ExprRef) -> ExprRef {
        match (&e.kind, e.args_of("#prelude.Cons")) {
            (ExprKind::App(f, _), Some([x, rest])) => {
                Expr::app(f.clone(), vec![self.mark_items(x), self.mark_chunks(rest)], e.pos)
            }
            _ => e.clone(),
        }
    }
}

fn mark(e: &ExprRef) -> ExprRef {
    Expr::app(Expr::var("#coerce", e.pos), vec![e.clone()], e.pos)
}

/// In a list literal, the inserted `Cons` has the position of its item.
fn is_list_literal(e: &Expr) -> bool {
    let ExprKind::App(f, _) = &e.kind else { return false };
    match e.args_of("#prelude.Cons") {
        Some([x, _]) => f.pos.offset == x.pos.offset,
        _ => e.args_of("#prelude.#List.concat").is_some_and(|args| args.len() == 1),
    }
}

/// Whether a type expression has a `(has name...)` inside.
fn names_has_type(e: &ExprRef) -> bool {
    match &e.kind {
        ExprKind::App(f, args) => e.args_of("#has").is_some() || names_has_type(f) || args.iter().any(names_has_type),
        _ => false,
    }
}

fn number(n: usize, pos: Pos) -> ExprRef {
    Expr::new(ExprKind::Lit(Literal::Num(n.to_string().into())), pos)
}

fn case_lambda(arity: usize, body: ExprRef, pos: Pos) -> ExprRef {
    if arity == 0 {
        body
    } else {
        Expr::new(ExprKind::CaseLambda(arity, body), pos)
    }
}

/// `{ name: ty, name: value, body }`
fn annotated(name: Name, ty: ExprRef, value: ExprRef, body: ExprRef, pos: Pos) -> ExprRef {
    let def = LocalDef { name, pos, annotation: Some(ty), value };
    Expr::new(ExprKind::Block(vec![def], body), pos)
}

/// Names the value that is matched. A constructor of the patterns gives its type.
fn bind_value(x: Name, value: ExprRef, ctor: Option<CtorRef>, body: ExprRef, pos: Pos) -> ExprRef {
    match ctor {
        Some(c) => annotated(x, c.type_reference(pos), value, body, pos),
        None => Expr::bind(x, value, body, pos),
    }
}

fn sorted_vars(p: &Pat) -> Vec<Name> {
    let mut names: Vec<_> = p.vars().into_iter().map(|(n, _)| n).collect();
    names.sort();
    names
}

fn check_vars_once(p: &Pat) -> Checked<()> {
    let vars = p.vars();
    for (i, (n, pos)) in vars.iter().enumerate() {
        if vars[..i].iter().any(|(m, _)| m == n) {
            return fail("E0494", *pos);
        }
    }
    Ok(())
}

/// A destructuring cannot fail to match.
fn check_always_matches(p: &Pat, pos: Pos) -> Checked<()> {
    match p {
        Pat::Lit(l) => fail("E0500", l.pos),
        Pat::Back { .. } => fail("E0504", pos),
        Pat::Ctor(c, _) if c.sum.ctors.len() != 1 => fail("E0501", pos),
        Pat::Ctor(_, ps) => ps.iter().try_for_each(|p| check_always_matches(p, pos)),
        Pat::Wild | Pat::Var(..) => Ok(()),
    }
}
