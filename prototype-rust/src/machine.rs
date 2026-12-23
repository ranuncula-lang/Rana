//! The abstract machine (docs/implementation.md, section 7; rana/shared/src/main/scala/rana/eval/Machine.scala).
//!
//! Evaluation is call-by-need. The stack is a vector, so the depth of the program's recursion is limited by
//! memory only and never uses the stack of Rust. The registers are the mode, the current code and environment
//! (`c`, `e`), the value (`v`), the thunk to force (`th`), the frame of arguments being built or used (`args`), and
//! the computation to run or the result of one (`io`, see `effects.rs`).
//!
//! An allocation may free every object that is not reachable from the stack, the registers and the globals. So no
//! function keeps the index of an object only in a local variable across `alloc`. Built-ins keep their new objects
//! in `tmp`.

use crate::code::{Code, CodeId, List, Lit, Program};
use crate::console::Console;
use crate::console::WriteError;
use crate::external::{self, Answer, ModuleFile, Waiting};
use crate::heap::{kind, Heap, Id, MAX_SLOTS};
use crate::library;
use crate::num::Q;
use crate::prims::{self, Fast, PrimInfo};
use crate::room::{self, out_of_memory};
use num_bigint::{BigInt, BigUint, Sign};
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::fmt;

/// Why a run ended without a value.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
    /// A runtime error of Rana: its code and message.
    Run(&'static str, String),
    /// `Io.exit`.
    Exit(i32),
    /// The entry left a `Fail`, which is written already.
    Failed,
    /// The program used a built-in that this version does not have yet.
    Unsupported(String),
    /// What the program wrote could not be written.
    Write(WriteError),
    /// This is no error: the run goes on when the host has done the call of `Machine::request`.
    Waiting,
}

impl From<WriteError> for Box<Error> {
    fn from(e: WriteError) -> Self {
        match e {
            WriteError::NoRoom => Box::new(Error::Run("R0001", "out of memory".into())),
            e => Box::new(Error::Write(e)),
        }
    }
}

impl Error {
    pub fn code(&self) -> &'static str {
        match self {
            Error::Run(code, _) => code,
            Error::Unsupported(_) => "R0001",
            Error::Write(_) => "R0017",
            _ => "",
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match self {
            Error::Run(code, msg) => write!(f, "runtime error [{code}]: {}", prims::show::safe(msg)),
            Error::Exit(n) => write!(f, "exit {n}"),
            Error::Failed => write!(f, "exit 1"),
            Error::Unsupported(what) => write!(f, "runtime error [R0001]: this version cannot do this yet: {what}"),
            Error::Waiting => write!(f, "waiting for the host"),
            Error::Write(WriteError::BrokenPipe | WriteError::NoRoom) => Ok(()),
            Error::Write(WriteError::Other { stream, msg }) => {
                write!(f, "runtime error [R0017]: cannot write to {stream}: {msg}")
            }
        }
    }
}

pub type Step = Result<(), Box<Error>>;

/// A runtime error with the code R0001.
pub fn fail<T>(msg: impl Into<String>) -> Result<T, Box<Error>> {
    fail_code("R0001", msg)
}

pub fn fail_code<T>(code: &'static str, msg: impl Into<String>) -> Result<T, Box<Error>> {
    Err(Box::new(Error::Run(code, msg.into())))
}

pub fn unsupported<T>(what: impl Into<String>) -> Result<T, Box<Error>> {
    Err(Box::new(Error::Unsupported(what.into())))
}

/// A value in weak head normal form. Integers stay out of the heap until they are stored in a thunk.
#[derive(Clone, Copy, Debug)]
pub enum Val {
    Int(i64),
    Obj(Id),
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Mode {
    /// Evaluate the code `c` in `e`.
    Eval,
    /// Evaluate the thunk `th` in tail position.
    Force,
    /// Give the value `v` to the frame on top.
    Return,
    /// Run the computation `io`.
    Exec,
    /// A computation finished with the result `io` (a thunk).
    Finish,
    /// Stop until the host has done the call `waiting`.
    Wait,
}

/// What waits for a value, or for the result of a computation.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Frame {
    /// Store the value in this thunk.
    Update(Id),
    /// Apply the value to this frame of arguments.
    Apply(Id),
    /// Apply the value to the arguments of this `App`, from `skip` on, still to be made into thunks.
    Args { skip: u16, app: CodeId, env: Id },
    /// The strict argument `i` of a built-in is known: go on with the next.
    Prim { prim: u16, i: u8, args: Id },
    /// A part of the list `i` of a built-in is known: go on from this cell (a thunk). `heads`: evaluating the
    /// elements, after the cells.
    PrimList { prim: u16, i: u8, heads: bool, args: Id, cell: Id },
    /// A part of the argument `i` of a built-in that is evaluated in full is known: go on with `deeps`.
    PrimDeep { prim: u16, i: u8, args: Id },
    /// `Switch`, `IfLit`, `Select` or `Seq`.
    Match { code: CodeId, env: Id },
    /// Run the value, a computation.
    Exec,
    /// The value is the result of a computation (an arm of a handler that is wrapped in `pure`).
    Pure,
    /// Give the result of the computation to this function, and run what it returns.
    Then(Id),
    /// A handler (an `IO` object of the kind `HANDLE`) around a computation.
    Handle(Id),
    /// The bottom of the computations: what the host may do for them.
    Base(Host),
    /// `Io.all`: the computations still to run, and the results so far, last first.
    All { rest: Id, results: Id },
    /// The value is what this operation of the host returned.
    Acted(u16),
    /// The end of `Test.run-io`.
    Console,
}

pub(crate) enum TestResult {
    Passed,
    Failed,
    FailedWithReason,
}

/// Which operations of `Io` the host does.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Host {
    /// `Eff.run`.
    None,
    /// The entry.
    All,
    /// `Test.run-io`.
    Stdio,
}

/// A value being evaluated in full.
#[derive(Default)]
struct Deep {
    work: Vec<Id>,
    seen: HashSet<Id>,
}

