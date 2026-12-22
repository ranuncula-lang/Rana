//! The checked prelude as bytes. `Prelude::build` makes them when Rana is built, and every start of Rana reads them
//! instead of checking the prelude again.
//!
//! The bytes are read only by the version that wrote them, so reading does not look for errors. Numbers take seven bits
//! in each byte, the lowest first. Names are numbers in a table at the start. Only the types that the prelude still
//! refers to are kept, with new numbers. The code of a global is read when a program first uses it.

use crate::check::arena::{Arena, Id};
use crate::check::core::*;
use crate::check::state::*;
use crate::check::tree::{Ctor, SumType};
use crate::check::types::*;
use crate::check::Checker;
use crate::diag::Pos;
use std::borrow::Cow;
use std::cell::OnceCell;
use std::collections::{HashMap, HashSet};
use std::hash::Hash;
use std::rc::Rc;

/// The simplified code of the globals of the prelude.
#[derive(Default)]
pub struct Library {
    bytes: Rc<Cow<'static, [u8]>>,
    names: Rc<[Name]>,
    code: HashMap<Name, StoredCode>,
}

struct StoredCode {
    /// where its bytes start
    start: usize,
    code: OnceCell<CoreRef>,
}

impl Library {
    pub fn of(code: HashMap<Name, CoreRef>) -> Self {
        let stored = |(name, code)| (name, StoredCode { start: 0, code: OnceCell::from(code) });
        Library { code: code.into_iter().map(stored).collect(), ..Library::default() }
    }

    pub fn get(&self, slot: &Name) -> Option<&CoreRef> {
        let stored = self.code.get(slot)?;
        Some(stored.code.get_or_init(|| {
            Reader { bytes: &self.bytes, at: stored.start, names: self.names.clone(), shared: Vec::new() }.value()
        }))
    }
}

/// Everything that checking the prelude finds. `fresh` is how many names desugaring has made.
pub fn write(checker: &Checker, code: &HashMap<Name, CoreRef>, fresh: usize) -> Vec<u8> {
    let mut w = Writer::default();
    w.checker(checker);
    w.value(&fresh);
    let state = std::mem::take(&mut w.bytes);
    // writing a type can find more types
    let mut next = 0;
    while let Some(t) = w.types.get(next).copied() {
        w.value(checker.types.node(t));
        next += 1;
    }
    let types = std::mem::take(&mut w.bytes);
    let mut starts = Vec::new();
    for slot in &checker.slots.order {
        if let Some(code) = code.get(slot) {
            starts.push((slot.clone(), w.bytes.len()));
            w.shared.clear();
            w.value(code);
        }
    }
    let code = std::mem::take(&mut w.bytes);
    w.value(&starts);
    let starts = std::mem::take(&mut w.bytes);

    let names = std::mem::take(&mut w.names);
    w.value(&names.len());
    for name in &names {
        w.value(&name.len());
        w.bytes.extend(name.as_bytes());
    }
    w.value(&next);
    let mut bytes = w.bytes;
    for part in [types, state, starts, code] {
        bytes.extend(part);
    }
    bytes
}

pub fn read(bytes: Cow<'static, [u8]>) -> (Checker, Library, usize) {
    let bytes = Rc::new(bytes);
    let mut r = Reader { bytes: &bytes, at: 0, names: Rc::default(), shared: Vec::new() };
    let count: usize = r.value();
    r.names = (0..count).map(|_| r.text().into()).collect();
    let mut types = Types::default();
    for _ in 0..r.value::<usize>() {
        let t = r.value();
        types.add(t);
    }
    let checker = r.checker(types);
    let fresh = r.value();
    let starts: Vec<(Name, usize)> = r.value();
    let (names, first) = (r.names.clone(), r.at);
    let stored = |(name, start)| (name, StoredCode { start: first + start, code: OnceCell::new() });
    let code = starts.into_iter().map(stored).collect();
    (checker, Library { bytes, names, code }, fresh)
}

