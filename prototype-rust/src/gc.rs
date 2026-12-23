//! The garbage collector: mark and lazy sweep.
//!
//! The machine marks from its roots (`Machine::collect`). A mark is one bit per word, set where a live object
//! starts, so everything between the end of a live object and the next bit is free. The free runs are found while
//! allocating (`next_run`), without looking at dead objects. A collection happens when the runs are used up and
//! the heap has reached its limit, which is `FACTOR` times what the last collection found alive.

use crate::heap::{kind, Heap, Id};
use crate::room;

/// The least limit of the heap, in words of 8 bytes.
const MIN_LIMIT: usize = 1 << 18;
/// The limit after a collection, as a multiple of what it found alive (`Machine::set_gc_factor` changes it, to
/// measure). 4 was the fastest for program E with at most half of the memory of the JVM version.
const FACTOR: f64 = 4.0;
/// The heap grows towards its limit in steps of this many words.
const STEP: usize = 1 << 15;
/// The checking mode wipes the whole heap at every allocation, so it keeps the heap small.
const CHECK_STEP: usize = 1 << 8;

#[cfg(not(target_arch = "wasm32"))]
pub type Start = std::time::Instant;
/// Without imports a wasm module has no clock.
#[cfg(target_arch = "wasm32")]
pub type Start = ();

#[derive(Clone, Copy, Debug, Default)]
pub struct Stats {
    pub collections: u64,
    /// Words of all objects that all collections found alive.
    pub marked_words: u64,
    /// 0 in wasm.
    pub nanos: u64,
}

pub(crate) struct State {
    /// One bit per word of the heap.
    marks: Vec<u64>,
    /// Marked objects whose slots are not marked yet.
    todo: Vec<Id>,
    /// Some marked objects are not in `todo`, because there was no memory for them.
    is_todo_short: bool,
    live: usize,
    limit: usize,
    /// The words of the runs that were found since the last collection. Runs that are too short do not count.
    found: usize,
    pub(crate) factor: f64,
    /// The checking mode: collect before every allocation, or before each `check`th. 0: off.
    pub(crate) check: u32,
    /// Allocations until the next collection of the checking mode.
    wait: u32,
    stats: Stats,
}

impl State {
    pub(crate) fn new(check: bool) -> Self {
        let limit = if check { CHECK_STEP } else { MIN_LIMIT };
        State { marks: vec![0], todo: Vec::with_capacity(1024), is_todo_short: false, live: 0, limit, found: 0, factor: FACTOR, check: check as u32, wait: 1, stats: Stats::default() }
    }
}

impl Heap {
    pub fn stats(&self) -> Stats {
        self.gc.stats
    }

    /// The size of the heap in words, free words included. It never shrinks.
    pub fn size(&self) -> usize {
        self.words.len()
    }

    pub fn checking(&self) -> bool {
        self.gc.check > 0
    }

    /// Whether the checking mode wants a collection before this allocation.
    pub(crate) fn check_is_due(&mut self) -> bool {
        self.gc.wait -= self.checking() as u32;
        let due = self.gc.wait == 0;
        if due {
            self.gc.wait = self.gc.check;
        }
        due
    }

    // ---------------- mark ----------------

    pub fn begin(&mut self) -> Start {
        #[cfg(not(target_arch = "wasm32"))]
        let start = std::time::Instant::now();
        #[cfg(target_arch = "wasm32")]
        let start = ();
        self.gc.marks.fill(0);
        self.gc.live = 0;
        start
    }

    /// Mark an object and everything it reaches.
    pub fn mark_from(&mut self, root: Id) {
        self.mark(root);
        self.mark_todo();
        while std::mem::take(&mut self.gc.is_todo_short) {
            // look for what is missing at every object that is marked
            for i in 0..self.gc.marks.len() {
                let mut bits = self.gc.marks[i];
                while bits != 0 {
                    let id = (i * 64) as Id + bits.trailing_zeros();
                    bits &= bits - 1;
                    if self.kind(id) < kind::FIRST_PLAIN {
                        self.gc.todo.push(id);
                        self.mark_todo();
                    }
                }
            }
        }
    }

    fn mark_todo(&mut self) {
        while let Some(id) = self.gc.todo.pop() {
            if self.kind(id) == kind::FRAME {
                self.mark(self.aux(id));
            }
            if self.kind(id) == kind::RESUME {
                for i in (1..self.len(id)).step_by(2) {
                    let pair = self.word(id, i);
                    self.mark(pair as Id);
                    self.mark((pair >> 32) as Id);
                }
                continue;
            }
            for i in 0..self.len(id) {
                let child = self.slot(id, i);
                let value = self.resolve(child);
                if value != child {
                    self.set(id, i, value as u64);
                }
                self.mark(value);
            }
        }
    }

