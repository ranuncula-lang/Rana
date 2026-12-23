//! Inference of expressions. Each expression gives its type and its code in the core.

use super::annotate::with_types_after_at;
use super::core::*;
use super::depend::{check_cycle, groups, is_cycle, names_outside_handles};
use super::hints::{foreign_word, removed_name};
use super::late::{Coercion, DoBind, LateCoercion, DOES_NOT_FIT};
use super::names::*;
use super::state::*;
use super::tree::*;
use super::types::*;
use crate::diag::Error;
use crate::nest;
use crate::num::Q;

/// The type and the code of an expression.
pub type Typed = (TypeId, CoreRef);

/// An application whose head may have no known type yet: a function call, or a sum type value applied to its arms.
#[derive(Clone)]
pub struct PendingApp {
    head: TypeId,
    /// the arguments and their types
    args: Vec<(TypeId, ExprRef)>,
    /// how many of them are passed
    passed: usize,
    result: TypeId,
    level: Level,
    pos: Pos,
    /// whether the head has a name that programs cannot write (`%1`, `#c2`): only such a value can be taken apart
    can_match: bool,
    /// the name of the head, for the error of an argument too many
    name: Option<Name>,
    hole: HoleId,
    /// what goes in the hole if the head is a sum type value
    as_match: CoreRef,
}

/// Whether a name is an operator that is written before its arguments.
fn is_operator(name: &str) -> bool {
    !name.is_empty() && name != "|>" && name.chars().all(|c| "+-*/=<>!&|^%~".contains(c))
}

impl Checker {
    // The functions that call `infer` are not inlined into it: a browser has little space for calls (see `nest.rs`).

    pub fn infer(&mut self, e: &Expr) -> Checked<Typed> {
        let _level = nest::level()?;
        match &e.kind {
            ExprKind::Var(name) => self.infer_name(name, e.pos),
            ExprKind::Lit(l) => {
                let d = match l {
                    Literal::Num(_) => self.builtin.num,
                    Literal::Float(_) => self.builtin.float,
                    Literal::Text(_) => self.builtin.text,
                };
                Ok((self.types.con(d, &[]), Core::Lit(l.clone()).into()))
            }
            ExprKind::App(f, args) => {
                if let Some([x]) = e.args_of("#dobind") {
                    self.infer_do_bind(x)
                } else if let Some([x]) = e.args_of("#coerce-list") {
                    self.infer_list_coercion(x, e.pos)
                } else if let Some([x]) = e.args_of("#coerce") {
                    self.infer_coercion(x, e.pos)
                } else {
                    self.infer_application(f, args, e.pos)
                }
            }
            ExprKind::Lambda(types, body) => {
                let params = types.iter().map(|t| self.local_annotation(t)).collect::<Checked<Vec<_>>>()?;
                self.infer_lambda(&params, body, Frame::Lambda)
            }
            ExprKind::CaseLambda(n, body) => {
                let params: Vec<_> = (0..*n).map(|_| self.fresh()).collect();
                self.infer_lambda(&params, body, Frame::CaseLambda)
            }
            ExprKind::Bind(name, value, body) => self.infer_binding(name, value, body, e.pos),
            ExprKind::Block(defs, body) => self.infer_block(defs, body),
            ExprKind::At(x, ty) => self.infer_at(x, ty, e.pos),
            ExprKind::Handle(computation, arms) => self.infer_handle(computation, arms, e.pos),
            ExprKind::Sugar(..) | ExprKind::Case(..) | ExprKind::Destructure(..) => {
                unreachable!("sugar that is not expanded: {e:?}")
            }
        }
    }

    pub fn fresh(&mut self) -> TypeId {
        self.types.fresh(self.current.level)
    }

    // ---- names ----

