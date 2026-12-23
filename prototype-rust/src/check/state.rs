//! The state of the checker, and what every part of it uses: schemes, scopes and placeholders.

use super::arena::{ids, Arena, Id};
use super::core::{Core, CoreRef, HoleId, LocalId};
use super::names::Space;
use super::tree::{ExprRef, Extern, Pos, SumType};
use super::types::*;
use crate::diag::{Error, Kind, Warning};
use crate::nest;
use std::collections::{HashMap, HashSet};
use std::fmt::Display;
use std::rc::Rc;

pub type Checked<T> = Result<T, Error>;

pub fn fail<T>(code: &'static str, pos: Pos, msg: impl Into<String>) -> Checked<T> {
    Err(Error::new(Kind::Type, code, pos, msg))
}

ids! {
    /// a name with an implementation for each type
    GroupId,
    /// an implementation
    ImplId,
    /// a use of such a name, whose implementation is chosen later
    PlaceholderId,
    /// the dictionary arguments of a definition
    DictsId,
    /// a definition without annotation that is being checked
    OwnId,
    /// an annotated definition that is being checked
    TentativeId,
    /// a namespace of the program
    SpaceId,
    /// an alias of a type
    AliasId,
}

/// An implementation that a type needs: the group, and its type there.
pub type Need = (GroupId, TypeId);

/// A type scheme: its generalized variables are at `Level::GENERIC`.
#[derive(Clone, Debug)]
pub struct Scheme {
    pub ty: TypeId,
    pub needs: Vec<Need>,
}

/// A scheme whose generalized variables are replaced by new ones.
pub struct Instance {
    pub ty: TypeId,
    pub needs: Vec<Need>,
    /// generalized variable, new variable; in the order they appear
    pub vars: Vec<(TypeId, TypeId)>,
}

impl Instance {
    pub fn var(&self, generic: TypeId) -> Option<TypeId> {
        self.vars.iter().find(|(g, _)| *g == generic).map(|(_, v)| *v)
    }
}

/// A checked definition.
#[derive(Debug)]
pub struct Def {
    pub name: Name,
    pub slot: Name,
    pub scheme: Scheme,
}

/// What the name of a value refers to.
#[derive(Clone)]
pub enum Entry {
    Def(Rc<Def>),
    /// a definition without annotation, inside itself (or inside its group)
    Own(OwnId),
    Group(GroupId),
    /// an annotated definition, inside itself: the implementations it needs are not known yet
    Tentative(TentativeId),
    /// an annotated definition that is not checked yet
    Annotated(Rc<Scheme>),
    /// a definition without annotation that is not checked yet
    Undecided,
}

#[derive(Clone)]
pub struct Group {
    /// the full name
    pub name: Name,
    /// the namespace that declares it; None in the prelude
    pub space: Option<SpaceId>,
    /// the declaration, with holes
    pub ty: TypeId,
    pub impls: Vec<ImplId>,
}

/// How far the choice of the implementations inside an implementation has come.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ImplState {
    Pending,
    Solving,
    Done,
}

#[derive(Clone)]
pub struct Implementation {
    pub slot: Name,
    pub scheme: Scheme,
    /// the generalized variables of its type, and the rigid ones that stand for them in its body
    pub generics: Vec<TypeId>,
    pub rigids: Vec<TypeId>,
    pub state: ImplState,
    pub body: Option<CoreRef>,
    pub pending: Vec<PlaceholderId>,
    pub self_uses: Vec<PlaceholderId>,
    pub dicts: Option<DictsId>,
}

impl Implementation {
    /// An implementation of the prelude, whose code is known.
    pub fn done(slot: Name, scheme: Scheme) -> Self {
        Implementation {
            slot,
            scheme,
            generics: Vec::new(),
            rigids: Vec::new(),
            state: ImplState::Done,
            body: None,
            pending: Vec::new(),
            self_uses: Vec::new(),
            dicts: None,
        }
    }
}

/// A use of a name with implementations, or of a definition that is being checked. The hole in the code is filled
/// with the implementation (or a dictionary argument) at the end of the definition.
#[derive(Clone)]
pub struct Placeholder {
    pub hole: HoleId,
    pub group: Option<GroupId>,
    pub ty: TypeId,
    pub dicts: DictsId,
    pub pos: Pos,
    /// how many implementations needed this one
    pub depth: usize,
    pub is_self: bool,
    /// the value that is packed in a type `(has ...)` with this implementation, for the error if there is none
    pub packing: Option<Packing>,
}

