//! `handle c | E.op x -> body | pure x -> body`

use super::core::*;
use super::infer::Typed;
use super::names::*;
use super::state::*;
use super::tree::*;
use super::types::*;
use crate::nest;

/// An operation that a handler takes.
struct Operation {
    key: Name,
    effect: DeclId,
    effect_args: Vec<TypeId>,
    /// variables that are not those of the effect are rigid: the arm must work for all types
    params: Vec<TypeId>,
    result: TypeId,
}

impl Checker {
    /// With the effects E of the arms, `c` is `Eff {E ..r} a` and the result is `Eff {..r} b`. An effect stays in the
    /// row of the result if not all of its operations are handled.
    #[inline(never)]
    pub fn infer_handle(&mut self, computation: &Expr, arms: &[HandleArm], pos: Pos) -> Checked<Typed> {
        let _levels = nest::levels(2)?;
        let (computation_type, computation_code) = self.infer(computation)?;
        let (pure_arms, arms): (Vec<_>, Vec<_>) = arms.iter().partition(|a| &*a.op == "pure");
        let operations = arms.iter().map(|a| self.operation(a)).collect::<Checked<Vec<_>>>()?;

        let mut effects: Vec<(DeclId, &[TypeId])> = Vec::new();
        for (arm, o) in arms.iter().zip(&operations) {
            match effects.iter().find(|(e, _)| *e == o.effect) {
                None => effects.push((o.effect, &o.effect_args)),
                Some((_, args)) => {
                    for (x, y) in args.iter().zip(&o.effect_args) {
                        self.unify_at(*x, *y, arm.pos, "the arms of `handle` use the effect with different types")?;
                    }
                }
            }
        }
        let rest = self.types.fresh_named(self.current.level, Some("r".into()));
        let (mut before, mut after) = (Vec::new(), Vec::new());
        for (effect, args) in effects {
            before.push(self.types.con(effect, args));
            if !self.handles_all(effect, &operations) {
                after.push(self.types.con(effect, args));
            }
        }
        let (value, answer) = (self.fresh(), self.fresh());
        let row = self.types.row(&before, rest);
        let expected = self.types.con(self.builtin.eff, &[row, value]);
        let what = "the value given to `handle` is not a computation with the effects of its arms";
        self.unify_at(expected, computation_type, computation.pos, what)?;
        if pure_arms.is_empty() {
            self.unify_fitting(answer, value)?;
        }
        let row = self.types.row(&after, rest);
        let result = self.types.con(self.builtin.eff, &[row, answer]);

        let mut code = Vec::new();
        for (arm, o) in arms.iter().zip(&operations) {
            // the last parameter of the arm is `resume`
            let mut params = o.params.clone();
            params.push(self.types.fun(o.result, result));
            code.push(self.handler_arm(arm, &o.key, &params, result, answer)?);
        }
        if let Some(arm) = pure_arms.first() {
            code.push(self.handler_arm(arm, &arm.op, &[value], result, answer)?);
        }
        Ok((result, Core::Handle(computation_code, code, pos).into()))
    }

    /// The body of an arm is a computation of the result, or a value that `pure` wraps.
    fn handler_arm(
        &mut self,
        arm: &HandleArm,
        key: &Name,
        params: &[TypeId],
        result: TypeId,
        answer: TypeId,
    ) -> Checked<HandlerArm> {
        let ExprKind::Lambda(written, body) = &arm.function.kind else { unreachable!("an arm is a lambda") };
        if written.len() != params.len() {
            let (op, takes, has) = (&arm.op, params.len() - 1, written.len() - 1);
            return fail("E0544", arm.pos, format!("the operation `{op}` takes {takes} arguments, but the arm has {has} patterns"));
        }
        let ids: Vec<_> = params.iter().map(|_| self.new_local()).collect();
        self.current.scope.push(Frame::Lambda(params.iter().copied().zip(ids.iter().copied()).collect()));
        let (ty, code) = self.infer(body)?;
        self.current.scope.pop();
        let wrap = !self.is_computation(ty);
        let what = "the arm of `handle` has a different type from the result of `handle`";
        self.unify_at(if wrap { answer } else { result }, ty, body.pos, what)?;
        Ok(HandlerArm { key: key.clone(), code: Core::Lam(ids, code).into(), wrap })
    }

    /// Whether the arms take every operation of an effect. `Io` has operations that no handler can take.
    fn handles_all(&self, effect: DeclId, operations: &[Operation]) -> bool {
        let Some(name) = operations.iter().find(|o| o.effect == effect).and_then(|o| effect_of(&o.key)) else {
            return false;
        };
        effect != self.builtin.io
            && self
                .operations
                .iter()
                .filter(|key| effect_of(key) == Some(name))
                .all(|key| operations.iter().any(|o| o.key == *key))
    }

    /// The operation that an arm names.
    fn operation(&mut self, arm: &HandleArm) -> Checked<Operation> {
        let name = after(PRELUDE, &arm.op).unwrap_or(&arm.op);
        let (key, ty) = match self.value_at(&arm.op, arm.pos)? {
            Some(found) => {
                let key = match found.space {
                    Some(space) => full_name(&self.spaces[space].path, last_part(name)),
                    None => name.into(),
                };
                let scheme = match &found.entry {
                    Entry::Annotated(scheme) => scheme,
                    Entry::Def(def) => &def.scheme,
                    _ => return not_an_operation(arm),
                };
                if !self.operations.contains(&key) {
                    return not_an_operation(arm);
                }
                (key, self.instantiate(self.current.level, scheme).ty)
            }
            None => match self.builtins.get(name).is_some_and(|b| b.is_io && !self.hidden_prelude(name)) {
                true => (name.into(), self.builtin_type(name)?.expect("a built-in")),
                false => return not_an_operation(arm),
            },
        };
        let is_io = !self.operations.contains(&key);
        let (params, computation) = self.types.split_function(ty);
        let Type::Con(d, args) = self.types.view(computation) else { return not_an_operation(arm) };
        let (true, [row, result]) = (d == self.builtin.eff, &*args) else { return not_an_operation(arm) };
        let effect = self.types.split_row(*row).0.into_iter().find_map(|l| match self.types.view(l) {
            Type::Con(d, args) => {
                let mine = if is_io { d == self.builtin.io } else { effect_of(&key) == Some(&*self.types.decls[d].name) };
                mine.then_some((d, args))
            }
            _ => None,
        });
        let (effect, effect_args) = effect.expect("an operation has its effect in its type");
        let kept: Vec<_> = effect_args.iter().flat_map(|a| self.types.free_vars(*a)).collect();
        let mut rigid: Vec<(TypeId, TypeId)> = Vec::new();
        let mut fix = |types: &mut Types, v: TypeId| {
            if !types.is_var(v) || kept.contains(&v) {
                return None;
            }
            if let Some((_, r)) = rigid.iter().find(|(from, _)| *from == v) {
                return Some(*r);
            }
            let r = types.rigid(types.hint_of(v));
            rigid.push((v, r));
            Some(r)
        };
        let params = params.iter().map(|p| self.types.copy(*p, &mut fix)).collect();
        let result = self.types.copy(*result, &mut fix);
        Ok(Operation { key, effect, effect_args: effect_args.to_vec(), params, result })
    }
}

fn not_an_operation<T>(arm: &HandleArm) -> Checked<T> {
    fail("E0543", arm.pos, format!("`{}` is not an operation of an effect", arm.op))
}

/// The effect of the operation `Effect.op`.
fn effect_of(key: &str) -> Option<&str> {
    key.rsplit_once('.').map(|(effect, _)| effect)
}