#[derive(Default)]
struct Writer {
    bytes: Vec<u8>,
    names: Vec<Name>,
    name_numbers: HashMap<Name, usize>,
    /// the types that are used, by their new number
    types: Vec<TypeId>,
    type_numbers: HashMap<TypeId, usize>,
    /// the types of the checker, to follow the links of variables
    links: HashMap<TypeId, TypeId>,
    /// the code used in several places of the global that is being written
    shared: Vec<*const Core>,
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
    names: Rc<[Name]>,
    shared: Vec<CoreRef>,
}

trait Stored {
    fn write(&self, w: &mut Writer);
    fn read(r: &mut Reader) -> Self;
}

impl Writer {
    fn value(&mut self, v: &impl Stored) {
        v.write(self);
    }

    fn tag(&mut self, tag: u8) {
        self.bytes.push(tag);
    }
}

impl Reader<'_> {
    fn value<T: Stored>(&mut self) -> T {
        T::read(self)
    }

    fn tag(&mut self) -> u8 {
        self.at += 1;
        self.bytes[self.at - 1]
    }

    fn text(&mut self) -> &str {
        let len: usize = self.value();
        self.at += len;
        std::str::from_utf8(&self.bytes[self.at - len..self.at]).expect("a name")
    }
}

// ---- numbers, names, collections ----

impl Stored for u64 {
    fn write(&self, w: &mut Writer) {
        let mut rest = *self;
        while rest >= 0x80 {
            w.bytes.push((rest & 0x7f) as u8 | 0x80);
            rest >>= 7;
        }
        w.bytes.push(rest as u8);
    }

    fn read(r: &mut Reader) -> Self {
        let mut v = 0;
        for shift in (0..64).step_by(7) {
            let b = r.tag();
            v |= u64::from(b & 0x7f) << shift;
            if b < 0x80 {
                break;
            }
        }
        v
    }
}

impl Stored for usize {
    fn write(&self, w: &mut Writer) {
        (*self as u64).write(w);
    }

    fn read(r: &mut Reader) -> Self {
        u64::read(r) as usize
    }
}

impl Stored for bool {
    fn write(&self, w: &mut Writer) {
        w.tag(u8::from(*self));
    }

    fn read(r: &mut Reader) -> Self {
        r.tag() != 0
    }
}

impl Stored for Name {
    fn write(&self, w: &mut Writer) {
        let number = match w.name_numbers.get(self) {
            Some(n) => *n,
            None => {
                w.names.push(self.clone());
                w.name_numbers.insert(self.clone(), w.names.len() - 1);
                w.names.len() - 1
            }
        };
        number.write(w);
    }

    fn read(r: &mut Reader) -> Self {
        let number: usize = r.value();
        r.names[number].clone()
    }
}

impl<T: Stored> Stored for Vec<T> {
    fn write(&self, w: &mut Writer) {
        self.len().write(w);
        self.iter().for_each(|v| v.write(w));
    }

    fn read(r: &mut Reader) -> Self {
        let len: usize = r.value();
        (0..len).map(|_| r.value()).collect()
    }
}

impl<T: Stored> Stored for Option<T> {
    fn write(&self, w: &mut Writer) {
        self.is_some().write(w);
        if let Some(v) = self {
            v.write(w);
        }
    }

    fn read(r: &mut Reader) -> Self {
        let is_some: bool = r.value();
        is_some.then(|| r.value())
    }
}

impl<A: Stored, B: Stored> Stored for (A, B) {
    fn write(&self, w: &mut Writer) {
        self.0.write(w);
        self.1.write(w);
    }

    fn read(r: &mut Reader) -> Self {
        (r.value(), r.value())
    }
}

/// In order, so that the same prelude always gives the same bytes.
impl<K: Stored + Ord + Hash, V: Stored> Stored for HashMap<K, V> {
    fn write(&self, w: &mut Writer) {
        let mut entries: Vec<_> = self.iter().collect();
        entries.sort_by_key(|(k, _)| *k);
        entries.len().write(w);
        for (k, v) in entries {
            k.write(w);
            v.write(w);
        }
    }