/// A value of the type `value` becomes one of the type `has`.
#[derive(Clone, Copy)]
pub struct Packing {
    pub has: DeclId,
    pub value: TypeId,
}

#[derive(Clone)]
pub struct Own {
    pub ty: TypeId,
    pub uses: Vec<PlaceholderId>,
}

#[derive(Clone)]
pub struct Tentative {
    pub group: GroupId,
    pub uses: Vec<PlaceholderId>,
}

#[derive(Clone)]
pub struct Binding {
    pub name: Name,
    pub ty: TypeId,
    pub id: LocalId,
}

/// A part of the scope inside a definition.
#[derive(Clone)]
pub enum Frame {
    /// `%1 %2 ...`
    Lambda(Vec<(TypeId, LocalId)>),
    /// `#s1 #s2 ...`
    CaseLambda(Vec<(TypeId, LocalId)>),
    Bindings(Vec<Binding>),
}

/// The type variables written in the annotations of a definition.
#[derive(Clone, Default)]
pub struct TypeVars {
    pub named: Vec<(Name, TypeId)>,
}

/// What is known only while a definition is checked.
#[derive(Clone)]
pub struct Current {
    pub level: Level,
    pub scope: Vec<Frame>,
    /// how many frames bind a name
    pub bound: HashMap<Name, usize>,
    pub type_vars: TypeVars,
    pub dicts: DictsId,
    /// the uses whose implementations are not chosen yet
    pub pending: Vec<PlaceholderId>,
    /// the applications whose heads have no known type yet
    pub applications: Vec<super::infer::PendingApp>,
    /// bindings on a cycle: position, name, right side
    pub cycles: Vec<(Pos, Name, ExprRef)>,
    pub do_binds: Vec<super::late::DoBind>,
    pub coercions: Vec<super::late::Coercion>,
}

/// The built-in types.
#[derive(Clone, Copy)]
pub struct BuiltinTypes {
    pub num: DeclId,
    pub float: DeclId,
    pub text: DeclId,
    pub bytes: DeclId,
    pub array: DeclId,
    pub map: DeclId,
    pub eff: DeclId,
    pub io: DeclId,
}

/// What a type name stands for.
#[derive(Clone, Copy)]
pub enum TypeDef {
    Decl(DeclId),
    /// an alias with its number of parameters
    Alias(usize, TypeId),
}

/// A built-in.
#[derive(Clone)]
pub struct BuiltinValue {
    /// an operation of `Io` that a handler can handle
    pub is_io: bool,
    pub ty: BuiltinType,
}

/// The type of a built-in, which is read when it is first used.
#[derive(Clone)]
pub enum BuiltinType {
    Written(ExprRef),
    Read(TypeId),
}

/// A constructor: its type and its number there.
#[derive(Clone)]
pub struct CtorRef {
    pub sum: Rc<SumType>,
    pub index: usize,
}

/// The code of each global slot, in the order the slots were made.
#[derive(Clone, Default)]
pub struct Slots {
    pub order: Vec<Name>,
    pub code: HashMap<Name, CoreRef>,
    used: HashSet<Name>,
    /// the last number that was added to a name
    pub counter: usize,
}

impl Slots {
    /// The slots of the prelude, without their code.
    pub fn with_names(order: Vec<Name>, counter: usize) -> Self {
        Slots { code: HashMap::new(), used: order.iter().cloned().collect(), order, counter }
    }

    /// A new slot. If the name is taken, it gets a number.
    pub fn add(&mut self, name: String) -> Name {
        let slot: Name = if self.used.contains(&*name) {
            self.counter += 1;
            format!("{name}#{}", self.counter).into()
        } else {
            name.into()
        };
        self.used.insert(slot.clone());
        self.order.push(slot.clone());
        slot
    }
}

#[derive(Clone)]
pub struct Checker {
    pub types: Types,
    pub builtin: BuiltinTypes,