    #[inline(never)]
    fn infer_name(&mut self, name: &Name, pos: Pos) -> Checked<Typed> {
        if name.starts_with("%0") {
            return fail("E0401", pos, format!("`{name}`: `%` must be followed by a decimal number without a leading 0"));
        }
        if let Some(operation) = after("#perform:", name) {
            return Ok(self.infer_operation(operation));
        }
        if &**name == "_" {
            return fail("E0441", pos, "`_` is a reserved symbol and cannot be used as a value");
        }
        if let Some(n) = after(PRELUDE, name) {
            return self.infer_entry(self.values.get(n).cloned(), n, pos, false);
        }
        if let Some(k) = after("#extern:", name) {
            return self.infer_extern(k.parse().expect("the number of an extern"), pos);
        }
        if let Some(k) = name.strip_prefix("#s").and_then(|k| k.parse::<usize>().ok()) {
            let params = self.innermost(|f| match f {
                Frame::CaseLambda(params) => Some(params),
                _ => None,
            });
            let (ty, id) = params.expect("a lambda of a case")[k - 1];
            return Ok((ty, Core::Local(id, pos).into()));
        }
        if let Some(k) = parameter_number(name) {
            let params = self.innermost(|f| match f {
                Frame::Lambda(params) => Some(params),
                _ => None,
            });
            let Some(params) = params else {
                return fail("E0443", pos, format!("`{name}` cannot be used outside a lambda"));
            };
            let Some((ty, id)) = params.get(k - 1) else {
                return fail("E0442", pos, format!("there is no argument for `{name}` (there are {} arguments)", params.len()));
            };
            return Ok((*ty, Core::Local(*id, pos).into()));
        }
        if self.is_local(name) {
            let binding = self.innermost(|f| match f {
                Frame::Bindings(bs) => bs.iter().find(|b| b.name == *name),
                _ => None,
            });
            let Binding { ty, id, pos: place, .. } = *binding.expect("a bound name");
            self.record_local_use(name, pos, place, ty);
            return Ok((ty, Core::Local(id, pos).into()));
        }
        let found = self.value_at(name, pos)?;
        self.infer_found(found, name, pos)
    }

    /// The first frame, from the inside out, for which `f` gives something.
    fn innermost<'a, T>(&'a self, f: impl Fn(&'a Frame) -> Option<T>) -> Option<T> {
        self.current.scope.iter().rev().find_map(f)
    }

    /// An operation of an effect, `arity:key`: its type comes from its annotation.
    fn infer_operation(&mut self, operation: &str) -> Typed {
        let (arity, key) = operation.split_once(':').expect("an operation");
        let arity = arity.parse().expect("a number of arguments");
        let params: Vec<_> = (0..arity).map(|_| self.fresh()).collect();
        let result = self.fresh();
        (self.types.functions(&params, result), Core::Perform(key.into(), arity).into())
    }

    /// `written`: the name is one that the program has, not one that expansion inserted.
    pub(super) fn infer_entry(&mut self, entry: Option<Entry>, name: &str, pos: Pos, written: bool) -> Checked<Typed> {
        match entry {
            Some(Entry::Def(def)) => {
                let instance = self.instantiate(self.current.level, &def.scheme);
                let ty = self.open_rows(instance.ty);
                let mut dictionaries = Vec::new();
                for (group, ty) in instance.needs {
                    let p = self.use_group(group, ty, pos);
                    dictionaries.push(self.hole_of(p));
                }
                Ok((ty, Core::apply(Core::Global(def.slot.clone(), pos), dictionaries, pos)))
            }
            Some(Entry::Group(g)) => {
                let ty = self.instantiate_type(self.groups[g].ty).ty;
                let p = self.use_group(g, ty, pos);
                Ok((ty, self.hole_of(p)))
            }
            Some(Entry::Own(own)) => {
                let ty = self.own[own].ty;
                let p = self.new_placeholder(None, ty, pos, 0);
                self.own[own].uses.push(p);
                Ok((ty, self.hole_of(p)))
            }
            Some(Entry::Tentative(t)) => {
                let group = self.tentative[t].group;
                let ty = self.instantiate_type(self.groups[group].ty).ty;
                let p = self.use_group(group, ty, pos);
                self.tentative[t].uses.push(p);
                Ok((ty, self.hole_of(p)))
            }
            Some(Entry::Annotated(scheme)) => {
                // the definition is checked later; this code is made again in the next round
                let ty = self.instantiate(self.current.level, &scheme).ty;
                Ok((self.open_rows(ty), Core::Lit(Literal::Num("0".into())).into()))
            }
            // the Scala version stops with an internal error here
            Some(Entry::Undecided) => Err(Error::internal(format!("`{name}` is not inferred yet"))),
            None => {
                let is_hidden = written && self.hidden_prelude(name);
                let ty = if is_hidden { None } else { self.builtin_type(name)? };
                match ty {
                    Some(ty) => Ok((self.open_rows(ty), Core::Prim(name.into(), pos).into())),
                    None => self.not_defined(name, pos, written),
                }
            }
        }
    }