/// The parts of a `handle` that the machine needs to run it.
pub(crate) struct HandlerInfo {
    comp: CodeId,
    arms: Vec<CodeId>,
    pub(crate) keys: Vec<u32>,
    pub(crate) wraps: Vec<bool>,
    /// The arm after the others is for the result; whether its value is wrapped.
    pub(crate) pure: Option<bool>,
}

pub(crate) struct CtorInfo {
    pub(crate) name: String,
    pub(crate) tag: u16,
    pub(crate) arity: u16,
    pub(crate) list: bool,
    pub(crate) fields: Option<Vec<String>>,
}

/// The constructors that the built-ins make: indexes in `Machine::ctors`.
#[derive(Clone, Copy)]
pub(crate) struct Known {
    pub(crate) cons: u32,
    pub(crate) some: u32,
    pub(crate) pair: u32,
    pub(crate) ok: u32,
    pub(crate) err: u32,
}

/// Constants: always reachable.
#[derive(Clone, Copy)]
pub(crate) struct Consts {
    pub(crate) unit: Id,
    pub(crate) bools: [Id; 2],
    pub(crate) nil: Id,
    pub(crate) none: Id,
    pub(crate) orders: [Id; 3],
    pub(crate) tip: Id,
}

pub struct Machine {
    lists: Vec<CodeId>,
    /// The program's nodes; `Lit`, `Glob` and `IfLit` name heap objects here, not entries of the program's tables.
    nodes: Vec<Code>,
    /// Places in the source and keys of operations.
    pub(crate) texts: Vec<String>,
    pub(crate) handlers: Vec<HandlerInfo>,
    pub(crate) ctors: Vec<CtorInfo>,
    pub(crate) prelude: HashMap<String, u32>,
    pub(crate) known: Known,
    pub(crate) prims: Vec<PrimInfo>,
    /// The thunks of the globals and the literals: always reachable.
    globals: Vec<Id>,
    lits: Vec<Id>,
    pub(crate) consts: Consts,

    pub(crate) heap: Heap,
    pub(crate) stack: Vec<Frame>,
    /// Where the `Handle` and `Base` frames are in the stack.
    pub(crate) handles: Vec<u32>,
    deeps: Vec<Deep>,
    pub(crate) mode: Mode,
    c: CodeId,
    e: Id,
    pub(crate) v: Val,
    th: Id,
    pub(crate) args: Id,
    pub(crate) io: Id,
    /// New objects of the built-in that is running.
    pub(crate) tmp: Vec<Id>,
    /// The built-in that is running.
    pub(crate) prim: u16,
    max_stack: usize,
    /// The functions of the program that are declared with `extern`, and their modules.
    pub(crate) functions: Vec<external::Function>,
    pub(crate) modules: Vec<ModuleFile>,
    pub(crate) waiting: Option<Waiting>,
    /// What the host answered, and to what.
    pub(crate) answered: Option<(Waiting, Answer)>,
    pub(crate) is_page: bool,
    /// How many bytes the program may use for its values and its stack.
    max_memory: usize,

    /// Standard input and output; `Test.run-io` puts its own on top.
    pub consoles: Vec<Console>,
    /// The arguments of the program.
    pub program_args: Vec<String>,
}

/// The most bytes of the stack, if a quarter of the memory of the program is not less.
const MAX_STACK: usize = 256 << 20;
/// The least that the stack grows by.
const FIRST_FRAMES: usize = 1 << 10;

impl Machine {
    /// `check`: the checking mode of the garbage collector. It runs before every allocation and wipes what it
    /// frees, so that an object missing from the roots is noticed at once.
    pub fn new(p: &Program, check: bool) -> Result<Self, Error> {
        Machine::build(p, check).map_err(|e| *e)
    }