    // ---- names ----
    /// the values and the types of the prelude
    pub values: HashMap<Name, Entry>,
    pub type_names: HashMap<Name, TypeDef>,
    pub spaces: Arena<SpaceId, Space>,
    pub root: SpaceId,
    /// the namespace being checked; None in the prelude
    pub space: Option<SpaceId>,
    pub aliases: Arena<AliasId, super::annotate::Alias>,
    pub effects: HashSet<DeclId>,
    /// the namespaces of the types of the program
    pub decl_spaces: HashMap<DeclId, SpaceId>,

    // ---- from the trees ----
    pub sources: Vec<Name>,
    pub sums: Vec<Rc<SumType>>,
    pub ctors: HashMap<Name, CtorRef>,
    pub operations: HashSet<Name>,
    pub uncommon_fields: HashSet<Name>,
    pub builtins: HashMap<Name, BuiltinValue>,
    pub externs: Vec<Extern>,
    /// the declarations with `extern` that are checked
    pub extern_code: HashMap<usize, super::infer::Typed>,
    /// how their values are passed
    pub signatures: HashMap<usize, super::external::Passing>,
    pub modules: super::external::Modules,

    // ---- implementations ----
    pub groups: Arena<GroupId, Group>,
    pub impls: Arena<ImplId, Implementation>,
    pub placeholders: Arena<PlaceholderId, Placeholder>,
    pub own: Arena<OwnId, Own>,
    pub tentative: Arena<TentativeId, Tentative>,
    /// the types `(has name...)` and their groups
    pub has_types: Vec<(DeclId, Vec<GroupId>)>,

    // ---- code ----
    pub slots: Slots,
    pub holes: Arena<HoleId, Option<CoreRef>>,
    pub dicts: Arena<DictsId, Vec<LocalId>>,
    /// the number of the last variable
    pub locals: usize,
    /// for the names that expansion makes
    pub expansions: usize,

    pub current: Current,

    // ---- messages ----
    /// whether the prelude is being checked, which gives no warnings
    pub in_prelude: bool,
    pub warnings: Vec<Warning>,
    /// the namespace, the name, and the description of what is deprecated
    pub deprecated: HashMap<(SpaceId, Name), Name>,
}

impl Checker {
    pub fn new() -> Self {
        let mut types = Types::default();
        let mut type_names = HashMap::new();
        let mut builtin = |name: &str, arity: usize| {
            let d = types.decls.add(Decl { name: name.into(), arity, is_sum: false, ctors: Vec::new() });
            type_names.insert(name.into(), TypeDef::Decl(d));
            d
        };
        for name in ["Type", "Regex", "Seed"] {
            builtin(name, 0);
        }
        builtin("Set", 1);
        let builtin = BuiltinTypes {
            num: builtin("Num", 0),
            float: builtin("Float", 0),
            text: builtin("Text", 0),
            bytes: builtin("Bytes", 0),
            array: builtin("Array", 1),
            map: builtin("Map", 2),
            eff: builtin("Eff", 2),
            io: builtin("Io", 0),
        };
        // Io a = Eff {Io} a
        let io_effect = types.con(builtin.io, &[]);
        let closed = types.add(Type::EmptyRow);
        let row = types.row(&[io_effect], closed);
        let result = types.add(Type::Param(0));
        let io = types.con(builtin.eff, &[row, result]);
        type_names.insert("Io".into(), TypeDef::Alias(1, io));

        let mut spaces = Arena::new();
        let root = spaces.add(Space::new(Vec::new(), None));
        let mut dicts = Arena::new();
        let current = Current {
            level: Level::TOP,
            scope: Vec::new(),
            bound: HashMap::new(),
            type_vars: TypeVars::default(),
            dicts: dicts.add(Vec::new()),
            pending: Vec::new(),
            applications: Vec::new(),
            cycles: Vec::new(),
            do_binds: Vec::new(),
            coercions: Vec::new(),
        };
        Checker {
            types,
            builtin,
            values: HashMap::new(),
            type_names,
            spaces,
            root,
            space: None,
            aliases: Arena::new(),
            effects: HashSet::from([builtin.io]),
            sources: Vec::new(),
            sums: Vec::new(),
            ctors: HashMap::new(),
            operations: HashSet::new(),
            uncommon_fields: HashSet::new(),
            builtins: HashMap::new(),
            externs: Vec::new(),
            extern_code: HashMap::new(),
            signatures: HashMap::new(),
            modules: super::external::Modules::default(),
            decl_spaces: HashMap::new(),
            groups: Arena::new(),
            impls: Arena::new(),
            placeholders: Arena::new(),
            own: Arena::new(),
            tentative: Arena::new(),
            has_types: Vec::new(),
            slots: Slots::default(),
            holes: Arena::new(),
            dicts,
            locals: 0,
            expansions: 0,
            current,
            in_prelude: true,
            warnings: Vec::new(),
            deprecated: HashMap::new(),
        }
    }