    fn not_defined<T>(&self, name: &str, pos: Pos, written: bool) -> Checked<T> {
        let short = shown(name);
        if !written {
            return fail("E0447", pos, format!("the name `{short}` is not defined"));
        }
        if self.is_uncommon_field(from_root(name)) {
            return fail("E0446", pos, format!("there is no accessor `{name}` (it is not created because the field is not shared by all constructors; use `case`)"));
        }
        if let Some(instead) = removed_name(short) {
            return fail("E0562", pos, format!("`{short}` is not part of Ranuncula 0.16 ({instead})"));
        }
        if let Some(hint) = foreign_word(short) {
            return fail("E0546", pos, format!("the name `{short}` is not defined ({hint})"));
        }
        match self.similar_name(short) {
            Some(similar) => fail("E0553", pos, format!("the name `{short}` is not defined (did you mean `{similar}`?)")),
            None => fail("E0447", pos, format!("the name `{short}` is not defined")),
        }
    }

    /// Whether a name is that of a field which not all constructors have, so that it has no accessor.
    fn is_uncommon_field(&self, name: &str) -> bool {
        self.uncommon_fields.iter().any(|f| f.strip_suffix(name).is_some_and(|rest| rest.is_empty() || rest.ends_with('.')))
    }

    // ---- applications ----

    #[inline(never)]
    fn infer_application(&mut self, f: &ExprRef, args: &[ExprRef], pos: Pos) -> Checked<Typed> {
        self.warn_exponent(f, args);
        let (head, f_code) = self.infer(f)?;
        // an argument that meets a (has ...) type is converted to it
        let params = if self.has_types.is_empty() { Vec::new() } else { self.types.split_function(head).0 };
        let (mut types, mut codes) = (Vec::new(), Vec::new());
        for (i, arg) in args.iter().enumerate() {
            let converted = match params.get(i) {
                Some(p) if self.has_inside(*p) => self.mark_coercions(arg),
                _ => arg.clone(),
            };
            let (ty, code) = self.infer(&converted)?;
            types.push((ty, converted));
            codes.push(code);
        }
        let name = f.as_var();
        let can_match = name.is_some_and(|n| n.starts_with(['#', '%']) && shown(n) == &**n);
        let hole = self.new_hole();
        let result = self.fresh();
        let as_match = if can_match { Core::Match(f_code.clone(), codes.clone(), pos).into() } else { f_code.clone() };
        let call: CoreRef = Core::App(f_code, codes, pos).into();
        self.fill(hole, call.clone());
        let mut app = PendingApp {
            head,
            args: types,
            passed: 0,
            result,
            level: self.current.level,
            pos: f.pos,
            can_match,
            name: name.filter(|_| !can_match).map(|n| shown(n).into()),
            hole,
            as_match,
        };
        match self.pass_arguments(&mut app) {
            Ok(true) => (),
            Ok(false) => self.current.applications.push(app),
            Err(e) => return Err(self.list_item_error(f, &app, e)),
        }
        Ok((result, if can_match { Core::Hole(hole).into() } else { call }))
    }

    /// Passes the arguments one by one, as long as the type of the head is known. True if all were passed.
    #[inline(never)]
    fn pass_arguments(&mut self, app: &mut PendingApp) -> Checked<bool> {
        while let Some((arg, written)) = app.args.get(app.passed) {
            let (arg, pos) = (*arg, written.pos);
            let (param, result) = match self.types.view(app.head) {
                Type::Var(_) => return Ok(false),
                Type::Fun(param, result) => (param, result),
                Type::Con(d, targs) if app.can_match && self.types.decls[d].is_sum => {
                    // a sum type value is applied to its arms: the value is taken apart
                    self.fill(app.hole, app.as_match.clone());
                    let unfolded = self.types.unfold(d, &targs, app.level);
                    let Type::Fun(param, result) = self.types.view(unfolded) else {
                        unreachable!("a sum type has a constructor")
                    };
                    (param, result)
                }
                _ => return self.not_a_function(app, pos),
            };
            self.flow_at(param, arg, pos, "the argument type does not match")?;
            app.head = result;
            app.passed += 1;
        }
        self.unify_at(app.result, app.head, app.pos, "the result type of the function application does not match")?;
        Ok(true)
    }

