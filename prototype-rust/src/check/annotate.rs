//! Type expressions: annotations, type definitions, and the types `(has name...)`.

use super::core::{Core, CoreRef};
use super::names::*;
use super::state::*;
use super::tree::*;
use super::types::*;
use crate::nest;

/// A type name of a namespace of the program.
#[derive(Clone, Copy)]
pub enum NamedType {
    Known(TypeDef),
    Alias(AliasId),
}

/// An alias of the program, read when it is first used.
#[derive(Clone)]
pub struct Alias {
    pub params: usize,
    pub body: ExprRef,
    pub space: SpaceId,
    pub state: AliasState,
}

#[derive(Clone, Copy)]
pub enum AliasState {
    Unread,
    Reading,
    Read(TypeDef),
}

const NOT_AN_ARROW: &str = "`->` needs an argument type and a return type";

/// Which variables a type expression may have.
pub enum Context {
    /// type variables, new ones at this level
    Annotation(Level, TypeVars),
    /// the parameters `%1 ... %n`
    Definition(usize),
}

impl Checker {
    /// The type of a type expression.
    pub fn read_type(&mut self, e: &Expr, cx: &mut Context) -> Checked<TypeId> {
        self.read_applied(e, cx, false)
    }

    /// `partial`: a type name may have fewer arguments than its definition has parameters (after `@`).
    fn read_applied(&mut self, e: &Expr, cx: &mut Context, partial: bool) -> Checked<TypeId> {
        let _level = nest::level()?;
        let (f, args) = match &e.kind {
            ExprKind::Var(name) => return self.read_name(name, e.pos, cx, partial),
            ExprKind::App(f, args) => (f, args),
            _ => return invalid(e.pos),
        };
        let Some(name) = f.as_var() else { return invalid(e.pos) };
        match &**name {
            "#ann" if args.len() == 1 => self.read_applied(&args[0], cx, partial),
            "#has" => self.has_type(args, e.pos),
            "#row" => self.read_row(args, e.pos, cx),
            "->" => {
                let types = self.read_types(args, cx)?;
                match types.split_last() {
                    Some((result, params)) if !params.is_empty() => Ok(self.types.functions(params, *result)),
                    _ => fail("E0411", e.pos, NOT_AN_ARROW),
                }
            }
            "Sum" | "Fields" => fail("E0438", e.pos, format!("`{name}` is not a type that can be written")),
            _ if is_type_name(name) => {
                let args = self.read_types(args, cx)?;
                self.apply_type(name, &args, e.pos, partial)
            }
            _ if parameter_number(name).is_none() => {
                let mut t = self.type_var(name, f.pos, cx)?;
                for a in args {
                    let a = self.read_type(a, cx)?;
                    t = self.types.add(Type::App(t, a));
                }
                Ok(t)
            }
            _ => invalid(e.pos),
        }
    }

    fn read_types(&mut self, es: &[ExprRef], cx: &mut Context) -> Checked<Vec<TypeId>> {
        es.iter().map(|e| self.read_type(e, cx)).collect()
    }

    fn read_name(&mut self, name: &Name, pos: Pos, cx: &mut Context, partial: bool) -> Checked<TypeId> {
        if let Some(k) = parameter_number(name) {
            return match cx {
                Context::Definition(n) if k <= *n => Ok(self.types.add(Type::Param(k - 1))),
                Context::Definition(_) => fail("E0409", pos, format!("there is no argument for `{name}`")),
                Context::Annotation(..) => fail("E0430", pos, "a type parameter cannot be used here"),
            };
        }
        match &**name {
            "Sum" | "Fields" => fail("E0438", pos, format!("`{name}` is not a type that can be written")),
            "->" => fail("E0411", pos, NOT_AN_ARROW),
            _ if is_type_name(name) => self.apply_type(name, &[], pos, partial),
            _ => self.type_var(name, pos, cx),
        }
    }

    fn type_var(&mut self, name: &Name, pos: Pos, cx: &mut Context) -> Checked<TypeId> {
        let Context::Annotation(level, vars) = cx else {
            return fail("E0412", pos, format!("the type variable `{name}` cannot be used here"));
        };
        if &**name == "_" {
            return Ok(self.types.fresh(*level));
        }
        if let Some((_, v)) = vars.named.iter().rev().find(|(n, _)| n == name) {
            return Ok(*v);
        }
        let v = self.types.fresh_named(*level, Some(name.clone()));
        vars.named.push((name.clone(), v));
        Ok(v)
    }