    // ---- definitions ----

    /// Begins the check of a definition, an implementation or a group of definitions that use each other.
    pub fn begin_definition(&mut self) {
        self.current.dicts = self.dicts.add(Vec::new());
        self.reset_scope();
        self.current.level = Level::DEFINITION;
        self.current.pending.clear();
        self.current.applications.clear();
        self.current.type_vars = TypeVars::default();
    }

    pub fn end_definition(&mut self) {
        self.types.commit();
        self.reset_scope();
        self.current.level = Level::TOP;
        self.current.pending.clear();
    }

    fn reset_scope(&mut self) {
        self.current.scope.clear();
        self.current.bound.clear();
    }

    // ---- scope ----

    pub fn push_bindings(&mut self, bindings: Vec<Binding>) {
        for b in &bindings {
            *self.current.bound.entry(b.name.clone()).or_insert(0) += 1;
        }
        self.current.scope.push(Frame::Bindings(bindings));
    }

    pub fn pop_bindings(&mut self) {
        let Some(Frame::Bindings(bindings)) = self.current.scope.pop() else { unreachable!("not a frame of bindings") };
        for b in bindings {
            if let Some(n) = self.current.bound.get_mut(&b.name) {
                *n -= 1;
                if *n == 0 {
                    self.current.bound.remove(&b.name);
                }
            }
        }
    }

    pub fn is_local(&self, name: &str) -> bool {
        self.current.bound.contains_key(name)
    }

    /// How many lambdas and groups of bindings are around the current place.
    pub fn scope_depth(&self) -> usize {
        self.current.scope.len()
    }

    // ---- code ----

    pub fn new_local(&mut self) -> LocalId {
        self.locals += 1;
        LocalId::from_index(self.locals)
    }

    pub fn new_hole(&mut self) -> HoleId {
        self.holes.add(None)
    }

    pub fn fill(&mut self, hole: HoleId, code: CoreRef) {
        self.holes[hole] = Some(code);
    }

    /// The local variable of dictionary argument `i` (from 0) of a definition.
    pub fn dictionary(&mut self, dicts: DictsId, i: usize) -> LocalId {
        while self.dicts[dicts].len() <= i {
            let id = self.new_local();
            self.dicts[dicts].push(id);
        }
        self.dicts[dicts][i]
    }

    /// The code of a definition that takes `n` dictionary arguments.
    pub fn with_dictionaries(&mut self, n: usize, body: CoreRef, dicts: DictsId) -> CoreRef {
        if n == 0 {
            return body;
        }
        let params = (0..n).map(|i| self.dictionary(dicts, i)).collect();
        Core::Lam(params, body).into()
    }

    /// The uses of a definition inside itself pass on its own dictionary arguments.
    pub fn fill_self_uses(&mut self, uses: &[PlaceholderId], slot: &Name, n: usize) {
        for u in uses {
            let Placeholder { hole, dicts, pos, .. } = self.placeholders[*u];
            let args = (0..n).map(|i| Core::Local(self.dictionary(dicts, i), pos).into()).collect();
            self.fill(hole, Core::apply(Core::Global(slot.clone(), pos), args, pos));
        }
    }

    // ---- placeholders ----

    pub fn new_placeholder(&mut self, group: Option<GroupId>, ty: TypeId, pos: Pos, depth: usize) -> PlaceholderId {
        let hole = self.new_hole();
        let dicts = self.current.dicts;
        self.placeholders.add(Placeholder { hole, group, ty, dicts, pos, depth, is_self: false, packing: None })
    }

    /// A use of a name with implementations: which one is chosen at the end of the definition.
    pub fn use_group(&mut self, group: GroupId, ty: TypeId, pos: Pos) -> PlaceholderId {
        let p = self.new_placeholder(Some(group), ty, pos, 0);
        self.current.pending.push(p);
        p
    }

    pub fn hole_of(&self, p: PlaceholderId) -> CoreRef {
        Core::Hole(self.placeholders[p].hole).into()
    }