    /// The error of an argument (at `pos`) that is given to something else than a function.
    fn not_a_function<T>(&mut self, app: &PendingApp, pos: Pos) -> Checked<T> {
        let ty = self.types.show(app.head);
        if let (Some(name), taken @ 1..) = (&app.name, app.passed) {
            let (s, given) = (if taken == 1 { "" } else { "s" }, app.args.len());
            return fail("E0547", pos, format!("`{name}` takes {taken} argument{s}, but {given} are given (its value with {taken} is `{ty}`, not a function)"));
        }
        let mut names = app.args.iter().filter(|(_, e)| e.pos.offset == pos.offset).filter_map(|(_, e)| e.as_var());
        if let Some(op) = names.next().filter(|n| is_operator(n)) {
            return fail("E0550", pos, format!("`{op}` is written before its arguments: `{op} a b`, not `a {op} b`"));
        }
        let get = match self.types.view(app.head) {
            Type::Con(d, _) if !self.decl_spaces.contains_key(&d) => match &*self.types.decls[d].name {
                "List" => Some("List.get i x"),
                "Array" => Some("Array.get i x"),
                "Map" => Some("Map.get key m"),
                _ => None,
            },
            _ => None,
        };
        match get {
            Some(get) => fail("E0551", pos, format!("a value of type `{ty}` is not a function (to get an element, write `{get}`)")),
            None => fail("E0420", pos, format!("applying arguments to a value that is not a function (type `{ty}`)")),
        }
    }

    /// In a list literal, the error is that the items have different types.
    fn list_item_error(&mut self, f: &Expr, app: &PendingApp, e: Error) -> Error {
        let is_cons = f.as_var().is_some_and(|n| &**n == "#prelude.Cons");
        let ([(item, x), (rest, _)], "E0403", true) = (&app.args[..], e.code, is_cons) else { return e };
        if f.pos.offset != x.pos.offset {
            return e;
        }
        let next = match self.types.view(*rest) {
            Type::Con(_, args) if args.len() == 1 => args[0],
            _ => *rest,
        };
        let is_sum = |c: &Self, d: DeclId| c.types.decls[d].is_sum;
        match (self.types.view(next), self.types.view(*item)) {
            (Type::Fun(..), Type::Con(d, _)) | (Type::Con(d, _), Type::Fun(..)) if is_sum(self, d) => return e,
            _ => (),
        }
        let [next, item] = self.show_both(next, *item);
        let msg = format!("the elements of a list must have the same type: this element has the type `{next}`, but the one before it has the type `{item}`");
        Error { code: "E0548", msg, ..e }
    }

    /// `^ x 0.5`: the exponent of `^` is an integer.
    fn warn_exponent(&mut self, f: &Expr, args: &[ExprRef]) {
        let [_, exponent] = args else { return };
        let (Some("^"), ExprKind::Lit(Literal::Num(n))) = (f.as_var().map(|n| &**n), &exponent.kind) else { return };
        if !n.contains('/') || self.is_local("^") {
            return;
        }
        let is_original = match (self.value("^"), self.values.get("^")) {
            (Some(Entry::Group(a)), Some(Entry::Group(b))) => a == *b,
            (Some(Entry::Def(a)), Some(Entry::Def(b))) => a.slot == b.slot,
            _ => false,
        };
        if let (true, Some(q)) = (is_original, Q::exact(n)) {
            let msg = format!("the exponent {} of `^` is not an integer (it is truncated to {}; use `Math.pow` for approximate powers)", q.show(), q.trunc());
            self.warn(exponent.pos, "W0007", msg);
        }
    }

    /// At the end of a definition: everything that waited for a type is decided.
    pub fn finish_applications(&mut self) -> Checked<()> {
        self.pass_pending_arguments()?;
        if !self.current.do_binds.is_empty() {
            self.finish_do_binds()?;
            self.pass_pending_arguments()?;
        }
        if !self.current.coercions.is_empty() {
            self.finish_coercions()?;
            self.pass_pending_arguments()?;
        }
        for (pos, name, value) in std::mem::take(&mut self.current.cycles) {
            check_cycle(&name, &value, pos)?;
        }
        Ok(())
    }