    /// `{(Fail e) Io ..r}`: the effects and the tail.
    fn read_row(&mut self, items: &[ExprRef], pos: Pos, cx: &mut Context) -> Checked<TypeId> {
        let _level = nest::level()?;
        let Some((tail, effects)) = items.split_last() else { return invalid(pos) };
        let tail = match tail.as_var() {
            Some(n) if &**n == "#closed" => self.types.add(Type::EmptyRow),
            _ => self.read_type(tail, cx)?,
        };
        let mut labels = Vec::new();
        let mut decls: Vec<DeclId> = Vec::new();
        for item in effects {
            let (name, args): (_, &[ExprRef]) = match &item.kind {
                ExprKind::Var(n) => (n, &[]),
                ExprKind::App(f, args) if f.as_var().is_some() => (f.as_var().expect("a name"), args),
                _ => return fail("E0534", item.pos, "write an effect name in an effect row"),
            };
            let decl = match self.type_named(name, item.pos)? {
                Some(TypeDef::Decl(d)) if self.effects.contains(&d) => d,
                // `Io` alone is the alias `Io a`; in a row it is the effect
                Some(TypeDef::Alias(..)) if &**name == "Io" || &**name == "#prelude.Io" => self.builtin.io,
                Some(_) => return fail("E0535", item.pos, format!("`{name}` is a type, not an effect (an effect row holds effects such as `Io` and `Fail e`)")),
                None => return fail("E0536", item.pos, format!("the effect `{name}` is not defined")),
            };
            let arity = self.types.decls[decl].arity;
            if args.len() != arity {
                return fail("E0537", item.pos, format!("the effect `{name}` takes {arity} arguments ({} given)", args.len()));
            }
            let args = self.read_types(args, cx)?;
            labels.push(self.types.con(decl, &args));
            decls.push(decl);
        }
        if let Some((_, twice)) = decls.iter().enumerate().find(|(i, d)| decls[i + 1..].contains(d)) {
            let name = &self.types.decls[*twice].name;
            return fail("E0538", pos, format!("the effect `{name}` appears twice in an effect row"));
        }
        Ok(self.types.row(&labels, tail))
    }

    /// What a type name refers to.
    pub fn type_named(&mut self, name: &str, pos: Pos) -> Checked<Option<TypeDef>> {
        let _level = nest::level()?;
        if let Some(n) = after(PRELUDE, name) {
            return Ok(self.type_names.get(n).copied());
        }
        if let Some(space) = self.space {
            match self.lookup_at(|s, n| s.types.get(n).copied(), space, name, pos)?.map(|f| f.item) {
                Some(NamedType::Known(d)) => return Ok(Some(d)),
                Some(NamedType::Alias(a)) => return self.read_alias(name, a, pos).map(Some),
                None if after(ROOT, name).is_some() => return Ok(None),
                None => (),
            }
        }
        Ok(self.type_names.get(name).copied())
    }

    pub fn read_alias(&mut self, name: &str, id: AliasId, pos: Pos) -> Checked<TypeDef> {
        let _level = nest::level()?;
        let alias = self.aliases[id].clone();
        match alias.state {
            AliasState::Read(d) => Ok(d),
            AliasState::Reading => fail("E0405", pos, format!("the alias `{name}` contains itself; define recursive types with `Sum`")),
            AliasState::Unread => {
                self.aliases[id].state = AliasState::Reading;
                let around = self.space.replace(alias.space);
                let body = self.read_type(&alias.body, &mut Context::Definition(alias.params));
                self.space = around;
                let d = TypeDef::Alias(alias.params, body?);
                self.aliases[id].state = AliasState::Read(d);
                Ok(d)
            }
        }
    }