    fn build(p: &Program, check: bool) -> Result<Self, Box<Error>> {
        let mut p = p.clone();
        let functions = library::link(&mut p);
        let known = |name: &str| p.prelude[name];
        let mut m = Machine {
            lists: std::mem::take(&mut p.lists),
            nodes: Vec::new(),
            texts: std::mem::take(&mut p.texts),
            handlers: Vec::new(),
            ctors: Vec::new(),
            known: Known { cons: known("Cons"), some: known("Some"), pair: known("Pair"), ok: known("Ok"), err: known("Err") },
            prelude: HashMap::new(),
            prims: prims::table(),
            globals: Vec::new(),
            lits: Vec::new(),
            consts: Consts { unit: 0, bools: [0; 2], nil: 0, none: 0, orders: [0; 3], tip: 0 },
            heap: Heap::new(check),
            stack: Vec::new(),
            handles: Vec::new(),
            deeps: Vec::new(),
            mode: Mode::Return,
            c: 0,
            e: 0,
            v: Val::Int(0),
            th: 0,
            args: 0,
            io: 0,
            tmp: Vec::new(),
            prim: 0,
            max_stack: 0,
            functions: p.functions.clone(),
            modules: p.modules.clone(),
            waiting: None,
            answered: None,
            is_page: false,
            max_memory: usize::MAX,
            consoles: vec![Console::default()],
            program_args: Vec::new(),
        };
        for c in &p.ctors {
            let list = c.type_name == "List";
            m.ctors.push(CtorInfo { name: c.name.clone(), tag: c.tag, arity: c.arity, list, fields: c.fields.clone() });
        }
        for h in &p.handlers {
            let arms = h.ops.iter().map(|o| o.arm).chain(h.pure.map(|(c, _)| c));
            m.handlers.push(HandlerInfo {
                comp: h.comp,
                arms: arms.collect(),
                keys: h.ops.iter().map(|o| o.key).collect(),
                wraps: h.ops.iter().map(|o| o.wrap).collect(),
                pure: h.pure.map(|(_, wrap)| wrap),
            });
        }
        for i in 0..m.prims.len() {
            let name = m.prims[i].name;
            m.prims[i].key = m.key(name);
        }
        m.consts.unit = m.constant(known("Unit"))?;
        m.consts.bools = [m.constant(known("False"))?, m.constant(known("True"))?];
        m.consts.nil = m.constant(known("Nil"))?;
        m.consts.none = m.constant(known("None"))?;
        m.consts.orders = [m.constant(known("Lt"))?, m.constant(known("Eq"))?, m.constant(known("Gt"))?];
        m.consts.tip = m.alloc(kind::TREE, 0, 0)?;
        m.lits.push(m.consts.tip);
        // the globals first: a literal can be a function of the library
        for g in &p.globals {
            assert!((g.code as usize) < p.nodes.len(), "{} is not defined", g.name);
            let id = m.alloc(kind::DELAY, g.code, 1)?;
            m.globals.push(id);
        }
        let by_name: HashMap<&str, usize> = m.prims.iter().enumerate().map(|(i, p)| (p.name, i)).collect();
        let mut lits = Vec::new();
        m.nodes = p.nodes.clone();
        for l in &p.lits {
            let id = match l {
                Lit::Num(n) => m.int_object(n)?,
                Lit::Ratio(n, d) => m.new_q(&Q { n: n.clone(), d: d.clone() })?,
                Lit::Float(bits) => m.new_float(*bits)?,
                Lit::Text(s) => m.new_text(s)?,
                Lit::Con(c) if p.ctors[*c as usize].arity > 0 => m.alloc(kind::CONFN, *c, 0)?,
                // `#Map.empty` in the code of the library
                Lit::Con(c) if p.ctors[*c as usize].name == library::TIP => m.consts.tip,
                Lit::Con(c) => m.constant(*c)?,
                Lit::Op { key, arity } => m.operation(*key, *arity)?,
                Lit::Prim(i) => {
                    let prim = &p.prims[*i as usize];
                    match (functions.get(prim.name.as_str()), by_name.get(prim.name.as_str())) {
                        (Some(&g), _) => m.globals[g as usize],
                        (_, Some(&i)) => m.built_in(i)?,
                        _ => prims::dynamic(&mut m, &prim.name, prim.arity)?,
                    }
                }
            };
            m.lits.push(id);
            m.tmp.clear();
            lits.push(id);
        }
        // by the last part and by the full name (`Json.Null`)
        m.prelude = p.prelude;
        for i in m.prelude.values().copied().collect::<Vec<_>>() {
            m.prelude.insert(m.ctors[i as usize].name.to_string(), i);
        }
        // the nodes after those of the program (`delayed_call`) name objects already
        for n in &mut m.nodes[..p.nodes.len()] {
            match n {
                Code::Lit(i) => *i = lits[*i as usize],
                Code::Glob(g) => *g = m.globals[*g as usize],
                Code::IfLit { lit, .. } => *lit = lits[*lit as usize],
                _ => {}
            }
        }
        Ok(m)
    }

    /// The index in `texts` of the key of an operation.
    pub(crate) fn key(&mut self, name: &str) -> u32 {
        self.texts.iter().position(|t| t == name).unwrap_or_else(|| {
            self.texts.push(name.to_string());
            self.texts.len() - 1
        }) as u32
    }

    /// A constructor without fields, one object for each.
    pub(crate) fn constant(&mut self, c: u32) -> Result<Id, Box<Error>> {
        let aux = c << 16 | self.ctors[c as usize].tag as u32;
        let known = self.lits.iter().find(|&&id| self.heap.kind(id) == kind::CON && self.heap.aux(id) == aux);
        if let Some(&id) = known {
            return Ok(id);
        }
        let id = self.alloc(kind::CON, aux, 0)?;
        self.lits.push(id);
        Ok(id)
    }

    /// Evaluate a global to weak head normal form and return its text (`<function>` for a function). After an
    /// error the machine can be used again.
    pub fn run(&mut self, global: usize) -> Result<String, Error> {
        self.start(global);
        self.finish()?;
        Ok(match self.v {
            Val::Obj(id) => match self.heap.kind(id) {
                kind::CON => self.ctors[(self.heap.aux(id) >> 16) as usize].name.clone(),
                kind::BIG | kind::RATIO => self.q_of(self.v).unwrap().show(),
                kind::TEXT => self.str_of(id),
                _ => "<function>".to_string(),
            },
            Val::Int(n) => n.to_string(),
        })
    }

    /// Evaluate a global in full and return its text as `inspect` writes it; a text is returned as it is.
    pub fn show(&mut self, global: usize) -> Result<String, Error> {
        self.start_show(global).map_err(|e| *e)?;
        self.finish()?;
        Ok(self.text())
    }

    /// Run a global that is a computation: the operations of `Io` go to the host.
    pub fn run_io(&mut self, global: usize) -> Result<(), Error> {
        self.start_io(global).map_err(|e| *e)?;
        self.finish()
    }

    // The parts of these runs, for a caller that does the calls of the host: `start`, then `finish` until it gives
    // something else than `Error::Waiting`, then the value.

    pub(crate) fn start(&mut self, global: usize) {
        self.force(self.globals[global]);
    }

    pub(crate) fn start_show(&mut self, global: usize) -> Step {
        self.call_built_in(prims::DISPLAY, &[self.globals[global]])?;
        Ok(())
    }

    pub(crate) fn start_io(&mut self, global: usize) -> Step {
        self.push_base(Host::All)?;
        self.push(Frame::Exec)?;
        self.start(global);
        Ok(())
    }

    /// The value, if it is a text, or an empty one.
    pub(crate) fn text(&self) -> String {
        match self.v {
            Val::Obj(id) if self.heap.kind(id) == kind::TEXT => self.str_of(id),
            _ => String::new(),
        }
    }

    /// The value is a `Test`: whether it passed. Else the reason is evaluated next, if there is one.
    pub(crate) fn test_result(&mut self) -> TestResult {
        let Val::Obj(k) = self.v else { return TestResult::Failed };
        if self.heap.kind(k) != kind::CON || self.heap.aux(k) as u16 == 0 {
            return TestResult::Passed;
        }
        if self.heap.len(k) != 1 {
            return TestResult::Failed;
        }
        self.force(self.heap.slot(k, 0));
        TestResult::FailedWithReason
    }