    /// Passes the arguments of the pending applications. A head that is still unknown when nothing else can be done
    /// is a function.
    pub fn pass_pending_arguments(&mut self) -> Checked<()> {
        loop {
            let mut blocked = Vec::new();
            for mut app in std::mem::take(&mut self.current.applications).into_iter().rev() {
                if !self.pass_arguments(&mut app)? {
                    blocked.push(app);
                }
            }
            let Some(newest) = blocked.first() else { return Ok(()) };
            let (head, level, pos) = (newest.head, newest.level, newest.args[newest.passed].1.pos);
            if self.types.is_var(head) {
                let (param, result) = (self.types.fresh(level), self.types.fresh(level));
                let function = self.types.fun(param, result);
                self.unify_at(head, function, pos, "not a function")?;
            }
            blocked.reverse();
            self.current.applications = blocked;
        }
    }

    // ---- lambdas and bindings ----

    #[inline(never)]
    fn infer_lambda(
        &mut self,
        params: &[TypeId],
        body: &Expr,
        frame: impl FnOnce(Vec<(TypeId, LocalId)>) -> Frame,
    ) -> Checked<Typed> {
        let ids: Vec<_> = params.iter().map(|_| self.new_local()).collect();
        self.current.scope.push(frame(params.iter().copied().zip(ids.iter().copied()).collect()));
        let (result, code) = self.infer(body)?;
        self.current.scope.pop();
        Ok((self.types.functions(params, result), Core::Lam(ids, code).into()))
    }

    /// `x: value` in front of a body. Local bindings are not generalized.
    #[inline(never)]
    fn infer_binding(&mut self, name: &Name, value: &Expr, body: &Expr, pos: Pos) -> Checked<Typed> {
        if self.space.is_some() && name.contains('.') && !name.starts_with('#') {
            return fail("E0449", pos, format!("the binding name `{name}` must not contain `.`"));
        }
        self.warn_local_hides(name, pos);
        let outer = self.current.level;
        self.current.level = outer.deeper();
        let ty = self.fresh();
        let id = self.new_local();
        let bindings = vec![Binding { name: name.clone(), pos, ty, id }];
        self.record_locals(&bindings);
        self.push_bindings(bindings);
        let (value_type, value_code) = self.infer(value)?;
        self.current.level = outer;
        self.unify_at(ty, value_type, value.pos, format_args!("the types of the uses of `{name}` do not match"))?;
        let (body_type, body_code) = self.infer(body)?;
        self.pop_bindings();
        Ok((body_type, Core::Let(vec![(id, value_code)], body_code).into()))
    }

    /// `{ }`: bindings that see each other in any order.
    #[inline(never)]
    fn infer_block(&mut self, defs: &[LocalDef], body: &Expr) -> Checked<Typed> {
        defs.iter().for_each(|d| self.warn_local_hides(&d.name, d.pos));
        let outer = self.current.level;
        self.current.level = outer.deeper();
        let mut bindings = Vec::new();
        for d in defs {
            let ty = match &d.annotation {
                Some(a) => self.local_annotation(a)?,
                None => self.fresh(),
            };
            bindings.push(Binding { name: d.name.clone(), pos: d.pos, ty, id: self.new_local() });
        }
        self.record_locals(&bindings);
        self.push_bindings(bindings.clone());
        let mut code = Vec::new();
        for (d, b) in defs.iter().zip(&bindings) {
            let (ty, value) = self.infer(&d.value)?;
            let (name, pos) = (&d.name, d.value.pos);
            match d.annotation {
                Some(_) => {
                    let what = format_args!("the type of the definition of `{name}` does not match its annotation");
                    self.annotation_at(b.ty, ty, pos, what)?;
                }
                None => self.unify_at(b.ty, ty, pos, format_args!("the types of the uses of `{name}` do not match"))?,
            }
            code.push((b.id, value));
        }
        self.current.level = outer;
        self.note_cycles(defs);
        let (ty, body) = self.infer(body)?;
        self.pop_bindings();
        Ok((ty, Core::Let(code, body).into()))
    }

    /// Bindings on a cycle are checked at the end of the definition.
    fn note_cycles(&mut self, defs: &[LocalDef]) {
        let uses = |i: usize| -> Vec<usize> {
            let names = names_outside_handles(&defs[i].value);
            names.iter().filter_map(|n| defs.iter().position(|d| d.name == *n)).collect()
        };
        for group in groups(defs.len(), uses) {
            if is_cycle(&group, uses) {
                let on_cycle = group.iter().map(|i| &defs[*i]);
                self.current.cycles.extend(on_cycle.map(|d| (d.pos, d.name.clone(), d.value.clone())));
            }
        }
    }