    // ---- schemes ----

    /// Replaces the generalized variables of a scheme by new variables of the given level.
    pub fn instantiate(&mut self, level: Level, scheme: &Scheme) -> Instance {
        let mut vars: Vec<(TypeId, TypeId)> = Vec::new();
        let mut renew = |types: &mut Types, v: TypeId| {
            if !types.is_generic(v) {
                return None;
            }
            if let Some((_, new)) = vars.iter().find(|(g, _)| *g == v) {
                return Some(*new);
            }
            let new = types.fresh_named(level, types.hint_of(v));
            vars.push((v, new));
            Some(new)
        };
        let ty = self.types.copy(scheme.ty, &mut renew);
        let needs = scheme.needs.iter().map(|(g, t)| (*g, self.types.copy(*t, &mut renew))).collect();
        Instance { ty, needs, vars }
    }

    /// `instantiate` for a type that needs no implementations, at the current level.
    pub fn instantiate_type(&mut self, ty: TypeId) -> Instance {
        self.instantiate(self.current.level, &Scheme { ty, needs: Vec::new() })
    }

    // ---- effect rows ----

    /// A computation with fewer effects can be used where more are allowed: a closed row in the result of a function
    /// gets a variable as its tail. (In a parameter the direction is reversed, so rows there stay closed.)
    pub fn open_rows(&mut self, t: TypeId) -> TypeId {
        self.open_rows_at(true, t)
    }

    fn open_rows_at(&mut self, is_result: bool, t: TypeId) -> TypeId {
        let Some(_level) = nest::enter() else { return t };
        let t = self.types.prune(t);
        match self.types.view(t) {
            Type::Fun(a, b) => {
                let a = self.open_rows_at(!is_result, a);
                let b = self.open_rows_at(is_result, b);
                self.types.fun(a, b)
            }
            Type::Con(d, args) if d == self.builtin.eff && args.len() == 2 => {
                let row = if is_result { self.open_row(args[0]) } else { args[0] };
                let result = self.open_rows_at(is_result, args[1]);
                self.types.con(d, &[row, result])
            }
            _ => t,
        }
    }

    fn open_row(&mut self, row: TypeId) -> TypeId {
        let (effects, mut tail) = self.types.split_row(row);
        if matches!(self.types.view(tail), Type::EmptyRow) {
            tail = self.types.fresh_named(self.current.level, Some("r".into()));
        }
        self.types.row(&effects, tail)
    }

    /// The inverse of `open_rows`, before generalization: a tail that `open_rows` would add, and that occurs nowhere
    /// else in the types, is closed again.
    pub fn close_rows(&mut self, ts: &[TypeId]) {
        let mut once = HashMap::new();
        let (mut seen, mut seen_again) = (HashSet::new(), HashSet::new());
        for t in ts {
            self.count_vars(*t, &mut once, &mut seen, &mut seen_again);
        }
        for t in ts {
            self.close_rows_at(true, *t, &once);
        }
    }

    /// Whether each variable occurs once. The variables of a node that is used twice occur twice.
    fn count_vars(
        &mut self,
        t: TypeId,
        once: &mut HashMap<TypeId, bool>,
        seen: &mut HashSet<TypeId>,
        seen_again: &mut HashSet<TypeId>,
    ) {
        let Some(_level) = nest::enter() else { return };
        let t = self.types.prune(t);
        let node = self.types.view(t);
        if matches!(node, Type::Var(_)) {
            once.entry(t).and_modify(|o| *o = false).or_insert(true);
        } else if node.is_composite() && (seen.insert(t) || seen_again.insert(t)) {
            for p in node.parts() {
                self.count_vars(p, once, seen, seen_again);
            }
        }
    }

    fn close_rows_at(&mut self, is_result: bool, t: TypeId, once: &HashMap<TypeId, bool>) {
        let Some(_level) = nest::enter() else { return };
        match self.types.view(t) {
            Type::Fun(a, b) => {
                self.close_rows_at(!is_result, a, once);
                self.close_rows_at(is_result, b, once);
            }
            Type::Con(d, args) if d == self.builtin.eff && args.len() == 2 => {
                if is_result {
                    let tail = self.types.split_row(args[0]).1;
                    if once.get(&tail) == Some(&true) && self.types.is_free_in_definition(tail) {
                        self.types.close(tail);
                    }
                }
                self.close_rows_at(is_result, args[1], once);
            }
            _ => (),
        }
    }