    /// Run until the stack is empty, or until the host has something to do.
    pub(crate) fn finish(&mut self) -> Result<(), Error> {
        let mut last = match self.answered.take() {
            Some((waiting, answer)) => self.take_answer(waiting, answer),
            None => Ok(()),
        };
        loop {
            if last.is_ok() {
                last = self.run_steps();
            }
            match std::mem::replace(&mut last, Ok(())) {
                Ok(()) if self.mode == Mode::Wait => return Err(Error::Waiting),
                Ok(()) if self.stack.is_empty() && self.mode == Mode::Return => return Ok(()),
                Ok(()) => {}
                Err(e) => {
                    self.unwind();
                    return Err(*e);
                }
            }
        }
    }

    /// Set the registers to call a built-in.
    pub(crate) fn call_built_in(&mut self, prim: usize, args: &[Id]) -> Step {
        self.tmp.extend_from_slice(args);
        self.args = self.alloc(kind::FRAME, 0, args.len())?;
        for (i, &a) in args.iter().enumerate() {
            self.heap.set(self.args, i, a as u64);
        }
        self.v = Val::Obj(self.lits_prim(prim)?);
        self.tmp.clear();
        self.push(Frame::Apply(self.args))?;
        self.mode = Mode::Return;
        Ok(())
    }

    /// A thunk that calls the built-in `prim` with one argument, `()`: a constant that fails when it is used.
    pub(crate) fn delayed_call(&mut self, prim: u32) -> Result<Id, Box<Error>> {
        let f = self.lits_prim(prim as usize)?;
        self.lits.push(f);
        self.nodes.extend([Code::Lit(f), Code::Lit(self.consts.unit)]);
        let n = self.nodes.len() as u32;
        self.lists.push(n - 1);
        self.nodes.push(Code::App { f: n - 2, args: List { start: self.lists.len() as u32 - 1, len: 1 } });
        self.alloc(kind::DELAY, n, 1)
    }

    fn lits_prim(&mut self, prim: usize) -> Result<Id, Box<Error>> {
        self.alloc(kind::PRIM, prim as u32, 0)
    }

    /// End the program with R0001 when it needs more than this many bytes for its values and its stack.
    pub fn set_max_memory(&mut self, bytes: usize) {
        self.max_memory = bytes;
    }

    /// The heap may grow to this many times what the last collection found alive.
    pub fn set_gc_factor(&mut self, factor: f64) {
        self.heap.gc.factor = factor;
    }

    /// Let the checking mode collect before each `n`th allocation only, for programs that would take hours.
    pub fn set_check_interval(&mut self, n: u32) {
        assert!(self.heap.checking() && n > 0);
        self.heap.gc.check = n;
    }

    pub fn max_stack(&self) -> usize {
        self.max_stack
    }

    pub fn heap(&self) -> &Heap {
        &self.heap
    }

    /// Restore the thunks that were being evaluated, so that a failure leaves them evaluable again.
    fn unwind(&mut self) {
        while let Some(f) = self.stack.pop() {
            match f {
                Frame::Update(t) => self.heap.set_kind(t, kind::DELAY),
                Frame::Console => {
                    self.consoles.pop();
                }
                _ => {}
            }
        }
        self.handles.clear();
        self.deeps.clear();
        self.tmp.clear();
    }

    /// Run until the stack is empty, or for some steps. A browser starts with quickly compiled code and takes the
    /// optimized code only when a function is called again, so the loop must not run in one call. Counting only the
    /// thunks keeps the other steps fast (in Wasmtime, counting all of them cost a third of the time of fib).
    #[inline(never)]
    fn run_steps(&mut self) -> Step {
        let mut left = 1 << 14;
        loop {
            match self.mode {
                Mode::Eval => self.eval_step()?,
                Mode::Force => {
                    self.force_step()?;
                    left -= 1;
                    if left == 0 {
                        break;
                    }
                }
                Mode::Return => match self.stack.pop() {
                    Some(f) => self.return_step(f)?,
                    None => return Ok(()),
                },
                Mode::Exec => self.exec_step()?,
                Mode::Finish => self.finish_step()?,
                Mode::Wait => break,
            }
        }
        Ok(())
    }

    #[inline(always)]
    pub(crate) fn push(&mut self, f: Frame) -> Step {
        if self.stack.len() == self.stack.capacity() {
            self.more_stack()?;
        }
        self.stack.push(f);
        self.max_stack = self.max_stack.max(self.stack.len());
        Ok(())
    }

    /// Makes room for more frames: for twice as many, up to the limit of the stack.
    #[cold]
    #[inline(never)]
    fn more_stack(&mut self) -> Step {
        let (have, frame) = (self.stack.capacity(), size_of::<Frame>());
        let most = (MAX_STACK.min(self.max_memory / 4) / frame).max(FIRST_FRAMES);
        let more = have.max(FIRST_FRAMES).min(most.saturating_sub(have));
        if more == 0 {
            return fail_code("R0016", "the call stack overflowed (recursion is too deep)");
        }
        if !room::grow(&mut self.stack, more, FIRST_FRAMES.min(more)) {
            return out_of_memory();
        }
        self.heap.leave_room(self.max_memory, self.stack.capacity() * frame);
        Ok(())
    }

    #[inline(always)]
    pub(crate) fn alloc(&mut self, kind: u8, aux: u32, len: usize) -> Result<Id, Box<Error>> {
        match self.heap.alloc(kind, aux, len) {
            Some(id) => Ok(id),
            None => self.alloc_slow(kind, aux, len),
        }
    }

    #[cold]
    #[inline(never)]
    fn alloc_slow(&mut self, kind: u8, aux: u32, len: usize) -> Result<Id, Box<Error>> {
        let size = 1 + len;
        if self.heap.check_is_due() || !self.heap.next_run(size) {
            self.collect(size)?;
            if !self.heap.next_run(size) {
                self.heap.raise_limit(size);
                if !self.heap.next_run(size) {
                    return out_of_memory();
                }
            }
        }
        let id = self.heap.alloc(kind, aux, len).unwrap();
        if self.heap.checking() {
            self.heap.close_run();
        }
        Ok(id)
    }

