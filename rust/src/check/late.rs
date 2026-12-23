//! What is decided at the end of a definition, because it depends on types that are found late: the right side of
//! `x <- e` in a `do`, and the places where a value meets a type `(has name...)`.

use super::core::*;
use super::names::PRELUDE;
use super::state::*;
use super::tree::*;
use super::types::*;
use crate::nest;
use std::rc::Rc;

const DIFFERENT_LINES: &str = "the lines of `do` have different types";
pub const DOES_NOT_FIT: &str = "the value does not fit the type written in the annotation";

/// `x <- e`, where `e` is a Result or is not known.
#[derive(Clone)]
pub struct DoBind {
    /// the type of the computation in the `do`
    pub line: TypeId,
    /// the type of `e`
    pub ty: TypeId,
    pub hole: HoleId,
    pub code: CoreRef,
    pub pos: Pos,
}

#[derive(Clone)]
pub enum LateCoercion {
    /// Before the items of a list literal at a place whose type may have a type `(has name...)`. If the type is one, the
    /// items stay as they are, and the list is converted after them. Else the items are converted.
    Items { list: TypeId, place: TypeId, pos: Pos },
    Value(Coercion),
}

/// A value at a place whose type may be `(has name...)`.
#[derive(Clone)]
pub struct Coercion {
    pub ty: TypeId,
    pub place: TypeId,
    pub hole: HoleId,
    pub code: CoreRef,
    pub pos: Pos,
    pub is_do_bind: bool,
}

impl Checker {
    // ---- x <- e ----

    /// The lines whose types are known come first, because they can decide the types of others.
    pub fn finish_do_binds(&mut self) -> Checked<()> {
        let mut waiting = std::mem::take(&mut self.current.do_binds);
        loop {
            let before = waiting.len();
            let mut unknown = Vec::new();
            for bind in waiting {
                if self.types.is_var(bind.ty) {
                    unknown.push(bind);
                } else {
                    self.finish_do_bind(bind)?;
                }
            }
            waiting = unknown;
            if waiting.len() == before {
                break;
            }
            self.pass_pending_arguments()?;
        }
        for bind in waiting {
            self.finish_do_bind(bind)?;
            self.pass_pending_arguments()?;
        }
        Ok(())
    }

    /// A Result in a `do` of `Eff` becomes the operation `Fail.from-result`; anything else is a line as it is.
    fn finish_do_bind(&mut self, bind: DoBind) -> Checked<()> {
        let DoBind { line, ty, hole, code, pos } = bind;
        let Some(value) = self.result_value(ty) else {
            self.unify_at(line, ty, pos, DIFFERENT_LINES)?;
            self.fill(hole, code);
            return Ok(());
        };
        if self.head_is_unknown(line) {
            let effects = self.fresh();
            let computation = self.types.con(self.builtin.eff, &[effects, value]);
            self.unify_at(line, computation, pos, DIFFERENT_LINES)?;
        }
        if self.is_computation(line) {
            let (from_result, f) = self.infer(&Expr::var(format!("{PRELUDE}Fail.from-result"), pos))?;
            let used = self.types.fun(ty, line);
            self.unify_at(from_result, used, pos, "`<-` on a Result in an Eff `do`: the failure type differs from the other `Fail` of the `do`")?;
            self.fill(hole, Core::App(f, vec![code], pos).into());
        } else {
            self.unify_at(line, ty, pos, DIFFERENT_LINES)?;
            self.fill(hole, code);
        }
        Ok(())
    }

    /// The type a of `Result e a`.
    fn result_value(&mut self, t: TypeId) -> Option<TypeId> {
        match self.types.view(t) {
            Type::Con(d, args) if args.len() == 2 && self.prelude_decl("Result") == Some(d) => Some(args[1]),
            _ => None,
        }
    }

    /// Whether `t` is a type variable, or one applied to types.
    fn head_is_unknown(&mut self, t: TypeId) -> bool {
        let Some(_level) = nest::enter() else { return true };
        match self.types.view(t) {
            Type::App(f, _) => self.head_is_unknown(f),
            node => matches!(node, Type::Var(_)),
        }
    }

    // ---- values of the types (has name...) ----

