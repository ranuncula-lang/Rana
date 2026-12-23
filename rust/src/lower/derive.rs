//! The implementations that `derive` makes.

use super::types::{reference, Ctor};
use super::{lambda, param, prelude, text, unknown_types, Lowered, Lowering};
use crate::check::core::Literal;
use crate::check::tree::{Expr, ExprKind, ExprRef, SumType};
use crate::check::types::Name;
use crate::diag::Pos;
use crate::nest;
use crate::syntax::ast::Ident;
use crate::syntax::{fail, last_segment};

/// Whether a function type is in the type of a field.
fn has_function(ty: &Expr) -> bool {
    let Some(_level) = nest::enter() else { return false };
    match &ty.kind {
        ExprKind::Var(n) => &**n == "->",
        ExprKind::App(f, args) => has_function(f) || args.iter().any(|a| has_function(a)),
        _ => false,
    }
}

/// The implementations made for one type. All nodes have the place of the type.
struct Deriving<'a> {
    sum: &'a SumType,
    ctors: &'a [Ctor],
    /// the type itself, as the type of a parameter
    this: &'a ExprRef,
    pos: Pos,
}

/// The order that `compare` or `partial-compare` returns.
struct Comparison {
    name: &'static str,
    less: ExprRef,
    greater: ExprRef,
    equal: ExprRef,
    /// takes the order of one field and that of the rest
    chain: &'static str,
}

impl Lowering {
    /// The implementations for the name after `derive`: name, value, and whether it is kept only if every field can be
    /// compared.
    pub(super) fn derive(&mut self, sum: &SumType, ctors: &[Ctor], this: &ExprRef, name: &Ident, pos: Pos) -> Lowered<Vec<(Ident, ExprRef, bool)>> {
        if ctors.iter().any(|c| c.types.iter().any(|t| has_function(t))) {
            return fail("E0342", name.pos, format!("the type `{}` has a field of function type, so `{}` cannot be derived for it", sum.name, name.name));
        }
        let d = Deriving { sum, ctors, this, pos };
        let made = match &*name.name {
            "inspect" => vec![("inspect", d.inspect())],
            "=" => vec![("=", d.equals())],
            "<" => {
                let some = |x: &str| d.call("Some", vec![d.name(x)]);
                let partial = Comparison {
                    name: "partial-compare",
                    less: some("Lt"),
                    greater: some("Gt"),
                    equal: some("Eq"),
                    chain: "#pc-then",
                };
                let total = Comparison {
                    name: "compare",
                    less: d.name("Lt"),
                    greater: d.name("Gt"),
                    equal: d.name("Eq"),
                    chain: "#c-then",
                };
                vec![("partial-compare", d.compare(&partial)), ("compare", d.compare(&total))]
            }
            "display" => vec![("display", lambda(vec![this.clone()], d.call("inspect", vec![param(1, pos)]), pos))],
            "json" => vec![("to-json", d.to_json()), ("of-json", d.of_json())],
            other => return fail("E0343", name.pos, format!("`derive` can only create `=`, `inspect`, `display`, `<` and `json` (not `{other}`)")),
        };
        let place = |(made, value): (&str, _)| (Ident { name: made.into(), pos: name.pos }, value, made == "compare");
        Ok(made.into_iter().map(place).collect())
    }
}