    fn apply_type(&mut self, name: &str, args: &[TypeId], pos: Pos, partial: bool) -> Checked<TypeId> {
        match self.type_named(name, pos)? {
            None => fail("E0406", pos, format!("the type `{}` is not defined{}", from_root(name), self.similar_type(name))),
            Some(TypeDef::Decl(d)) => {
                let Decl { name, arity, .. } = self.types.decls[d].clone();
                if self.effects.contains(&d) {
                    return fail("E0532", pos, format!("`{name}` is an effect, not a type (write it in the effect row of `Eff`, like `Eff {{{name}}} a`)"));
                }
                if args.len() != arity && !(partial && args.len() < arity) {
                    return fail("E0407", pos, format!("the type `{name}` takes {arity} arguments ({} given)", args.len()));
                }
                if d == self.builtin.eff && !args.is_empty() {
                    match self.types.view(args[0]) {
                        Type::Row(..) | Type::EmptyRow | Type::Var(_) | Type::Rigid(_) => (),
                        _ => return fail("E0533", pos, "the first argument of `Eff` is an effect row, like `{Io}` or `{(Fail e) ..r}`"),
                    }
                }
                Ok(self.types.con(d, args))
            }
            Some(TypeDef::Alias(n, _)) if n != args.len() => {
                fail("E0407", pos, format!("the type `{name}` takes {n} arguments ({} given)", args.len()))
            }
            Some(TypeDef::Alias(_, body)) => Ok(self.types.apply_params(body, args)),
        }
    }

    // ---- where types are written ----

    /// An annotation of a top-level name: its type variables are generalized.
    pub fn annotation(&mut self, e: &Expr) -> Checked<TypeId> {
        self.read_type(e, &mut Context::Annotation(Level::GENERIC, TypeVars::default()))
    }

    /// The declaration of a name with implementations: an annotation with holes.
    pub fn declaration(&mut self, e: &Expr, pos: Pos) -> Checked<TypeId> {
        let t = self.annotation(e)?;
        if self.types.holes(t).is_empty() {
            return fail("E0471", pos, "a declaration of a name with per-type implementations needs a hole like `_a`");
        }
        Ok(t)
    }

    /// An annotation inside a definition, which shares its type variables with the others there.
    pub fn local_annotation(&mut self, e: &Expr) -> Checked<TypeId> {
        self.in_definition(e, false)
    }

    /// The type after `@` in an expression.
    pub fn type_after_at(&mut self, e: &Expr) -> Checked<TypeId> {
        not_a_variable(e)?;
        self.in_definition(e, true)
    }

    fn in_definition(&mut self, e: &Expr, partial: bool) -> Checked<TypeId> {
        let vars = std::mem::take(&mut self.current.type_vars);
        let mut cx = Context::Annotation(Level::DEFINITION, vars);
        let t = self.read_applied(e, &mut cx, partial);
        if let Context::Annotation(_, vars) = cx {
            self.current.type_vars = vars;
        }
        t
    }

    /// The type of the implementation `name @T`: the declaration with its holes replaced by the types after `@`.
    pub fn implementation_type(&mut self, group: GroupId, ty: &ExprRef, pos: Pos) -> Checked<TypeId> {
        let written = match ty.args_of("#ats") {
            Some(ts) => ts,
            None => std::slice::from_ref(ty),
        };
        written.iter().try_for_each(|t| not_a_variable(t))?;
        let mut cx = Context::Annotation(Level::GENERIC, TypeVars::default());
        let types = written.iter().map(|t| self.read_applied(t, &mut cx, true)).collect::<Checked<Vec<_>>>()?;
        let declared = self.groups[group].ty;
        let holes = self.types.holes(declared);
        if holes.len() != types.len() {
            let (name, n) = (&self.groups[group].name, holes.len());
            let example = with_types_after_at(last_part(name), n);
            return fail("E0563", pos, format!("the declaration of `{name}` has {n} kinds of holes, so its implementation is written with {n} types after `@` (`{example}: ...`)"));
        }
        let pairs: Vec<_> = holes.into_iter().zip(types).collect();
        for (hole, t) in &pairs {
            let fits = self.trial(|c| {
                let place = c.instantiate_type(declared).var(*hole).expect("a hole of the declaration");
                let t = c.instantiate_type(*t).ty;
                c.types.unify(place, t).is_ok()
            });
            if !fits {
                let (t, name) = (self.types.show(*t), &self.groups[group].name);
                return fail("E0428", pos, format!("the type `{t}` does not fit the hole of `{name}`"));
            }
        }
        Ok(self.types.substitute(declared, &pairs))
    }

    /// The type of a built-in, with new variables.
    pub fn builtin_type(&mut self, name: &str) -> Checked<Option<TypeId>> {
        let Some(generic) = self.generic_builtin_type(name)? else { return Ok(None) };
        Ok(Some(self.instantiate_type(generic).ty))
    }

