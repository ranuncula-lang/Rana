//! Inference of expressions. Each expression gives its type and its code in the core.

use super::core::*;
use super::depend::{check_cycle, free_names, groups, is_cycle};
use super::late::{Coercion, DoBind};
use super::names::*;
use super::state::*;
use super::tree::*;
use super::types::*;

/// The type and the code of an expression.
pub type Typed = (TypeId, CoreRef);

/// An application whose head may have no known type yet: a function call, or a sum type value applied to its arms.
#[derive(Clone)]
pub struct PendingApp {
    head: TypeId,
    /// the types and positions of the arguments
    args: Vec<(TypeId, Pos)>,
    /// how many of them are passed
    passed: usize,
    result: TypeId,
    level: Level,
    pos: Pos,
    /// whether the head has a name that programs cannot write (`%1`, `#c2`): only such a value can be taken apart
    can_match: bool,
    /// whether the head is a name, for the error of an argument too many
    is_named: bool,
    hole: HoleId,
    /// what goes in the hole if the head is a sum type value
    as_match: CoreRef,
}

impl Checker {
    pub fn infer(&mut self, e: &Expr) -> Checked<Typed> {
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
                } else if let Some([x]) = e.args_of("#coerce") {
                    self.infer_coercion(x, e.pos)
                } else {
                    self.infer_application(f, args)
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
            ExprKind::Handle(computation, arms) => self.infer_handle(computation, arms),
            ExprKind::Sugar(..) | ExprKind::Case(..) | ExprKind::Destructure(..) => {
                unreachable!("sugar that is not expanded: {e:?}")
            }
        }
    }

    pub fn fresh(&mut self) -> TypeId {
        self.types.fresh(self.current.level)
    }

    // ---- names ----

    fn infer_name(&mut self, name: &Name, pos: Pos) -> Checked<Typed> {
        if name.starts_with("%0") {
            return fail("E0401", pos);
        }
        if let Some(operation) = after("#perform:", name) {
            return Ok(self.infer_operation(operation));
        }
        if &**name == "_" {
            return fail("E0441", pos);
        }
        if let Some(n) = after(PRELUDE, name) {
            return self.infer_entry(self.values.get(n).cloned(), n, pos);
        }
        if after("#extern:", name).is_some() {
            return Err(CheckError { code: "unsupported: extern", pos: Some(pos) });
        }
        if let Some(k) = name.strip_prefix("#s").and_then(|k| k.parse::<usize>().ok()) {
            let params = self.innermost(|f| match f {
                Frame::CaseLambda(params) => Some(params),
                _ => None,
            });
            let (ty, id) = params.expect("a lambda of a case")[k - 1];
            return Ok((ty, Core::Local(id).into()));
        }
        if let Some(k) = parameter_number(name) {
            let params = self.innermost(|f| match f {
                Frame::Lambda(params) => Some(params),
                _ => None,
            });
            let Some(params) = params else { return fail("E0443", pos) };
            let Some((ty, id)) = params.get(k - 1) else { return fail("E0442", pos) };
            return Ok((*ty, Core::Local(*id).into()));
        }
        if self.is_local(name) {
            let binding = self.innermost(|f| match f {
                Frame::Bindings(bs) => bs.iter().find(|b| b.name == *name),
                _ => None,
            });
            let Binding { ty, id, .. } = binding.expect("a bound name");
            return Ok((*ty, Core::Local(*id).into()));
        }
        let entry = self.value_at(name, pos)?.map(|found| found.entry);
        self.infer_entry(entry, name, pos)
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

    fn infer_entry(&mut self, entry: Option<Entry>, name: &str, pos: Pos) -> Checked<Typed> {
        match entry {
            Some(Entry::Def(def)) => {
                let instance = self.instantiate(self.current.level, &def.scheme);
                let ty = self.open_rows(instance.ty);
                let mut dictionaries = Vec::new();
                for (group, ty) in instance.needs {
                    let p = self.use_group(group, ty, pos);
                    dictionaries.push(self.hole_of(p));
                }
                Ok((ty, Core::apply(Core::Global(def.slot.clone()), dictionaries)))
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
            Some(Entry::Undecided) => fail("R0999", pos),
            None => {
                let ty = if self.hidden_prelude(name) { None } else { self.builtin_type(name)? };
                match ty {
                    Some(ty) => Ok((self.open_rows(ty), Core::Prim(name.into()).into())),
                    None if self.is_uncommon_field(shown(name)) => fail("E0446", pos),
                    None => fail("E0447", pos),
                }
            }
        }
    }

    /// Whether a name is that of a field which not all constructors have, so that it has no accessor.
    fn is_uncommon_field(&self, name: &str) -> bool {
        self.uncommon_fields.iter().any(|f| f.strip_suffix(name).is_some_and(|rest| rest.is_empty() || rest.ends_with('.')))
    }

    // ---- applications ----

    fn infer_application(&mut self, f: &ExprRef, args: &[ExprRef]) -> Checked<Typed> {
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
            types.push((ty, converted.pos));
            codes.push(code);
        }
        let name = f.as_var();
        let can_match = name.is_some_and(|n| n.starts_with(['#', '%']) && shown(n) == &**n);
        let hole = self.new_hole();
        let result = self.fresh();
        let as_match = if can_match { Core::Match(f_code.clone(), codes.clone()).into() } else { f_code.clone() };
        let call: CoreRef = Core::App(f_code, codes).into();
        self.fill(hole, call.clone());
        let mut app = PendingApp {
            head,
            args: types,
            passed: 0,
            result,
            level: self.current.level,
            pos: f.pos,
            can_match,
            is_named: name.is_some() && !can_match,
            hole,
            as_match,
        };
        if !self.pass_arguments(&mut app)? {
            self.current.applications.push(app);
        }
        Ok((result, if can_match { Core::Hole(hole).into() } else { call }))
    }

    /// Passes the arguments one by one, as long as the type of the head is known. True if all were passed.
    fn pass_arguments(&mut self, app: &mut PendingApp) -> Checked<bool> {
        while let Some((arg, pos)) = app.args.get(app.passed).copied() {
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
                _ if app.is_named && app.passed > 0 => return fail("E0547", pos),
                _ => return fail("E0420", pos),
            };
            self.flow_at(param, arg, pos)?;
            app.head = result;
            app.passed += 1;
        }
        self.unify_at(app.result, app.head, app.pos)?;
        Ok(true)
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
            let (head, level, pos) = (newest.head, newest.level, newest.args[newest.passed].1);
            if self.types.is_var(head) {
                let (param, result) = (self.types.fresh(level), self.types.fresh(level));
                let function = self.types.fun(param, result);
                self.unify_at(head, function, pos)?;
            }
            blocked.reverse();
            self.current.applications = blocked;
        }
    }

    // ---- lambdas and bindings ----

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
    fn infer_binding(&mut self, name: &Name, value: &Expr, body: &Expr, pos: Pos) -> Checked<Typed> {
        if self.space.is_some() && name.contains('.') && !name.starts_with('#') {
            return fail("E0449", pos);
        }
        let outer = self.current.level;
        self.current.level = outer.deeper();
        let ty = self.fresh();
        let id = self.new_local();
        self.push_bindings(vec![Binding { name: name.clone(), ty, id }]);
        let (value_type, value_code) = self.infer(value)?;
        self.current.level = outer;
        self.unify_at(ty, value_type, value.pos)?;
        let (body_type, body_code) = self.infer(body)?;
        self.pop_bindings();
        Ok((body_type, Core::Let(vec![(id, value_code)], body_code).into()))
    }

    /// `{ }`: bindings that see each other in any order.
    fn infer_block(&mut self, defs: &[LocalDef], body: &Expr) -> Checked<Typed> {
        let outer = self.current.level;
        self.current.level = outer.deeper();
        let mut bindings = Vec::new();
        for d in defs {
            let ty = match &d.annotation {
                Some(a) => self.local_annotation(a)?,
                None => self.fresh(),
            };
            bindings.push(Binding { name: d.name.clone(), ty, id: self.new_local() });
        }
        self.push_bindings(bindings.clone());
        let mut code = Vec::new();
        for (d, b) in defs.iter().zip(&bindings) {
            let (ty, value) = self.infer(&d.value)?;
            match d.annotation {
                Some(_) => self.annotation_at(b.ty, ty, d.value.pos)?,
                None => self.unify_at(b.ty, ty, d.value.pos)?,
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
            let names = free_names(&defs[i].value);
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
    fn infer_at(&mut self, e: &Expr, ty: &ExprRef, pos: Pos) -> Checked<Typed> {
        let mut types = vec![ty];
        let mut e = e;
        while let ExprKind::At(inner, t) = &e.kind {
            types.push(t);
            e = inner;
        }
        types.reverse();
        let Some(name) = e.as_var() else { return fail("E0423", pos) };
        let entry = match after(PRELUDE, name) {
            _ if self.is_local(name) => None,
            Some(n) => self.values.get(n).cloned(),
            None => self.value_at(name, e.pos)?.map(|found| found.entry),
        };
        let (group, tentative) = match entry {
            Some(Entry::Group(g)) => (g, None),
            Some(Entry::Tentative(t)) => (self.tentative[t].group, Some(t)),
            _ => return fail("E0422", pos),
        };
        let declared = self.groups[group].ty;
        let instance = self.instantiate_type(declared);
        let holes = self.types.holes(declared);
        if holes.is_empty() {
            return fail("E0422", pos);
        }
        if holes.len() != types.len() {
            return fail("E0564", pos);
        }
        for (hole, t) in holes.into_iter().zip(types) {
            let t = self.type_after_at(t)?;
            self.unify_at(instance.var(hole).expect("a hole of the declaration"), t, pos)?;
        }
        let p = self.use_group(group, instance.ty, e.pos);
        if let Some(t) = tentative {
            self.tentative[t].uses.push(p);
        }
        Ok((instance.ty, self.hole_of(p)))
    }

    // ---- what is decided at the end of the definition ----

    /// `x <- e` in a `do`: a Result may have to become an operation of `Fail` (see `finish_do_binds`).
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
    fn infer_coercion(&mut self, x: &ExprRef, pos: Pos) -> Checked<Typed> {
        let (x, is_do_bind) = match x.args_of("#dobind") {
            Some([y]) => (y, true),
            _ => (x, false),
        };
        let (ty, code) = self.infer(x)?;
        let (place, hole) = (self.fresh(), self.new_hole());
        let depth = self.scope_depth();
        self.current.coercions.push(Coercion { ty, place, hole, code, pos, depth, is_do_bind });
        Ok((place, Core::Hole(hole).into()))
    }

    pub fn prelude_decl(&self, name: &str) -> Option<DeclId> {
        match self.type_names.get(name) {
            Some(TypeDef::Decl(d)) => Some(*d),
            _ => None,
        }
    }
}