    fn read(r: &mut Reader) -> Self {
        let len: usize = r.value();
        (0..len).map(|_| r.value()).collect()
    }
}

impl<K: Stored + Ord + Hash> Stored for HashSet<K> {
    fn write(&self, w: &mut Writer) {
        let mut items: Vec<_> = self.iter().collect();
        items.sort();
        items.len().write(w);
        items.into_iter().for_each(|k| k.write(w));
    }

    fn read(r: &mut Reader) -> Self {
        let len: usize = r.value();
        (0..len).map(|_| r.value()).collect()
    }
}

impl<I: Id, T: Stored> Stored for Arena<I, T> {
    fn write(&self, w: &mut Writer) {
        self.len().write(w);
        self.iter().for_each(|v| v.write(w));
    }

    fn read(r: &mut Reader) -> Self {
        let mut arena = Arena::new();
        for _ in 0..r.value::<usize>() {
            arena.add(r.value());
        }
        arena
    }
}

macro_rules! stored_ids {
    ($($id:ident),*) => {$(
        impl Stored for $id {
            fn write(&self, w: &mut Writer) {
                self.index().write(w);
            }

            fn read(r: &mut Reader) -> Self {
                $id::from_index(r.value())
            }
        }
    )*};
}
stored_ids!(DeclId, GroupId, ImplId, LocalId);

/// Structs that are stored field by field.
macro_rules! stored_structs {
    ($($name:ident { $($field:ident),* })*) => {$(
        impl Stored for $name {
            fn write(&self, w: &mut Writer) {
                $(self.$field.write(w);)*
            }

            fn read(r: &mut Reader) -> Self {
                $(let $field = r.value();)*
                $name { $($field),* }
            }
        }
    )*};
}
stored_structs! {
    Pos { source, offset }
    Decl { name, arity, is_sum, ctors }
    Scheme { ty, needs }
    Def { name, slot, scheme }
    BuiltinTypes { num, float, text, bytes, array, map, eff, io }
    SumType { name, path, params, ctors }
    Ctor { name, arity, fields, strict }
    HandlerArm { key, code, wrap }
}

// ---- types ----

impl Stored for TypeId {
    fn write(&self, w: &mut Writer) {
        let t = w.links.get(self).copied().unwrap_or(*self);
        let number = match w.type_numbers.get(&t) {
            Some(n) => *n,
            None => {
                w.types.push(t);
                w.type_numbers.insert(t, w.types.len() - 1);
                w.types.len() - 1
            }
        };
        number.write(w);
    }

    fn read(r: &mut Reader) -> Self {
        TypeId::from_index(r.value())
    }
}

impl Stored for Type {
    fn write(&self, w: &mut Writer) {
        match self {
            // every variable that is left in the prelude is generalized
            Type::Var(v) => {
                assert!(v.level == Level::GENERIC && v.link.is_none(), "a type of the prelude is not complete");
                w.tag(0);
                v.hint.write(w);
            }
            Type::Rigid(n) => {
                w.tag(1);
                n.write(w);
            }
            Type::Con(d, args) => {
                w.tag(2);
                d.write(w);
                args.to_vec().write(w);
            }
            Type::Fun(a, b) => {
                w.tag(3);
                (*a, *b).write(w);
            }
            Type::Param(i) => {
                w.tag(4);
                i.write(w);
            }
            Type::App(f, x) => {
                w.tag(5);
                (*f, *x).write(w);
            }
            Type::EmptyRow => w.tag(6),
            Type::Row(l, rest) => {
                w.tag(7);
                (*l, *rest).write(w);
            }
        }
    }