    /// Reads the types of all built-ins.
    pub fn read_builtin_types(&mut self) -> Checked<()> {
        let names: Vec<_> = self.builtins.keys().cloned().collect();
        names.iter().try_for_each(|n| self.generic_builtin_type(n).map(|_| ()))
    }

    fn generic_builtin_type(&mut self, name: &str) -> Checked<Option<TypeId>> {
        let written = match self.builtins.get(name).map(|b| &b.ty) {
            None => return Ok(None),
            Some(BuiltinType::Read(t)) => return Ok(Some(*t)),
            Some(BuiltinType::Written(ty)) => ty.clone(),
        };
        let around = self.space.take();
        let t = self.annotation(&written);
        self.space = around;
        let t = t?;
        if let Some(b) = self.builtins.get_mut(name) {
            b.ty = BuiltinType::Read(t);
        }
        Ok(Some(t))
    }

    // ---- type definitions ----

    /// A type of the prelude.
    pub fn define_type(&mut self, name: &Name, value: &ExprRef) -> Checked<()> {
        let (params, body) = type_params(value);
        if !is_sum(&body) {
            let t = self.read_type(&body, &mut Context::Definition(params))?;
            self.type_names.insert(name.clone(), TypeDef::Alias(params, t));
            return Ok(());
        }
        let d = self.new_decl(name.clone(), params, true);
        self.type_names.insert(name.clone(), TypeDef::Decl(d));
        self.define_ctors(d, params, &body)
    }

    pub fn new_decl(&mut self, name: Name, arity: usize, is_sum: bool) -> DeclId {
        self.types.decls.add(Decl { name, arity, is_sum, ctors: Vec::new() })
    }

    pub fn new_effect(&mut self, name: Name, arity: usize) -> TypeDef {
        let d = self.new_decl(name, arity, false);
        self.effects.insert(d);
        TypeDef::Decl(d)
    }

    /// Reads the fields of `Sum (Fields a b) ...`.
    pub fn define_ctors(&mut self, d: DeclId, params: usize, body: &Expr) -> Checked<()> {
        let mut ctors = Vec::new();
        for c in body.args_of("Sum").unwrap_or_default() {
            let fields = match c.args_of("Fields") {
                Some(fields) => fields,
                None if c.as_var().is_some_and(|n| &**n == "Fields") => &[],
                None => return fail("E0439", c.pos, "invalid constructor"),
            };
            ctors.push(self.read_types(fields, &mut Context::Definition(params))?);
        }
        self.types.decls[d].ctors = ctors;
        Ok(())
    }

    // ---- (has name...): a value of any type with these implementations ----

    pub fn is_has_type(&self, d: DeclId) -> bool {
        self.has_types.iter().any(|(h, _)| *h == d)
    }

    pub fn has_groups(&self, d: DeclId) -> Vec<GroupId> {
        self.has_types.iter().find(|(h, _)| *h == d).map(|(_, gs)| gs.clone()).unwrap_or_default()
    }

    /// Whether a type has a type `(has ...)` inside.
    pub fn has_inside(&mut self, t: TypeId) -> bool {
        !self.has_types.is_empty() && self.has_inside_of(t, &mut Default::default())
    }

    fn has_inside_of(&mut self, t: TypeId, seen: &mut std::collections::HashSet<TypeId>) -> bool {
        let Some(_level) = nest::enter() else { return false };
        let t = self.types.prune(t);
        match self.types.view(t) {
            Type::Con(d, args) if args.is_empty() => self.is_has_type(d),
            node => seen.insert(t) && node.parts().into_iter().any(|p| self.has_inside_of(p, seen)),
        }
    }