    pub fn is_computation(&mut self, t: TypeId) -> bool {
        matches!(self.types.view(t), Type::Con(d, _) if d == self.builtin.eff)
    }

    // ---- unification, with the error of a mismatch ----

    /// `unify` for types that are known to fit: only the limit of the nesting is an error.
    pub fn unify_fitting(&mut self, a: TypeId, b: TypeId) -> Checked<()> {
        let unified = self.types.unify(a, b);
        nest::check()?;
        unified.expect("types that fit");
        Ok(())
    }

    /// `what` begins the message.
    pub fn unify_at(&mut self, a: TypeId, b: TypeId, pos: Pos, what: impl Display) -> Checked<()> {
        if self.types.unify(a, b).is_ok() {
            return Ok(());
        }
        nest::check()?;
        let [a, b] = self.show_both(a, b);
        fail("E0402", pos, format!("{what}: `{a}` and `{b}` do not match"))
    }

    pub fn flow_at(&mut self, expected: TypeId, actual: TypeId, pos: Pos, what: impl Display) -> Checked<()> {
        if self.types.unify_flow(expected, actual).is_ok() {
            return Ok(());
        }
        nest::check()?;
        let hint = match (self.types.view(expected), self.types.view(actual)) {
            (Type::Con(d, _), Type::Fun(..)) if self.types.decls[d].is_sum => {
                " (a function value becomes a sum type value only when checked against a sum type annotation)"
            }
            (Type::Fun(..), Type::Con(d, _)) if self.types.decls[d].is_sum => {
                " (sum types and function types are different; a sum type value can be matched only at the head of a function application)"
            }
            _ => "",
        };
        let [expected, actual] = self.show_both(expected, actual);
        fail("E0403", pos, format!("{what}: where `{expected}` is expected, a value of type `{actual}` cannot be used{hint}"))
    }

    pub fn annotation_at(&mut self, annotation: TypeId, actual: TypeId, pos: Pos, what: impl Display) -> Checked<()> {
        if self.types.unify_annotation(annotation, actual).is_ok() {
            return Ok(());
        }
        nest::check()?;
        let result = self.types.split_function(annotation).1;
        let hint = match self.types.view(result) {
            Type::Con(d, _) if self.types.decls[d].is_sum => {
                " (a sum type value definition must return the result type r of the arm call as is)"
            }
            _ => "",
        };
        let [annotation, actual] = self.show_both(annotation, actual);
        fail("E0404", pos, format!("{what}: the annotation `{annotation}` and the definition `{actual}` do not match{hint}"))
    }

    /// Two types in one message.
    pub fn show_both(&mut self, a: TypeId, b: TypeId) -> [String; 2] {
        let mut names = Names::default();
        [a, b].map(|t| self.types.show_with(t, &mut names))
    }

    // ---- warnings ----

    pub fn warn(&mut self, pos: Pos, code: &'static str, msg: impl Into<String>) {
        if !self.in_prelude {
            self.warnings.push(Warning { pos, code, msg: msg.into() });
        }
    }

    /// The warning for a new binding of a name with implementations. `hidden`: what the name referred to before.
    pub fn warn_hides(&mut self, name: &str, pos: Pos, hidden: Option<Entry>) {
        let Some(Entry::Group(g)) = hidden else { return };
        if !self.groups[g].impls.is_empty() {
            self.warn(pos, "W0002", format!("the new binding of `{name}` hides `{name}`, a name with implementations (the implementations of the original name are unchanged)"));
        }
    }

    /// `warn_hides` for a binding inside a definition.
    pub fn warn_local_hides(&mut self, name: &str, pos: Pos) {
        if !self.in_prelude && !self.is_local(name) {
            self.warn_hides(name, pos, self.value(name));
        }
    }

    /// Does something and undoes what it did to the types. No type that `f` made may be in its answer.
    pub fn trial<R>(&mut self, f: impl FnOnce(&mut Self) -> R) -> R {
        let mark = self.types.mark();
        let answer = f(self);
        self.types.rollback(mark);
        answer
    }
}

impl Default for Checker {
    fn default() -> Self {
        Checker::new()
    }
}
