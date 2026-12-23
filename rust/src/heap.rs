//! The heap: one vector of words. An object is a header word and its slots, named by the index of its header.
//!
//! The header holds the kind (8 bits), the number of slots (24 bits) and one number that depends on the kind
//! (32 bits, `aux`). Object 0 does not exist, so 0 means "none".
//!
//! Objects are freed by tracing (`gc.rs`) and never move. New objects are placed one after another in a run of
//! free words, `next .. run_end`.

pub type Id = u32;

/// The kinds of objects. `DELAY`, `BUSY`, `IND` and `INT` have one slot, so a thunk can change from one to
/// another in place.
pub mod kind {
    /// No object starts here (in the checking mode, freed memory is filled with this).
    pub const FREE: u8 = 0;
    /// Not yet evaluated. aux: code; slot 0: environment.
    pub const DELAY: u8 = 1;
    /// Being evaluated. The code and environment stay, to restore the thunk when evaluation fails.
    pub const BUSY: u8 = 2;
    /// Same value as another object. slot 0: that object.
    pub const IND: u8 = 3;
    /// A function. aux: the code of its `Lam`; slot 0: environment; then the arguments already given.
    pub const CLO: u8 = 4;
    /// A built-in function. aux: its number; slots: the arguments already given.
    pub const PRIM: u8 = 5;
    /// aux: constructor << 16 | tag; slots: the fields.
    pub const CON: u8 = 6;
    /// A constructor as a function. aux: constructor; slots: the arguments already given.
    pub const CONFN: u8 = 7;
    /// Arguments, bindings or fields: an environment. aux: the frame one step out.
    pub const FRAME: u8 = 8;
    /// A fraction. slots: numerator and denominator, each an `INT` or a `BIG`.
    pub const RATIO: u8 = 9;
    pub const ARRAY: u8 = 10;
    /// A Map or a Set. aux: the number of keys; slots: key, value, left, right; no slots when empty.
    pub const TREE: u8 = 11;
    /// slot 0: the pattern.
    pub const REGEX: u8 = 12;
    /// A computation. aux: a number of `effects::io` | what it says << 8.
    pub const IO: u8 = 13;
    /// The frames cut from the stack by an operation, two words each: the second word holds two objects.
    /// aux: 1 once it was resumed.
    pub const RESUME: u8 = 14;

    /// From here on the slots are not objects.
    pub const FIRST_PLAIN: u8 = 20;
    /// An integer that fits in i64. slot 0: the integer.
    pub const INT: u8 = 20;
    /// Any other integer. aux: 1 if negative; slots: the magnitude, lowest digit first.
    pub const BIG: u8 = 21;
    /// slot 0: the bits of an f64.
    pub const FLOAT: u8 = 22;
    /// aux: the number of bytes; slots: UTF-8, lowest byte first.
    pub const TEXT: u8 = 23;
    /// As `TEXT`, with any bytes.
    pub const BYTES: u8 = 24;
    /// The state of a random number generator: four words.
    pub const SEED: u8 = 25;
}

pub const MAX_SLOTS: usize = 0xff_ffff;

pub struct Heap {
    pub(crate) words: Vec<u64>,
    pub(crate) next: usize,
    pub(crate) run_end: usize,
    pub(crate) gc: crate::gc::State,
}

#[inline(always)]
fn header(kind: u8, aux: u32, len: usize) -> u64 {
    debug_assert!(len <= MAX_SLOTS);
    kind as u64 | (len as u64) << 8 | (aux as u64) << 32
}

impl Heap {
    /// `check`: see `Machine::new`.
    pub fn new(check: bool) -> Self {
        Heap { words: vec![0], next: 1, run_end: 1, gc: crate::gc::State::new(check) }
    }

    /// A new object whose slots are 0, or `None` when the run of free words is too short.
    #[inline(always)]
    pub fn alloc(&mut self, kind: u8, aux: u32, len: usize) -> Option<Id> {
        let (id, end) = (self.next, self.next + 1 + len);
        if end > self.run_end {
            return None;
        }
        self.next = end;
        self.words[id] = header(kind, aux, len);
        for i in 0..len {
            self.words[id + 1 + i] = 0;
        }
        Some(id as Id)
    }