    #[inline(always)]
    fn mark(&mut self, id: Id) {
        let (word, bit) = (id as usize / 64, 1 << (id % 64));
        if id == 0 || self.gc.marks[word] & bit != 0 {
            return;
        }
        self.gc.marks[word] |= bit;
        self.gc.live += 1 + self.len(id);
        match self.kind(id) {
            kind::FIRST_PLAIN.. => {}
            // a used resumption never reads its frames again
            kind::RESUME if self.aux(id) == 1 => {}
            kind::FREE => panic!("object {id} was freed while it was in use"),
            _ if self.gc.todo.len() < self.gc.todo.capacity() || self.gc.todo.try_reserve(1).is_ok() => self.gc.todo.push(id),
            _ => self.gc.is_todo_short = true,
        }
    }

    /// `most`: how many bytes the program may use, `used`: how many of them are not in the heap, and `size`: how many
    /// words are needed next. Returns whether what is alive and these words fit.
    pub fn finish(&mut self, start: Start, most: usize, used: usize, size: usize) -> bool {
        // start again at the beginning of the heap
        self.next = 1;
        self.run_end = 1;
        let room = most.saturating_sub(used) / 8;
        // Collections stay rare when nearly everything is used: a sixteenth of the room stays free, and the heap can be
        // an eighth larger than allowed.
        let mut fits = self.gc.live + size <= room - room / 16;
        let extra = most / 8 / 8;
        let mut most_words = room + extra;
        // the free words are in runs that are too short
        let is_scattered = self.gc.found < extra.min(self.gc.live) / 8;
        if is_scattered {
            most_words = most_words.max(self.words.len() + extra).min(room + 4 * extra);
        }
        // with only a few free words, a program near the limit would do nothing but collect
        let free = if is_scattered { 0 } else { self.words.len() - self.gc.live };
        let missing = (self.gc.live / 8).saturating_sub(free);
        let least = self.words.len() + missing;
        let wanted = self.gc.limit.max((self.gc.factor * self.gc.live as f64) as usize).max(least);
        self.gc.limit = wanted.min(most_words);
        if fits && missing > 0 && !self.checking() {
            fits = least <= self.gc.limit && room::grow(&mut self.words, missing, missing);
        }
        self.gc.found = 0;
        if self.checking() {
            let mut pos = 1;
            while let Some((from, to)) = self.free_run(pos) {
                self.words[from..to].fill(0);
                pos = to;
            }
        }
        self.gc.stats.collections += 1;
        self.gc.stats.marked_words += self.gc.live as u64;
        #[cfg(not(target_arch = "wasm32"))]
        {
            self.gc.stats.nanos += start.elapsed().as_nanos() as u64;
        }
        #[cfg(target_arch = "wasm32")]
        let () = start;
        fits
    }

    // ---------------- sweep ----------------

    /// Give up the rest of the current run, so that the next allocation asks for a new one.
    pub fn close_run(&mut self) {
        self.run_end = self.next;
    }

    /// The first run of free words from `pos` on, which is the end of a run or the start of an object.
    fn free_run(&self, mut pos: usize) -> Option<(usize, usize)> {
        let marks = &self.gc.marks;
        while pos < self.words.len() && marks[pos / 64] >> (pos % 64) & 1 != 0 {
            pos += 1 + self.len(pos as Id);
        }
        if pos >= self.words.len() {
            return None;
        }
        let mut i = pos / 64;
        let mut bits = marks[i] & u64::MAX << (pos % 64);
        while bits == 0 && i + 1 < marks.len() {
            i += 1;
            bits = marks[i];
        }
        let end = if bits == 0 { self.words.len() } else { i * 64 + bits.trailing_zeros() as usize };
        Some((pos, end))
    }

    /// Make `next .. run_end` a run of at least `size` free words, growing the heap up to its limit if needed.
    pub fn next_run(&mut self, size: usize) -> bool {
        while let Some((from, to)) = self.free_run(self.run_end) {
            self.next = from;
            self.run_end = to;
            if to - from >= size {
                self.gc.found += to - from;
                return true;
            }
        }
        let old = self.words.len();
        let step = if self.checking() { CHECK_STEP } else { STEP };
        let new = (old + step.max(size)).min(self.gc.limit);
        if new < old + size || new > Id::MAX as usize {
            return false;
        }
        if self.words.capacity() < new && !room::grow(&mut self.words, self.gc.limit - old, new - old) {
            return false;
        }
        let marks = new / 64 + 1;
        if self.gc.marks.try_reserve(marks - self.gc.marks.len()).is_err() {
            return false;
        }
        self.words.resize(new, 0);
        self.gc.marks.resize(marks, 0);
        self.next = old;
        self.run_end = new;
        self.gc.found += new - old;
        true
    }

    /// Let the heap grow only as far as this leaves `used` bytes of `most` for other things.
    pub fn leave_room(&mut self, most: usize, used: usize) {
        self.gc.limit = self.gc.limit.min((most.saturating_sub(used) / 8).max(self.words.len()));
    }

    /// Let the heap grow by `size` words even if it is not half full.
    pub fn raise_limit(&mut self, size: usize) {
        self.gc.limit = self.gc.limit.max(self.words.len()) + size;
    }
}