    /// Free every object that cannot be reached from the globals, the literals, the registers, the stack and the
    /// new objects of a built-in. Texts and big integers are copied out of the heap while they are computed with.
    /// An error if there is no memory for `size` more words.
    fn collect(&mut self, size: usize) -> Step {
        let start = self.heap.begin();
        for &id in self.globals.iter().chain(&self.lits).chain(&self.tmp) {
            self.heap.mark_from(id);
        }
        // `th` is no root: the step after the one that sets it takes it before anything is allocated
        for id in [self.e, self.args, self.io] {
            self.heap.mark_from(id);
        }
        if let Val::Obj(id) = self.v {
            self.heap.mark_from(id);
        }
        for f in &self.stack {
            match *f {
                Frame::Update(id) | Frame::Apply(id) | Frame::Then(id) | Frame::Handle(id) => self.heap.mark_from(id),
                Frame::Args { env, .. } | Frame::Match { env, .. } => self.heap.mark_from(env),
                Frame::Prim { args, .. } | Frame::PrimDeep { args, .. } => self.heap.mark_from(args),
                Frame::PrimList { args, cell, .. } => {
                    self.heap.mark_from(args);
                    self.heap.mark_from(cell);
                }
                Frame::All { rest, results } => {
                    self.heap.mark_from(rest);
                    self.heap.mark_from(results);
                }
                Frame::Exec | Frame::Pure | Frame::Base(_) | Frame::Acted(_) | Frame::Console => {}
            }
        }
        // `seen` needs no roots: its objects are values that the argument of the built-in reaches
        for d in &self.deeps {
            for &id in &d.work {
                self.heap.mark_from(id);
            }
        }
        // a set takes about twice the size of its items
        let deep = |d: &Deep| (d.work.capacity() + 2 * d.seen.capacity()) * size_of::<Id>();
        let used = self.stack.len() * size_of::<Frame>() + self.deeps.iter().map(deep).sum::<usize>();
        if self.heap.finish(start, self.max_memory, used, size) { Ok(()) } else { out_of_memory() }
    }

    #[inline(always)]
    fn eval(&mut self, c: CodeId) {
        self.c = c;
        self.mode = Mode::Eval;
    }

    #[inline(always)]
    pub(crate) fn force(&mut self, th: Id) {
        self.th = th;
        self.mode = Mode::Force;
    }

    #[inline(always)]
    pub(crate) fn give(&mut self, v: Val) {
        self.v = v;
        self.mode = Mode::Return;
    }

    #[inline(always)]
    fn lookup(&self, depth: u32, idx: u32) -> Id {
        let mut env = self.e;
        for _ in 0..depth {
            env = self.heap.aux(env);
        }
        self.heap.slot(env, idx as usize)
    }

    #[inline(always)]
    fn item(&self, l: List, i: usize) -> CodeId {
        self.lists[l.start as usize + i]
    }

    /// An object for the code in the environment `e`, without evaluating it.
    #[inline(always)]
    fn delay(&mut self, c: CodeId) -> Result<Id, Box<Error>> {
        match self.nodes[c as usize] {
            Code::Ref { depth, idx } => Ok(self.lookup(depth, idx)),
            Code::Glob(id) | Code::Lit(id) => Ok(id),
            Code::Lam { .. } => self.with_env(kind::CLO, c),
            _ => self.with_env(kind::DELAY, c),
        }
    }

    /// A thunk or a function of the code `c` in the environment `e`.
    #[inline(always)]
    fn with_env(&mut self, kind: u8, c: CodeId) -> Result<Id, Box<Error>> {
        let id = self.alloc(kind, c, 1)?;
        self.heap.set(id, 0, self.e as u64);
        Ok(id)
    }

    /// Fill the slots of `args` with the delayed code of a list, from its item `skip` on.
    #[inline(always)]
    fn fill_args(&mut self, l: List, skip: usize, n: usize) -> Step {
        for i in 0..n {
            let c = self.item(l, skip + i);
            let x = self.delay(c)?;
            self.heap.set(self.args, i, x as u64);
        }
        Ok(())
    }

    /// The value of an object that is already evaluated.
    #[inline(always)]
    pub(crate) fn evaluated(&self, id: Id) -> Option<Val> {
        let id = self.heap.resolve(id);
        match self.heap.kind(id) {
            kind::DELAY | kind::BUSY => None,
            kind::INT => Some(Val::Int(self.heap.word(id, 0) as i64)),
            kind::FREE => panic!("object {id} was freed while it was in use"),
            _ => Some(Val::Obj(id)),
        }
    }

    /// The value of a variable or global if it is already evaluated.
    #[inline(always)]
    fn quick(&self, c: CodeId) -> Option<Val> {
        match self.nodes[c as usize] {
            Code::Ref { depth, idx } => self.evaluated(self.lookup(depth, idx)),
            Code::Glob(id) | Code::Lit(id) => self.evaluated(id),
            _ => None,
        }
    }

    /// The number of arguments a function still needs.
    #[inline(always)]
    fn missing(&self, f: Id) -> Option<usize> {
        let (aux, len) = (self.heap.aux(f), self.heap.len(f));
        match self.heap.kind(f) {
            kind::CLO => match self.nodes[aux as usize] {
                Code::Lam { arity, .. } => Some(arity as usize - (len - 1)),
                _ => unreachable!("a closure without a Lam"),
            },
            kind::PRIM => Some(self.prims[aux as usize].arity as usize - len),
            kind::CONFN => Some(self.ctors[aux as usize].arity as usize - len),
            _ => None,
        }
    }