    pub fn finish_coercions(&mut self) -> Checked<()> {
        for c in std::mem::take(&mut self.current.coercions) {
            let c = match c {
                LateCoercion::Value(c) => c,
                LateCoercion::Items { list, place, pos } => {
                    if !matches!(self.types.view(place), Type::Con(d, _) if self.is_has_type(d)) {
                        self.flow_at(place, list, pos, DOES_NOT_FIT)?;
                    }
                    continue;
                }
            };
            let (mut ty, mut code) = (c.ty, c.code);
            if c.is_do_bind && self.result_value(ty).is_some() {
                if self.head_is_unknown(c.place) {
                    let (effects, value) = (self.fresh(), self.fresh());
                    let computation = self.types.con(self.builtin.eff, &[effects, value]);
                    self.unify_at(c.place, computation, c.pos, DIFFERENT_LINES)?;
                }
                if self.is_computation(c.place) {
                    let from_result = self.prelude_def("Fail.from-result");
                    let f = self.instantiate(self.current.level, &from_result.scheme).ty;
                    let raised = self.fresh();
                    let used = self.types.fun(ty, raised);
                    self.unify_at(f, used, c.pos, "`<-` on a Result in an Eff `do`")?;
                    ty = self.open_rows(raised);
                    code = Core::apply(Core::Global(from_result.slot.clone(), c.pos), vec![code], c.pos);
                }
            }
            let converted = self.coerce(ty, c.place, code, c.pos)?;
            self.fill(c.hole, converted);
        }
        Ok(())
    }

    fn prelude_def(&self, name: &str) -> Rc<Def> {
        match self.values.get(name) {
            Some(Entry::Def(def)) => def.clone(),
            _ => unreachable!("the prelude has no definition {name}"),
        }
    }

    /// The code that turns a value of the type `from` into one of the type `to`.
    fn coerce(&mut self, from: TypeId, to: TypeId, code: CoreRef, pos: Pos) -> Checked<CoreRef> {
        let _level = nest::level()?;
        if !self.has_inside(to) || self.types.is_var(from) {
            self.flow_at(to, from, pos, DOES_NOT_FIT)?;
            return Ok(code);
        }
        if self.types.same(from, to) {
            return Ok(code);
        }
        match (self.types.view(from), self.types.view(to)) {
            (Type::Con(d1, _), Type::Con(d2, _)) if self.is_has_type(d1) && self.is_has_type(d2) => {
                self.narrow(d1, d2, code, pos)
            }
            (_, Type::Con(d, _)) if self.is_has_type(d) => self.pack(from, d, code, pos),
            (Type::Con(d1, _), Type::Con(d2, _)) if d1 == d2 => match self.conversion_inside(d1, from, to) {
                Some((helper, ty)) => self.coerce_inside(&helper, ty, from, to, code, pos),
                None => self.flow_at(to, from, pos, DOES_NOT_FIT).map(|_| code),
            },
            _ => self.flow_at(to, from, pos, DOES_NOT_FIT).map(|_| code),
        }
    }

    /// From `(has a b c)` to `(has c a)`.
    fn narrow(&mut self, from: DeclId, to: DeclId, code: CoreRef, pos: Pos) -> Checked<CoreRef> {
        let available = self.has_groups(from);
        let mut fields = Vec::new();
        for g in self.has_groups(to) {
            match available.iter().position(|a| *a == g) {
                Some(i) => fields.push((i + 1).to_string()),
                None => {
                    let [from, to] = [from, to].map(|d| &self.types.decls[d].name);
                    let name = &self.groups[g].name;
                    return fail("E0559", pos, format!("a value of the type `{from}` cannot be used as `{to}`: it has no `{name}`"));
                }
            }
        }
        Ok(Core::prim(format!("#has-narrow:{}", fields.join(",")), vec![code], pos))
    }

    /// A value with its implementations.
    fn pack(&mut self, from: TypeId, to: DeclId, code: CoreRef, pos: Pos) -> Checked<CoreRef> {
        let mut fields = vec![code];
        for g in self.has_groups(to) {
            let declared = self.groups[g].ty;
            let instance = self.instantiate_type(declared);
            for hole in self.types.holes(declared) {
                let var = instance.var(hole).expect("a hole of the declaration");
                self.unify_fitting(var, from)?;
            }
            let p = self.new_placeholder(Some(g), instance.ty, pos, 0);
            self.placeholders[p].packing = Some(Packing { has: to, value: from });
            self.current.pending.push(p);
            fields.push(self.hole_of(p));
        }
        Ok(Core::prim(format!("#has-pack:{}", fields.len()), fields, pos))
    }