    fn read(r: &mut Reader) -> Self {
        match r.tag() {
            0 => Type::Var(Variable { level: Level::GENERIC, hint: r.value(), link: None }),
            1 => Type::Rigid(r.value()),
            2 => Type::Con(r.value(), r.value::<Vec<_>>().into()),
            3 => Type::Fun(r.value(), r.value()),
            4 => Type::Param(r.value()),
            5 => Type::App(r.value(), r.value()),
            6 => Type::EmptyRow,
            7 => Type::Row(r.value(), r.value()),
            tag => unreachable!("not a type: {tag}"),
        }
    }
}

impl Stored for TypeDef {
    fn write(&self, w: &mut Writer) {
        match self {
            TypeDef::Decl(d) => {
                w.tag(0);
                d.write(w);
            }
            TypeDef::Alias(params, t) => {
                w.tag(1);
                (*params, *t).write(w);
            }
        }
    }

    fn read(r: &mut Reader) -> Self {
        match r.tag() {
            0 => TypeDef::Decl(r.value()),
            _ => TypeDef::Alias(r.value(), r.value()),
        }
    }
}

// ---- values ----

impl Stored for Entry {
    fn write(&self, w: &mut Writer) {
        match self {
            Entry::Def(d) => {
                w.tag(0);
                (**d).write(w);
            }
            Entry::Group(g) => {
                w.tag(1);
                g.write(w);
            }
            _ => unreachable!("a value of the prelude is not checked"),
        }
    }

    fn read(r: &mut Reader) -> Self {
        match r.tag() {
            0 => Entry::Def(Rc::new(r.value())),
            _ => Entry::Group(r.value()),
        }
    }
}

impl Stored for BuiltinValue {
    fn write(&self, w: &mut Writer) {
        self.is_io.write(w);
        match &self.ty {
            BuiltinType::Read(t) => t.write(w),
            BuiltinType::Written(_) => unreachable!("the type of a built-in is not read"),
        }
    }

    fn read(r: &mut Reader) -> Self {
        BuiltinValue { is_io: r.value(), ty: BuiltinType::Read(r.value()) }
    }
}

/// The groups of the prelude are outside every namespace.
impl Stored for Group {
    fn write(&self, w: &mut Writer) {
        self.name.write(w);
        self.ty.write(w);
        self.impls.write(w);
    }

    fn read(r: &mut Reader) -> Self {
        Group { name: r.value(), space: None, ty: r.value(), impls: r.value() }
    }
}

/// Only what is used of an implementation after its check.
impl Stored for Implementation {
    fn write(&self, w: &mut Writer) {
        assert!(self.state == ImplState::Done, "an implementation of the prelude is not checked");
        self.slot.write(w);
        self.scheme.write(w);
    }

    fn read(r: &mut Reader) -> Self {
        Implementation::done(r.value(), r.value())
    }
}

// ---- code ----

const SHARED: u8 = 20;
const KNOWN: u8 = 21;

/// Code that is used in several places stays shared.
impl Stored for CoreRef {
    fn write(&self, w: &mut Writer) {
        if Rc::strong_count(self) > 1 {
            let this = Rc::as_ptr(self);
            if let Some(i) = w.shared.iter().position(|c| *c == this) {
                w.tag(KNOWN);
                return i.write(w);
            }
            w.tag(SHARED);
            (**self).write(w);
            w.shared.push(this);
        } else {
            (**self).write(w);
        }
    }

    fn read(r: &mut Reader) -> Self {
        match r.bytes[r.at] {
            KNOWN => {
                r.at += 1;
                let i: usize = r.value();
                r.shared[i].clone()
            }
            SHARED => {
                r.at += 1;
                let code = CoreRef::new(r.value());
                r.shared.push(code.clone());
                code
            }
            _ => CoreRef::new(r.value()),
        }
    }
}