    #[inline(always)]
    fn eval_step(&mut self) -> Step {
        let c = self.c;
        match self.nodes[c as usize] {
            Code::Ref { depth, idx } => self.force(self.lookup(depth, idx)),
            Code::Glob(id) | Code::Lit(id) => self.force(id),
            Code::App { f, args } => {
                // a function already known (an evaluated global, or a built-in): no frame for it
                let known = match self.nodes[f as usize] {
                    Code::Glob(id) | Code::Lit(id) => Some(self.heap.resolve(id)),
                    _ => None,
                };
                let n = args.len as usize;
                match known.and_then(|f| Some((f, self.missing(f)?))) {
                    Some((f, m)) => {
                        if n == 2 && m == 2 && self.heap.kind(f) == kind::PRIM {
                            if let Some(v) = self.fast_call(f, args) {
                                self.give(v);
                                return Ok(());
                            }
                        }
                        if n > m {
                            self.push(Frame::Args { skip: m as u16, app: c, env: self.e })?;
                        }
                        let n = n.min(m);
                        self.args = self.alloc(kind::FRAME, 0, n)?;
                        self.fill_args(args, 0, n)?;
                        self.v = Val::Obj(f);
                        self.apply()?;
                    }
                    None => {
                        self.push(Frame::Args { skip: 0, app: c, env: self.e })?;
                        self.eval(f);
                    }
                }
            }
            Code::Switch { scrut, .. }
            | Code::IfLit { scrut, .. }
            | Code::Select { scrut, .. }
            | Code::Seq { first: scrut, .. } => match self.quick(scrut) {
                Some(v) => {
                    self.v = v;
                    self.match_value(c)?;
                }
                None => {
                    self.push(Frame::Match { code: c, env: self.e })?;
                    self.eval(scrut);
                }
            },
            Code::Lam { .. } => {
                let f = self.with_env(kind::CLO, c)?;
                self.give(Val::Obj(f));
            }
            Code::Let { rhss, body } => {
                self.e = self.alloc(kind::FRAME, self.e, rhss.len as usize)?;
                for i in 0..rhss.len as usize {
                    let rhs = self.item(rhss, i);
                    let x = match self.nodes[rhs as usize] {
                        // refers to the group itself: stays lazy
                        Code::Ref { depth: 0, .. } => self.with_env(kind::DELAY, rhs)?,
                        _ => self.delay(rhs)?,
                    };
                    self.heap.set(self.e, i, x as u64);
                }
                self.eval(body);
            }
            Code::MkCon { ctor, args } => {
                let tag = self.ctors[ctor as usize].tag;
                self.args = self.alloc(kind::CON, ctor << 16 | tag as u32, args.len as usize)?;
                self.fill_args(args, 0, args.len as usize)?;
                self.give(Val::Obj(self.args));
            }
            Code::MkHandle(h) => {
                let n = self.handlers[h as usize].arms.len();
                self.args = self.alloc(kind::IO, crate::effects::io::HANDLE | h << 8, 1 + n)?;
                for i in 0..1 + n {
                    let h = &self.handlers[h as usize];
                    let x = self.delay(if i == 0 { h.comp } else { h.arms[i - 1] })?;
                    self.heap.set(self.args, i, x as u64);
                }
                self.give(Val::Obj(self.args));
            }
            Code::NoMatch(place) => {
                return fail(format!("no arm of `case` matched the value ({})", self.texts[place as usize]));
            }
        }
        Ok(())
    }

    /// A built-in on two integers that are both known: no thunks and no frame of arguments.
    #[inline(always)]
    fn fast_call(&self, f: Id, args: List) -> Option<Val> {
        let fast = self.prims[self.heap.aux(f) as usize].fast?;
        match (self.quick(self.item(args, 0))?, self.quick(self.item(args, 1))?) {
            (Val::Int(a), Val::Int(b)) => self.compute(fast, a, b),
            _ => None,
        }
    }

    /// `None` when the result does not fit in i64.
    #[inline(always)]
    fn compute(&self, fast: Fast, a: i64, b: i64) -> Option<Val> {
        Some(match fast {
            Fast::Add => Val::Int(a.checked_add(b)?),
            Fast::Sub => Val::Int(a.checked_sub(b)?),
            Fast::Mul => Val::Int(a.checked_mul(b)?),
            Fast::Eq => self.bool(a == b),
            Fast::Lt => self.bool(a < b),
            Fast::Gt => self.bool(a > b),
            Fast::Le => self.bool(a <= b),
            Fast::Ge => self.bool(a >= b),
            Fast::Compare => self.order(a.cmp(&b)),
        })
    }

    #[inline(always)]
    pub(crate) fn order(&self, o: Ordering) -> Val {
        Val::Obj(self.consts.orders[(o as i8 + 1) as usize])
    }

    #[inline(always)]
    fn force_step(&mut self) -> Step {
        let t = self.heap.resolve(self.th);
        match self.heap.kind(t) {
            kind::DELAY => {
                let (c, env) = (self.heap.aux(t), self.heap.slot(t, 0));
                // tail position: if the frame below updates another thunk, this thunk gets the same value
                if let Some(&Frame::Update(below)) = self.stack.last() {
                    self.heap.overwrite(t, kind::IND, below as u64);
                } else {
                    self.push(Frame::Update(t))?;
                    self.heap.set_kind(t, kind::BUSY);
                }
                self.e = env;
                self.eval(c);
            }
            kind::BUSY => {
                return fail_code("R0004", "the value requires its own result to be computed (infinite loop)");
            }
            _ => {
                let v = self.evaluated(t).unwrap();
                self.give(v);
            }
        }
        Ok(())
    }

    #[inline(always)]
    fn return_step(&mut self, f: Frame) -> Step {
        match f {
            Frame::Update(t) => match self.v {
                Val::Int(n) => self.heap.overwrite(t, kind::INT, n as u64),
                Val::Obj(id) => self.heap.overwrite(t, kind::IND, id as u64),
            },
            Frame::Apply(args) => {
                self.args = args;
                self.apply()?;
            }
            Frame::Args { skip, app, env } => {
                let Code::App { args, .. } = self.nodes[app as usize] else { unreachable!() };
                let (skip, n) = (skip as usize, args.len as usize);
                self.e = env;
                self.args = self.alloc(kind::FRAME, 0, n - skip)?;
                self.fill_args(args, skip, n - skip)?;
                self.apply()?;
            }
            Frame::Prim { prim, i, args } => {
                self.args = args;
                self.prim_from(prim, i as usize + 1)?;
            }
            Frame::PrimList { prim, i, heads, args, cell } => {
                self.args = args;
                if self.prim_list(prim, i, heads, cell)? {
                    self.prim_from(prim, i as usize + 1)?;
                }
            }
            Frame::PrimDeep { prim, i, args } => {
                self.args = args;
                if self.prim_deep(prim, i)? {
                    self.prim_from(prim, i as usize + 1)?;
                }
            }
            Frame::Match { code, env } => {
                self.e = env;
                self.match_value(code)?;
            }
            f => self.return_to_effect(f)?,
        }
        Ok(())
    }