    /// The function of the prelude that converts the values inside a type, with its type if the declared one does not
    /// fit.
    fn conversion_inside(&mut self, d: DeclId, from: TypeId, to: TypeId) -> Option<(Rc<Def>, TypeId)> {
        let is = |name: &str| self.prelude_decl(name) == Some(d);
        let helper = if is("List") {
            "#has-list"
        } else if is("Maybe") {
            "#has-maybe"
        } else if is("Result") {
            "#has-result"
        } else if is("Pair") {
            "#has-pair"
        } else if d == self.builtin.array {
            "#has-array"
        } else if d == self.builtin.map {
            "#has-map"
        } else if d == self.builtin.eff {
            if self.converts_failure(from, to) {
                let ty = self.failure_conversion_type();
                return Some((self.prelude_def("#has-eff"), ty));
            }
            "#has-eff-map"
        } else {
            return None;
        };
        let def = self.prelude_def(helper);
        let ty = self.instantiate(self.current.level, &def.scheme).ty;
        Some((def, ty))
    }

    /// Whether the error of `Fail e` has to be converted, not only the value of the computation.
    fn converts_failure(&mut self, from: TypeId, to: TypeId) -> bool {
        let (Type::Con(_, from), Type::Con(_, to)) = (self.types.view(from), self.types.view(to)) else { return false };
        let (from_effects, tail) = self.types.split_row(from[0]);
        let to_effects = self.types.split_row(to[0]).0;
        let from_can_fail = self.failure(&from_effects).is_some() || self.types.is_var(tail);
        self.failure(&to_effects).is_some_and(|e| self.has_inside(e)) && from_can_fail
    }

    /// The type e of the effect `Fail e` in a row.
    fn failure(&mut self, effects: &[TypeId]) -> Option<TypeId> {
        let fail = self.prelude_decl("Fail");
        effects.iter().find_map(|l| match self.types.view(*l) {
            Type::Con(d, args) if Some(d) == fail && args.len() == 1 => Some(args[0]),
            _ => None,
        })
    }

    /// `(e -> f) -> (a -> b) -> Eff {(Fail e) ..r} a -> Eff {(Fail f) ..r} b`
    fn failure_conversion_type(&mut self) -> TypeId {
        let fail = self.prelude_decl("Fail").expect("the effect Fail");
        let [e, f, a, b, r] = std::array::from_fn(|_| self.fresh());
        let mut computation = |error: TypeId, value: TypeId| {
            let effect = self.types.con(fail, &[error]);
            let row = self.types.row(&[effect], r);
            self.types.con(self.builtin.eff, &[row, value])
        };
        let (from, to) = (computation(e, a), computation(f, b));
        let (errors, values) = (self.types.fun(e, f), self.types.fun(a, b));
        self.types.functions(&[errors, values, from], to)
    }

    /// Converts the values inside a type: `helper convert... value`.
    fn coerce_inside(
        &mut self,
        helper: &Def,
        helper_type: TypeId,
        from: TypeId,
        to: TypeId,
        code: CoreRef,
        pos: Pos,
    ) -> Checked<CoreRef> {
        let (params, result) = self.types.split_function(helper_type);
        let Some((value, conversions)) = params.split_last() else { unreachable!("a conversion takes a value") };
        self.flow_at(*value, from, pos, DOES_NOT_FIT)?;
        self.flow_at(result, to, pos, DOES_NOT_FIT)?;
        let mut args = Vec::new();
        for c in conversions {
            let Type::Fun(a, b) = self.types.view(*c) else { unreachable!("a conversion is a function") };
            let x = self.new_local();
            let body = self.coerce(a, b, Core::Local(x, pos).into(), pos)?;
            args.push(Core::Lam(vec![x], body).into());
        }
        args.push(code);
        Ok(Core::apply(Core::Global(helper.slot.clone(), pos), args, pos))
    }
}