impl Deriving<'_> {
    fn name(&self, name: &str) -> ExprRef {
        prelude(name, self.pos)
    }

    fn var(&self, name: String) -> ExprRef {
        Expr::var(name, self.pos)
    }

    fn text(&self, s: impl Into<Name>) -> ExprRef {
        text(s, self.pos)
    }

    /// The application of a name of the prelude.
    fn call(&self, f: &str, args: Vec<ExprRef>) -> ExprRef {
        Expr::app(self.name(f), args, self.pos)
    }

    /// `body` as a function of n parameters, or alone if there are none.
    fn function(&self, n: usize, body: ExprRef) -> ExprRef {
        if n == 0 { body } else { lambda(unknown_types(n, self.pos), body, self.pos) }
    }

    /// Binds the parameters to `prefix1 prefix2 ...`, from the number `first` on, in the body of a function of n.
    fn with_fields(&self, n: usize, prefix: &str, first: usize, body: ExprRef) -> ExprRef {
        let bind = |body, k: usize| Expr::bind(format!("{prefix}{}", k + first).into(), param(k + 1, self.pos), body, self.pos);
        self.function(n, (0..n).rev().fold(body, bind))
    }

    // ---- inspect ----

    fn inspect(&self) -> ExprRef {
        let concat = |a, b| self.call("#Text.concat", vec![a, b]);
        let inspected = |k: usize| self.call("inspect", vec![param(k + 1, self.pos)]);
        let arm = |(i, c): (usize, &Ctor)| {
            // the constructors of the prelude have their short names, except those in a namespace (`Json.Null`)
            let name = &self.sum.ctors[i].name;
            let n = c.types.len();
            match &c.fields {
                // `#record(C (f value) ...)`; constructors of the prelude keep the positional form
                Some(fields) if self.sum.path.is_some() => {
                    let field = |(k, f): (usize, &Name)| {
                        concat(self.text(format!(" ({f} ")), concat(inspected(k), self.text(")")))
                    };
                    let parts = fields.iter().enumerate().map(field);
                    let all = parts.fold(self.text(format!("#record({name}")), concat);
                    self.function(n, concat(all, self.text(")")))
                }
                _ => {
                    let fields = (0..n).map(|k| self.call("#inspect-field", vec![inspected(k)]));
                    let all = fields.fold(self.text(name.clone()), |all, f| concat(all, concat(self.text(" "), f)));
                    self.function(n, all)
                }
            }
        };
        let arms = self.ctors.iter().enumerate().map(arm).collect();
        lambda(vec![self.this.clone()], Expr::app(param(1, self.pos), arms, self.pos), self.pos)
    }

    // ---- = and < ----

    /// A function of two values. `arm` makes the result for constructors i and j, as a function of the fields of j;
    /// it gets the pairs of fields.
    fn of_two(&self, arm: impl Fn(usize, usize, Vec<(ExprRef, ExprRef)>) -> ExprRef) -> ExprRef {
        let pos = self.pos;
        let outer = |(i, c): (usize, &Ctor)| {
            let inner = |(j, d): (usize, &Ctor)| {
                let pairs = (1..=d.types.len()).map(|k| (self.var(format!("#x{k}")), param(k, pos)));
                arm(i, j, pairs.collect())
            };
            let arms = self.ctors.iter().enumerate().map(inner).collect();
            self.with_fields(c.types.len(), "#x", 1, Expr::app(self.var("#y".into()), arms, pos))
        };
        let arms = self.ctors.iter().enumerate().map(outer).collect();
        let body = Expr::app(self.var("#xv".into()), arms, pos);
        let body = Expr::bind("#xv".into(), param(1, pos), Expr::bind("#y".into(), param(2, pos), body, pos), pos);
        lambda(vec![self.this.clone(), self.this.clone()], body, pos)
    }

    fn equals(&self) -> ExprRef {
        self.of_two(|i, j, pairs| {
            let n = pairs.len();
            if i != j {
                return self.function(n, self.name("False"));
            }
            let all = pairs.into_iter().map(|(x, y)| self.call("=", vec![x, y])).rev();
            let all = all.reduce(|rest, first| self.call("and", vec![first, rest]));
            self.function(n, all.unwrap_or_else(|| self.name("True")))
        })
    }

    /// Constructors are ordered as they are defined, and values of the same constructor by their fields.
    fn compare(&self, c: &Comparison) -> ExprRef {
        self.of_two(|i, j, pairs| {
            let n = pairs.len();
            let result = if j < i {
                c.greater.clone()
            } else if j > i {
                c.less.clone()
            } else {
                let chain = |rest, (x, y)| self.call(c.chain, vec![self.call(c.name, vec![x, y]), rest]);
                pairs.into_iter().rev().fold(c.equal.clone(), chain)
            };
            self.function(n, result)
        })
    }

    // ---- json ----
    //
    // Named fields are an object, positional ones an array. A constructor without fields is a string ("Red"); with
    // two or more constructors, one with fields is {"C": fields}. The helpers are `#json-...` of the prelude.

    fn list(&self, items: Vec<ExprRef>) -> ExprRef {
        items.into_iter().rev().fold(self.name("Nil"), |rest, x| self.call("Cons", vec![x, rest]))
    }

    fn short_name(&self, i: usize) -> ExprRef {
        self.text(last_segment(&self.sum.ctors[i].name))
    }

    fn num(&self, n: usize) -> ExprRef {
        Expr::new(ExprKind::Lit(Literal::Num(n.to_string().into())), self.pos)
    }

    fn to_json(&self) -> ExprRef {
        let pair = |a, b| self.call("Pair", vec![a, b]);
        let field = |k: usize| self.call("to-json", vec![self.var(format!("#f{k}"))]);
        let arm = |(i, c): (usize, &Ctor)| {
            let n = c.types.len();
            if n == 0 {
                return self.call("#json-str", vec![self.short_name(i)]);
            }
            let fields = match &c.fields {
                Some(names) => {
                    let members = names.iter().enumerate().map(|(k, f)| pair(self.text(f.clone()), field(k)));
                    self.call("#json-obj", vec![self.list(members.collect())])
                }
                None => self.call("#json-arr", vec![self.list((0..n).map(field).collect())]),
            };
            let body = if self.ctors.len() == 1 {
                fields
            } else {
                self.call("#json-obj", vec![self.list(vec![pair(self.short_name(i), fields)])])
            };
            self.with_fields(n, "#f", 0, body)
        };
        let arms = self.ctors.iter().enumerate().map(arm).collect();
        lambda(vec![self.this.clone()], Expr::app(param(1, self.pos), arms, self.pos), self.pos)
    }

    /// `\name. body`
    fn function_of(&self, name: &str, body: ExprRef) -> ExprRef {
        self.function(1, Expr::bind(name.into(), param(1, self.pos), body, self.pos))
    }

    /// Goes on with the value of a decoder that succeeded, under a name.
    fn then(&self, result: ExprRef, name: &str, next: ExprRef) -> ExprRef {
        self.call("#json-then", vec![result, self.function_of(name, next)])
    }

    fn ctor(&self, i: usize) -> ExprRef {
        reference(self.sum.path.as_deref(), last_segment(&self.sum.ctors[i].name), self.pos)
    }

    /// Decodes the fields of constructor i from the value `source`.
    fn decode_fields(&self, source: ExprRef, i: usize) -> ExprRef {
        let c = &self.ctors[i];
        let n = c.types.len();
        let field = |k: usize| format!("#g{k}");
        let mut value = self.ctor(i);
        if n > 0 {
            value = Expr::app(value, (0..n).map(|k| self.var(field(k))).collect(), self.pos);
        }
        let mut body = self.call("Ok", vec![value]);
        match &c.fields {
            Some(names) => {
                for (k, f) in names.iter().enumerate().rev() {
                    let found = self.call("#json-key", vec![self.text(f.clone()), self.var("#m".into())]);
                    body = self.then(found, &field(k), body);
                }
                self.then(self.call("#json-object", vec![source]), "#m", body)
            }
            None => {
                for k in (0..n).rev() {
                    let found = self.call("#json-item", vec![self.num(k), self.var("#l".into())]);
                    body = self.then(found, &field(k), body);
                }
                self.then(self.call("#json-array", vec![self.num(n), source]), "#l", body)
            }
        }
    }

    fn of_json(&self) -> ExprRef {
        let json = self.var("#j".into());
        let names = self.list((0..self.ctors.len()).map(|i| self.short_name(i)).collect());
        // tries the constructors in turn
        let choose = |tag: ExprRef, decode: &dyn Fn(usize) -> ExprRef| {
            let unknown = self.call("#json-unknown", vec![tag.clone(), names.clone()]);
            (0..self.ctors.len()).rev().fold(unknown, |rest, i| {
                let is_it = self.call("=", vec![tag.clone(), self.short_name(i)]);
                self.call("#json-if", vec![is_it, decode(i), rest])
            })
        };
        let body = if self.ctors.iter().all(|c| c.types.is_empty()) {
            let decode = |i| self.call("Ok", vec![self.ctor(i)]);
            let chosen = choose(self.var("#s".into()), &decode);
            self.then(self.call("#json-string", vec![json]), "#s", chosen)
        } else if self.ctors.len() == 1 {
            self.decode_fields(json, 0)
        } else {
            let variant = self.var("#v".into());
            let decode = |i: usize| {
                if self.ctors[i].types.is_empty() {
                    return self.call("#json-none", vec![variant.clone(), self.call("Ok", vec![self.ctor(i)])]);
                }
                let payload = self.call("#json-payload", vec![variant.clone()]);
                let fields = self.then(payload, "#p", self.decode_fields(self.var("#p".into()), i));
                self.call("#json-at", vec![self.short_name(i), fields])
            };
            let chosen = choose(self.call("Pair.first", vec![variant.clone()]), &decode);
            self.then(self.call("#json-variant", vec![json]), "#v", chosen)
        };
        self.function_of("#j", body)
    }
}