    /// The type `(has a b)`. The same names give the same type. It has the implementations it names itself, where
    /// the declaration allows it: they call the implementation packed in the value.
    fn has_type(&mut self, items: &[ExprRef], pos: Pos) -> Checked<TypeId> {
        let mut groups = Vec::new();
        for item in items {
            let pos = item.pos;
            let Some(name) = item.as_var() else {
                return fail("E0555", pos, "write names after `has`, such as `(has inspect display)`");
            };
            let group = self.group_named(name);
            let name = shown(name);
            let Some(g) = group else {
                return fail("E0556", pos, format!("`(has {name})`: `{name}` is not a name with per-type implementations"));
            };
            if groups.contains(&g) {
                return fail("E0557", pos, format!("`{name}` is written twice in `(has ...)`"));
            }
            let declared = self.groups[g].ty;
            if self.types.holes(declared).len() > 1 {
                let ty = self.types.show(declared);
                return fail("E0567", pos, format!("`{name}` cannot be listed in `(has ...)`: its declaration `{ty}` has two or more kinds of holes (A58)"));
            }
            if self.hole_argument(g).is_none() {
                let ty = self.types.show(declared);
                return fail("E0558", pos, format!("`{name}` cannot be listed in `(has ...)`: the hole of its declaration `{ty}` must be one whole argument, and must not be in the result or another argument"));
            }
            groups.push(g);
        }
        groups.sort_by_key(|g| self.groups[*g].name.clone());
        if let Some((d, _)) = self.has_types.iter().find(|(_, gs)| *gs == groups) {
            return Ok(self.types.con(*d, &[]));
        }
        let names: Vec<_> = groups.iter().map(|g| &*self.groups[*g].name).collect();
        let name: Name = format!("(has {})", names.join(" ")).into();
        let d = self.new_decl(name.clone(), 0, false);
        self.has_types.push((d, groups.clone()));
        let this = self.types.con(d, &[]);
        for (i, g) in groups.into_iter().enumerate() {
            if let Some(place) = self.hole_argument(g) {
                self.add_has_implementation(g, i, &name, this, place, pos);
            }
        }
        Ok(this)
    }

    /// The implementation of group `g` (number `i` of the type) for the type `this` itself.
    fn add_has_implementation(
        &mut self,
        g: GroupId,
        i: usize,
        name: &str,
        this: TypeId,
        place: HoleArgument,
        pos: Pos,
    ) {
        let ty = self.types.substitute(self.groups[g].ty, &[(place.hole, this)]);
        let slot = self.slots.add(format!("{} @{name}", self.groups[g].name));
        let params: Vec<_> = (0..place.count).map(|_| self.new_local()).collect();
        let get = |field: usize| -> CoreRef {
            let value = Core::Local(params[place.index], pos).into();
            Core::prim(format!("#has-get:{field}"), vec![value], pos)
        };
        let args = params.iter().enumerate();
        let args = args.map(|(j, p)| if j == place.index { get(0) } else { Core::Local(*p, pos).into() }).collect();
        let body = Core::App(get(i + 1), args, pos);
        self.slots.code.insert(slot.clone(), Core::Lam(params, body.into()).into());
        self.new_implementation(g, ty, slot);
    }

    /// Where the hole of a declaration is a whole argument and occurs nowhere else.
    fn hole_argument(&mut self, g: GroupId) -> Option<HoleArgument> {
        let declared = self.groups[g].ty;
        let [hole] = self.types.holes(declared)[..] else { return None };
        let (params, result) = self.types.split_function(declared);
        let index = params.iter().position(|p| self.types.prune(*p) == hole)?;
        let others = params.iter().enumerate().filter(|(i, _)| *i != index).map(|(_, p)| *p);
        let elsewhere = others.chain([result]).any(|t| self.types.free_vars(t).contains(&hole));
        (!elsewhere).then_some(HoleArgument { hole, index, count: params.len() })
    }
}

struct HoleArgument {
    hole: TypeId,
    index: usize,
    count: usize,
}

fn not_a_variable(ty: &Expr) -> Checked<()> {
    let head = match &ty.kind {
        ExprKind::App(f, _) => f,
        _ => ty,
    };
    match head.as_var() {
        Some(n) if !is_type_name(n) => {
            fail("E0424", head.pos, format!("`@` takes a type, not the type variable `{n}`"))
        }
        _ => Ok(()),
    }
}

fn invalid<T>(pos: Pos) -> Checked<T> {
    fail("E0413", pos, "invalid type expression")
}

/// `name @T1 @T2`, for the errors about a name with several kinds of holes.
pub fn with_types_after_at(name: &str, holes: usize) -> String {
    let types: Vec<_> = (1..=holes).map(|i| format!("@T{i}")).collect();
    format!("{name} {}", types.join(" "))
}

/// The number of parameters and the body of a type definition.
pub fn type_params(value: &ExprRef) -> (usize, ExprRef) {
    match &value.kind {
        ExprKind::Lambda(params, body) => (params.len(), body.clone()),
        _ => (0, value.clone()),
    }
}

pub fn is_sum(body: &Expr) -> bool {
    body.args_of("Sum").is_some() || body.as_var().is_some_and(|n| &**n == "Sum")
}