impl Stored for Core {
    fn write(&self, w: &mut Writer) {
        let mut named = |tag: u8, name: &Name, pos: &Pos| {
            w.tag(tag);
            name.write(w);
            pos.write(w);
        };
        match self {
            Core::Global(name, pos) => named(0, name, pos),
            Core::Prim(name, pos) => named(1, name, pos),
            Core::Con(name, pos) => named(2, name, pos),
            Core::Local(id, pos) => {
                w.tag(3);
                id.write(w);
                pos.write(w);
            }
            Core::Lit(l) => {
                w.tag(4);
                l.write(w);
            }
            Core::Lam(params, body) => {
                w.tag(5);
                params.write(w);
                body.write(w);
            }
            Core::App(f, args, pos) => {
                w.tag(6);
                f.write(w);
                args.write(w);
                pos.write(w);
            }
            Core::Let(bindings, body) => {
                w.tag(7);
                bindings.write(w);
                body.write(w);
            }
            Core::Match(value, arms, pos) => {
                w.tag(8);
                value.write(w);
                arms.write(w);
                pos.write(w);
            }
            Core::Handle(computation, arms, pos) => {
                w.tag(9);
                computation.write(w);
                arms.write(w);
                pos.write(w);
            }
            Core::Perform(key, arity) => {
                w.tag(10);
                key.write(w);
                arity.write(w);
            }
            Core::Hole(_) => unreachable!("the code of the prelude has no holes"),
        }
    }

    fn read(r: &mut Reader) -> Self {
        match r.tag() {
            0 => Core::Global(r.value(), r.value()),
            1 => Core::Prim(r.value(), r.value()),
            2 => Core::Con(r.value(), r.value()),
            3 => Core::Local(r.value(), r.value()),
            4 => Core::Lit(r.value()),
            5 => Core::Lam(r.value(), r.value()),
            6 => Core::App(r.value(), r.value(), r.value()),
            7 => Core::Let(r.value(), r.value()),
            8 => Core::Match(r.value(), r.value(), r.value()),
            9 => Core::Handle(r.value(), r.value(), r.value()),
            10 => Core::Perform(r.value(), r.value()),
            tag => unreachable!("not code: {tag}"),
        }
    }
}

impl Stored for Literal {
    fn write(&self, w: &mut Writer) {
        match self {
            Literal::Num(n) => {
                w.tag(0);
                n.write(w);
            }
            Literal::Float(bits) => {
                w.tag(1);
                bits.write(w);
            }
            Literal::Text(s) => {
                w.tag(2);
                s.write(w);
            }
        }
    }

    fn read(r: &mut Reader) -> Self {
        match r.tag() {
            0 => Literal::Num(r.value()),
            1 => Literal::Float(r.value()),
            _ => Literal::Text(r.value()),
        }
    }
}

// ---- the checker ----

/// The parts of the checker that are not empty after the prelude, besides its types and its code.
macro_rules! checker_fields {
    ($use:ident) => {
        $use!(
            builtin, values, type_names, effects, sources, operations, uncommon_fields, builtins, groups, impls,
            has_types, locals, expansions
        )
    };
}

impl Writer {
    fn checker(&mut self, c: &Checker) {
        self.links = c.types.links();
        c.types.decls.write(self);
        macro_rules! write_fields {
            ($($field:ident),*) => { $(c.$field.write(self);)* };
        }
        checker_fields!(write_fields);
        c.sums.len().write(self);
        c.sums.iter().for_each(|s| (**s).write(self));
        c.slots.order.write(self);
        c.slots.counter.write(self);
    }
}

impl Reader<'_> {
    fn checker(&mut self, types: Types) -> Checker {
        let mut c = Checker::new();
        c.types = types;
        c.types.decls = self.value();
        macro_rules! read_fields {
            ($($field:ident),*) => { $(c.$field = self.value();)* };
        }
        checker_fields!(read_fields);
        c.sums = self.value::<Vec<SumType>>().into_iter().map(Rc::new).collect();
        c.list_ctors();
        c.slots = Slots::with_names(self.value(), self.value());
        c.in_prelude = false;
        c
    }
}