    #[inline(always)]
    pub fn kind(&self, id: Id) -> u8 {
        self.words[id as usize] as u8
    }

    #[inline(always)]
    pub fn len(&self, id: Id) -> usize {
        (self.words[id as usize] >> 8) as usize & MAX_SLOTS
    }

    #[inline(always)]
    pub fn aux(&self, id: Id) -> u32 {
        (self.words[id as usize] >> 32) as u32
    }

    #[inline(always)]
    pub fn word(&self, id: Id, slot: usize) -> u64 {
        self.words[id as usize + 1 + slot]
    }

    #[inline(always)]
    pub fn slot(&self, id: Id, slot: usize) -> Id {
        self.word(id, slot) as Id
    }

    #[inline(always)]
    pub fn set(&mut self, id: Id, slot: usize, word: u64) {
        self.words[id as usize + 1 + slot] = word;
    }

    #[inline(always)]
    pub fn set_aux(&mut self, id: Id, aux: u32) {
        let w = &mut self.words[id as usize];
        *w = *w & 0xffff_ffff | (aux as u64) << 32;
    }

    /// Change the kind of an object and keep the rest.
    #[inline(always)]
    pub fn set_kind(&mut self, id: Id, kind: u8) {
        let w = &mut self.words[id as usize];
        *w = *w & !0xff | kind as u64;
    }

    /// Turn a thunk into an `IND` or an `INT`.
    #[inline(always)]
    pub fn overwrite(&mut self, id: Id, kind: u8, word: u64) {
        debug_assert!(matches!(self.kind(id), kind::DELAY | kind::BUSY) && self.len(id) == 1, "object {id} is not a thunk");
        self.words[id as usize] = header(kind, 0, 1);
        self.words[id as usize + 1] = word;
    }

    /// Copy `n` slots between two objects.
    #[inline(always)]
    pub fn copy(&mut self, from: Id, from_slot: usize, to: Id, to_slot: usize, n: usize) {
        for i in 0..n {
            let w = self.word(from, from_slot + i);
            self.set(to, to_slot + i, w);
        }
    }

    /// An object with the bytes `b` (`TEXT` or `BYTES`), of `b.len().div_ceil(8)` slots.
    pub fn set_bytes(&mut self, id: Id, b: &[u8]) {
        for (i, c) in b.chunks(8).enumerate() {
            let mut w = [0; 8];
            w[..c.len()].copy_from_slice(c);
            self.set(id, i, u64::from_le_bytes(w));
        }
    }

    /// A copy of the bytes of a `TEXT` or `BYTES`.
    pub fn bytes(&self, id: Id) -> Vec<u8> {
        let at = id as usize + 1;
        let mut b = Vec::with_capacity(8 * self.len(id));
        for w in &self.words[at..at + self.len(id)] {
            b.extend_from_slice(&w.to_le_bytes());
        }
        b.truncate(self.aux(id) as usize);
        b
    }

    /// The order of two `TEXT`s.
    pub fn compare_texts(&self, a: Id, b: Id) -> std::cmp::Ordering {
        // the first byte is the lowest of its word
        let words = |id: Id| (0..self.len(id)).map(move |i| self.word(id, i).swap_bytes());
        words(a).cmp(words(b)).then(self.aux(a).cmp(&self.aux(b)))
    }

    /// Whether two `TEXT`s are the same.
    pub fn same_text(&self, a: Id, b: Id) -> bool {
        self.aux(a) == self.aux(b) && (0..self.len(a)).all(|i| self.word(a, i) == self.word(b, i))
    }

    /// The object behind any `IND`s.
    #[inline(always)]
    pub fn resolve(&self, mut id: Id) -> Id {
        while self.kind(id) == kind::IND {
            id = self.slot(id, 0);
        }
        id
    }
}