    /// The tag of a value that `case` can take apart.
    #[inline(always)]
    fn tag(&self, v: Val) -> Option<(Id, u16)> {
        let Val::Obj(k) = v else { return None };
        match self.heap.kind(k) {
            kind::CON => Some((k, self.heap.aux(k) as u16)),
            // to the code of the library a tree is a value of two constructors
            kind::TREE => Some((k, (self.heap.len(k) > 0) as u16)),
            _ => None,
        }
    }

    /// Go on with the arm of the `Switch`, `IfLit` or `Select` that the value `v` selects, in the environment `e`.
    #[inline(always)]
    fn match_value(&mut self, code: CodeId) -> Step {
        let next = match self.nodes[code as usize] {
            Code::Switch { tag, nfields, on_match, on_fail, .. } => {
                let Some((k, t)) = self.tag(self.v) else {
                    return fail(format!("`case` expected a value built by a constructor but got {}", self.kind_name(self.v)));
                };
                if t != tag {
                    on_fail
                } else {
                    if nfields > 0 {
                        // `v` keeps the constructor alive
                        self.e = self.alloc(kind::FRAME, self.e, nfields as usize)?;
                        self.heap.copy(k, 0, self.e, 0, nfields as usize);
                    }
                    on_match
                }
            }
            Code::Select { arms, .. } => {
                let Some((k, tag)) = self.tag(self.v) else {
                    // a function in the form of its arms
                    self.args = self.alloc(kind::FRAME, 0, arms.len as usize)?;
                    self.fill_args(arms, 0, arms.len as usize)?;
                    return self.apply();
                };
                let n = self.heap.len(k);
                let arm = self.item(arms, tag as usize);
                match self.nodes[arm as usize] {
                    _ if n == 0 => arm,
                    Code::Lam { arity, body } if arity as usize == n => {
                        self.e = self.alloc(kind::FRAME, self.e, n)?;
                        self.heap.copy(k, 0, self.e, 0, n);
                        body
                    }
                    _ => {
                        let fields = self.alloc(kind::FRAME, 0, n)?;
                        self.heap.copy(k, 0, fields, 0, n);
                        self.push(Frame::Apply(fields))?;
                        arm
                    }
                }
            }
            Code::IfLit { lit, on_match, on_fail, .. } => {
                let lit = self.evaluated(lit).unwrap();
                if self.equal(self.v, lit)? { on_match } else { on_fail }
            }
            Code::Seq { then, .. } => then,
            _ => unreachable!(),
        };
        self.eval(next);
        Ok(())
    }

    /// Apply the function `v` to the frame `args`, which nothing else refers to.
    #[inline(always)]
    pub(crate) fn apply(&mut self) -> Step {
        let no_function = "tried to apply arguments to a value that is not a function";
        let Val::Obj(f) = self.v else { return fail_code("R0005", no_function) };
        let Some(missing) = self.missing(f) else { return fail_code("R0005", no_function) };
        let (kind, aux, len, n) = (self.heap.kind(f), self.heap.aux(f), self.heap.len(f), self.heap.len(self.args));
        if n < missing {
            let g = self.alloc(kind, aux, len + n)?;
            self.heap.copy(f, 0, g, 0, len);
            self.heap.copy(self.args, 0, g, len, n);
            self.give(Val::Obj(g));
            return Ok(());
        }
        if n > missing {
            let rest = self.alloc(kind::FRAME, 0, n - missing)?;
            self.heap.copy(self.args, missing, rest, 0, n - missing);
            self.push(Frame::Apply(rest))?;
        }
        // the first slot of a closure is its environment
        let have = if kind == kind::CLO { len - 1 } else { len };
        if have > 0 || n > missing {
            let all = self.alloc(kind::FRAME, 0, have + missing)?;
            self.heap.copy(f, len - have, all, 0, have);
            self.heap.copy(self.args, 0, all, have, missing);
            self.args = all;
        }
        match kind {
            kind::CLO => {
                let Code::Lam { body, .. } = self.nodes[aux as usize] else { unreachable!() };
                // the frame of arguments becomes the environment of the body
                self.heap.set_aux(self.args, self.heap.slot(f, 0));
                self.e = self.args;
                self.eval(body);
            }
            kind::PRIM if self.prims[aux as usize].action => {
                // the frame of arguments becomes the computation
                self.heap.set_kind(self.args, kind::IO);
                self.heap.set_aux(self.args, crate::effects::io::ACT | aux << 8);
                self.give(Val::Obj(self.args));
            }
            kind::PRIM => self.prim_from(aux as u16, 0)?,
            _ => {
                // the frame of arguments becomes the constructor's value
                self.heap.set_kind(self.args, kind::CON);
                self.heap.set_aux(self.args, aux << 16 | self.ctors[aux as usize].tag as u32);
                self.give(Val::Obj(self.args));
            }
        }
        Ok(())
    }