    // ---- name @Type ----

    /// The holes of the declaration of the name are the types after `@`.
    #[inline(never)]
    fn infer_at(&mut self, e: &Expr, ty: &ExprRef, pos: Pos) -> Checked<Typed> {
        let mut types = vec![ty];
        let mut e = e;
        while let ExprKind::At(inner, t) = &e.kind {
            types.push(t);
            e = inner;
        }
        types.reverse();
        let Some(name) = e.as_var() else { return fail("E0423", pos, "`@` must follow a name") };
        let entry = match after(PRELUDE, name) {
            _ if self.is_local(name) => None,
            Some(n) => self.values.get(n).cloned(),
            None => self.value_at(name, e.pos)?.map(|found| found.entry),
        };
        let not_a_group = || {
            fail("E0422", pos, format!("`@` can only follow a name with per-type implementations (`{name}` is not one)"))
        };
        let (group, tentative) = match entry {
            Some(Entry::Group(g)) => (g, None),
            Some(Entry::Tentative(t)) => (self.tentative[t].group, Some(t)),
            _ => return not_a_group(),
        };
        let declared = self.groups[group].ty;
        let instance = self.instantiate_type(declared);
        let holes = self.types.holes(declared);
        if holes.is_empty() {
            return not_a_group();
        }
        if holes.len() != types.len() {
            let (n, example) = (holes.len(), with_types_after_at(name, holes.len()));
            return fail("E0564", pos, format!("`{name}` has {n} kinds of holes, so write a type after `@` for each of them, or none (`{example}`)"));
        }
        for (hole, t) in holes.into_iter().zip(types) {
            let t = self.type_after_at(t)?;
            let place = instance.var(hole).expect("a hole of the declaration");
            self.unify_at(place, t, pos, format_args!("the type after `@` does not fit the declaration of `{name}`"))?;
        }
        let p = self.use_group(group, instance.ty, e.pos);
        if let Some(t) = tentative {
            self.tentative[t].uses.push(p);
        }
        Ok((instance.ty, self.hole_of(p)))
    }

    // ---- what is decided at the end of the definition ----

    /// `x <- e` in a `do`: a Result may have to become an operation of `Fail` (see `finish_do_binds`).
    #[inline(never)]
    fn infer_do_bind(&mut self, x: &Expr) -> Checked<Typed> {
        let (ty, code) = self.infer(x)?;
        let undecided = match self.types.view(ty) {
            Type::Con(d, args) => args.len() == 2 && self.prelude_decl("Result") == Some(d),
            Type::Var(_) => true,
            _ => false,
        };
        if !undecided {
            return Ok((ty, code));
        }
        let (line, hole) = (self.fresh(), self.new_hole());
        self.current.do_binds.push(DoBind { line, ty, hole, code, pos: x.pos });
        Ok((line, Core::Hole(hole).into()))
    }

    /// A value at a place whose type may be a `(has ...)` type (see `finish_coercions`).
    #[inline(never)]
    fn infer_coercion(&mut self, x: &ExprRef, pos: Pos) -> Checked<Typed> {
        let (x, is_do_bind) = match x.args_of("#dobind") {
            Some([y]) => (y, true),
            _ => (x, false),
        };
        let (ty, code) = self.infer(x)?;
        let (place, hole) = (self.fresh(), self.new_hole());
        self.current.coercions.push(LateCoercion::Value(Coercion { ty, place, hole, code, pos, is_do_bind }));
        Ok((place, Core::Hole(hole).into()))
    }

    /// A list literal at such a place, with marked items.
    #[inline(never)]
    fn infer_list_coercion(&mut self, x: &ExprRef, pos: Pos) -> Checked<Typed> {
        let (list, place, hole) = (self.fresh(), self.fresh(), self.new_hole());
        self.current.coercions.push(LateCoercion::Items { list, place, pos });
        let (ty, code) = self.infer(x)?;
        self.unify_at(list, ty, pos, DOES_NOT_FIT)?;
        self.current.coercions.push(LateCoercion::Value(Coercion { ty, place, hole, code, pos, is_do_bind: false }));
        Ok((place, Core::Hole(hole).into()))
    }

    pub fn prelude_decl(&self, name: &str) -> Option<DeclId> {
        match self.type_names.get(name) {
            Some(TypeDef::Decl(d)) => Some(*d),
            _ => None,
        }
    }
}