    /// Evaluate the arguments of a built-in in the frame `args` from position `i`, then call it.
    #[inline(always)]
    pub(crate) fn prim_from(&mut self, prim: u16, i: usize) -> Step {
        let info = self.prims[prim as usize];
        if info.modes != 0 {
            for i in i..info.arity as usize {
                let t = self.heap.slot(self.args, i);
                match info.modes >> (4 * i) & 15 {
                    prims::LAZY => {}
                    prims::WHNF => {
                        if self.evaluated(t).is_none() {
                            self.push(Frame::Prim { prim, i: i as u8, args: self.args })?;
                            self.force(t);
                            return Ok(());
                        }
                    }
                    prims::DEEP => {
                        self.deeps.push(Deep { work: vec![t], ..Deep::default() });
                        if !self.prim_deep(prim, i as u8)? {
                            return Ok(());
                        }
                    }
                    prims::CELLS | prims::ELEMENTS => {
                        if !self.prim_list(prim, i as u8, false, t)? {
                            return Ok(());
                        }
                    }
                    _ => unreachable!(),
                }
            }
        }
        if let Some(fast) = info.fast {
            let arg = |i| self.evaluated(self.heap.slot(self.args, i));
            if let (Some(Val::Int(a)), Some(Val::Int(b))) = (arg(0), arg(1)) {
                if let Some(v) = self.compute(fast, a, b) {
                    self.give(v);
                    return Ok(());
                }
            }
        }
        self.prim = prim;
        (info.call)(self)?;
        self.tmp.clear();
        Ok(())
    }

    /// Evaluate the list `i` of a built-in from this cell on. `false`: something has to be evaluated first.
    fn prim_list(&mut self, prim: u16, i: u8, mut heads: bool, mut cell: Id) -> Result<bool, Box<Error>> {
        let elements = self.prims[prim as usize].modes >> (4 * i) & 15 == prims::ELEMENTS;
        loop {
            let wait = match self.evaluated(cell) {
                None => cell,
                Some(Val::Obj(k)) if self.heap.len(k) == 2 => {
                    let head = self.heap.slot(k, 0);
                    if heads && self.evaluated(head).is_none() {
                        head
                    } else {
                        cell = self.heap.slot(k, 1);
                        continue;
                    }
                }
                Some(_) if elements && !heads => {
                    heads = true;
                    cell = self.heap.slot(self.args, i as usize);
                    continue;
                }
                Some(_) => return Ok(true),
            };
            self.push(Frame::PrimList { prim, i, heads, args: self.args, cell })?;
            self.force(wait);
            return Ok(false);
        }
    }

    /// Evaluate what is left of the last of `deeps`. `false`: something has to be evaluated first.
    fn prim_deep(&mut self, prim: u16, i: u8) -> Result<bool, Box<Error>> {
        let mut d = self.deeps.pop().unwrap();
        while let Some(id) = d.work.pop() {
            if d.seen.len() == d.seen.capacity() && d.seen.try_reserve(d.seen.len().max(16)).is_err() {
                return out_of_memory();
            }
            match self.evaluated(id) {
                None => {
                    d.work.push(id);
                    self.deeps.push(d);
                    self.push(Frame::PrimDeep { prim, i, args: self.args })?;
                    self.force(id);
                    return Ok(false);
                }
                Some(Val::Int(_)) => {}
                Some(Val::Obj(x)) => match self.heap.kind(x) {
                    kind::CON | kind::ARRAY if self.heap.len(x) > 0 && d.seen.insert(x) => {
                        for i in (0..self.heap.len(x)).rev() {
                            room::push(&mut d.work, self.heap.slot(x, i))?;
                        }
                    }
                    // left, key, value, right
                    kind::TREE if self.heap.len(x) > 0 && d.seen.insert(x) => {
                        for i in [3, 1, 0, 2] {
                            room::push(&mut d.work, self.heap.slot(x, i))?;
                        }
                    }
                    _ => {}
                },
            }
        }
        Ok(true)
    }

    // ---------------- numbers ----------------

    /// A copy of an integer as a big integer.
    pub(crate) fn big(&self, v: Val) -> Option<BigInt> {
        match v {
            Val::Int(n) => Some(n.into()),
            Val::Obj(id) if self.heap.kind(id) == kind::BIG => {
                let digits = (0..self.heap.len(id)).flat_map(|i| {
                    let w = self.heap.word(id, i);
                    [w as u32, (w >> 32) as u32]
                });
                let sign = if self.heap.aux(id) == 1 { Sign::Minus } else { Sign::Plus };
                Some(BigInt::from_biguint(sign, BigUint::new(digits.collect())))
            }
            Val::Obj(_) => None,
        }
    }

    /// The value of a big integer: a `BIG` object only if it does not fit in i64, so equal integers have one form.
    pub(crate) fn integer(&mut self, n: &BigInt) -> Result<Val, Box<Error>> {
        if let Ok(n) = i64::try_from(n) {
            return Ok(Val::Int(n));
        }
        let (sign, digits) = n.to_u64_digits();
        self.check_room(digits.len())?;
        let id = self.alloc(kind::BIG, (sign == Sign::Minus) as u32, digits.len())?;
        for (i, d) in digits.into_iter().enumerate() {
            self.heap.set(id, i, d);
        }
        Ok(Val::Obj(id))
    }

    /// An error if an object cannot have this many slots, or if the memory is used up.
    pub(crate) fn check_room(&self, slots: usize) -> Step {
        if slots > MAX_SLOTS || slots > self.max_memory / 8 { out_of_memory() } else { Ok(()) }
    }

    #[inline(always)]
    pub(crate) fn bool(&self, b: bool) -> Val {
        Val::Obj(self.consts.bools[b as usize])
    }

    /// Whether a value is the literal of a pattern.
    #[inline(always)]
    fn equal(&self, a: Val, lit: Val) -> Result<bool, Box<Error>> {
        if let (Val::Int(x), Val::Int(y)) = (a, lit) {
            return Ok(x == y);
        }
        if let (Some(x), Some(y)) = (self.q_of(a), self.q_of(lit)) {
            return Ok(x == y);
        }
        if let (Val::Obj(x), Val::Obj(y)) = (a, lit) {
            match (self.heap.kind(x), self.heap.kind(y)) {
                (kind::TEXT, kind::TEXT) => return Ok(self.heap.same_text(x, y)),
                (kind::FLOAT, kind::FLOAT) => {
                    return Ok(f64::from_bits(self.heap.word(x, 0)) == f64::from_bits(self.heap.word(y, 0)));
                }
                _ => {}
            }
        }
        fail(format!("`case` compared {} with a literal", self.kind_name(a)))
    }
}
