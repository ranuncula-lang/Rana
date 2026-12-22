//! The abstract machine (docs/implementation.md, section 7; rana/shared/src/main/scala/rana/eval/Machine.scala).
//!
//! Evaluation is call-by-need. The stack is a vector, so the depth of the program's recursion is limited by
//! memory only and never uses the stack of Rust. The registers are the mode, the current code and environment
//! (`c`, `e`), the value (`v`), the thunk to force (`th`) and the frame of arguments being built or used (`args`).
//!
//! An allocation may free every object that is not reachable from the stack, the registers and the globals. So no
//! function keeps the index of an object only in a local variable across `alloc`.

use crate::code::{self, Code, CodeId, List, Lit, Prim, Program};
use crate::heap::{kind, Heap, Id, MAX_SLOTS};
use num_bigint::{BigInt, BigUint, Sign};
use std::cmp::Ordering;
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// R0004 of Rana.
    InfiniteLoop,
    /// R0005 of Rana.
    NotAFunction,
    NotAConstructor,
    NotANumber,
    Overflow,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(match self {
            Error::InfiniteLoop => "the value requires its own result to be computed (infinite loop)",
            Error::NotAFunction => "tried to apply arguments to a value that is not a function",
            Error::NotAConstructor => "`case` expected a value built by a constructor",
            Error::NotANumber => "a built-in function or a literal pattern expected a number",
            Error::Overflow => "a number is too large",
        })
    }
}

type Step = Result<(), Error>;

/// A value in weak head normal form. Integers stay out of the heap until they are stored in a thunk.
#[derive(Clone, Copy, Debug)]
enum Val {
    Int(i64),
    Obj(Id),
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    /// Evaluate the code `c` in `e`.
    Eval,
    /// Evaluate the thunk `th` in tail position.
    Force,
    /// Give the value `v` to the frame on top.
    Return,
}

/// What waits for a value.
#[derive(Clone, Copy)]
enum Frame {
    /// Store the value in this thunk.
    Update(Id),
    /// Apply the value to this frame of arguments.
    Apply(Id),
    /// Apply the value to the arguments of this `App`, from `skip` on, still to be made into thunks.
    Args { skip: u16, app: CodeId, env: Id },
    /// The strict argument `i` of a built-in is known: go on with the next.
    Prim { prim: Prim, i: u8, args: Id },
    /// `Switch` or `IfLit`.
    Match { code: CodeId, env: Id },
}

pub struct Machine {
    lists: Vec<CodeId>,
    /// The program's nodes; `Lit`, `Glob` and `IfLit` name heap objects here, not entries of the program's tables.
    nodes: Vec<Code>,
    ctors: Vec<code::Ctor>,
    /// The thunks of the globals and the literals: always reachable.
    globals: Vec<Id>,
    lits: Vec<Id>,
    /// `False` and `True`.
    bools: [Id; 2],

    heap: Heap,
    stack: Vec<Frame>,
    mode: Mode,
    c: CodeId,
    e: Id,
    v: Val,
    th: Id,
    args: Id,
    max_stack: usize,
}

impl Machine {
    /// `check`: the checking mode of the garbage collector. It runs before every allocation and wipes what it
    /// frees, so that an object missing from the roots is noticed at once.
    pub fn new(p: &Program, check: bool) -> Self {
        let mut m = Machine {
            lists: p.lists.clone(),
            nodes: Vec::new(),
            ctors: p.ctors.clone(),
            globals: Vec::new(),
            lits: Vec::new(),
            bools: [0; 2],
            heap: Heap::new(check),
            stack: Vec::new(),
            mode: Mode::Return,
            c: 0,
            e: 0,
            v: Val::Int(0),
            th: 0,
            args: 0,
            max_stack: 0,
        };
        for l in &p.lits {
            let id = match l {
                Lit::Num(n) => m.number(n),
                Lit::Prim(f) => m.alloc(kind::PRIM, *f as u32, 0),
                Lit::Con(c) => m.constructor(*c),
            };
            m.lits.push(id);
        }
        for (i, c) in [code::FALSE, code::TRUE].into_iter().enumerate() {
            m.bools[i] = m.constructor(c);
        }
        for g in &p.globals {
            assert!((g.code as usize) < p.nodes.len(), "{} is not defined", g.name);
            let id = m.alloc(kind::DELAY, g.code, 1);
            m.globals.push(id);
        }
        m.nodes = p.nodes.iter().map(|&n| match n {
            Code::Lit(i) => Code::Lit(m.lits[i as usize]),
            Code::Glob(g) => Code::Glob(m.globals[g as usize]),
            Code::IfLit { scrut, lit, on_match, on_fail } => {
                Code::IfLit { scrut, lit: m.lits[lit as usize], on_match, on_fail }
            }
            n => n,
        }).collect();
        m
    }

    /// A constructor without fields as a value, or one with fields as a function.
    fn constructor(&mut self, c: u32) -> Id {
        let (tag, arity) = (self.ctors[c as usize].tag, self.ctors[c as usize].arity);
        if arity == 0 { self.alloc(kind::CON, c << 16 | tag as u32, 0) } else { self.alloc(kind::CONFN, c, 0) }
    }

    /// Evaluate a global to weak head normal form and return its text. After an error the machine can be used again.
    pub fn run(&mut self, global: usize) -> Result<String, Error> {
        self.th = self.globals[global];
        self.mode = Mode::Force;
        match self.run_loop() {
            Ok(()) => Ok(self.show()),
            Err(e) => {
                self.unwind();
                Err(e)
            }
        }
    }

    /// The heap may grow to this many times what the last collection found alive.
    pub fn set_gc_factor(&mut self, factor: f64) {
        self.heap.gc.factor = factor;
    }

    pub fn max_stack(&self) -> usize {
        self.max_stack
    }

    pub fn heap(&self) -> &Heap {
        &self.heap
    }

    fn show(&self) -> String {
        match self.v {
            Val::Int(n) => n.to_string(),
            Val::Obj(id) => match self.heap.kind(id) {
                kind::CON => self.ctors[(self.heap.aux(id) >> 16) as usize].name.to_string(),
                kind::BIG => self.big(self.v).unwrap().to_string(),
                _ => "<function>".to_string(),
            },
        }
    }

    /// Restore the thunks that were being evaluated, so that a failure leaves them evaluable again.
    fn unwind(&mut self) {
        while let Some(f) = self.stack.pop() {
            if let Frame::Update(t) = f {
                self.heap.set_kind(t, kind::DELAY);
            }
        }
    }

    fn run_loop(&mut self) -> Step {
        loop {
            match self.mode {
                Mode::Eval => self.eval_step()?,
                Mode::Force => self.force_step()?,
                Mode::Return => match self.stack.pop() {
                    Some(f) => self.return_step(f)?,
                    None => return Ok(()),
                },
            }
        }
    }

    #[inline(always)]
    fn push(&mut self, f: Frame) {
        self.stack.push(f);
        self.max_stack = self.max_stack.max(self.stack.len());
    }

    #[inline(always)]
    fn alloc(&mut self, kind: u8, aux: u32, len: usize) -> Id {
        match self.heap.alloc(kind, aux, len) {
            Some(id) => id,
            None => self.alloc_slow(kind, aux, len),
        }
    }

    #[cold]
    #[inline(never)]
    fn alloc_slow(&mut self, kind: u8, aux: u32, len: usize) -> Id {
        let size = 1 + len;
        if self.heap.checking() || !self.heap.next_run(size) {
            self.collect();
            if !self.heap.next_run(size) {
                self.heap.raise_limit(size);
                assert!(self.heap.next_run(size));
            }
        }
        let id = self.heap.alloc(kind, aux, len).unwrap();
        if self.heap.checking() {
            self.heap.close_run();
        }
        id
    }

    /// Free every object that cannot be reached from the globals, the literals, the registers and the stack. The
    /// built-ins need no roots of their own: their arguments are in the frame `args`, and big integers are copied
    /// out of the heap while they are computed with.
    fn collect(&mut self) {
        let start = self.heap.begin();
        for &id in self.globals.iter().chain(&self.lits).chain(&self.bools) {
            self.heap.mark_from(id);
        }
        // `th` is no root: the step after the one that sets it takes it before anything is allocated
        for id in [self.e, self.args] {
            self.heap.mark_from(id);
        }
        if let Val::Obj(id) = self.v {
            self.heap.mark_from(id);
        }
        for f in &self.stack {
            match *f {
                Frame::Update(id) | Frame::Apply(id) => self.heap.mark_from(id),
                Frame::Args { env, .. } | Frame::Match { env, .. } => self.heap.mark_from(env),
                Frame::Prim { args, .. } => self.heap.mark_from(args),
            }
        }
        self.heap.finish(start);
    }

    #[inline(always)]
    fn eval(&mut self, c: CodeId) {
        self.c = c;
        self.mode = Mode::Eval;
    }

    #[inline(always)]
    fn force(&mut self, th: Id) {
        self.th = th;
        self.mode = Mode::Force;
    }

    #[inline(always)]
    fn give(&mut self, v: Val) {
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
    fn delay(&mut self, c: CodeId) -> Id {
        match self.nodes[c as usize] {
            Code::Ref { depth, idx } => self.lookup(depth, idx),
            Code::Glob(id) | Code::Lit(id) => id,
            Code::Lam { .. } => self.with_env(kind::CLO, c),
            _ => self.with_env(kind::DELAY, c),
        }
    }

    /// A thunk or a function of the code `c` in the environment `e`.
    #[inline(always)]
    fn with_env(&mut self, kind: u8, c: CodeId) -> Id {
        let id = self.alloc(kind, c, 1);
        self.heap.set(id, 0, self.e as u64);
        id
    }

    /// Fill the slots of `args` with the delayed code of a list, from its item `skip` on.
    #[inline(always)]
    fn fill_args(&mut self, l: List, skip: usize, n: usize) {
        for i in 0..n {
            let c = self.item(l, skip + i);
            let x = self.delay(c);
            self.heap.set(self.args, i, x as u64);
        }
    }

    /// The value of an object that is already evaluated.
    #[inline(always)]
    fn evaluated(&self, id: Id) -> Option<Val> {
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
            Code::Glob(id) => self.evaluated(id),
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
            kind::PRIM => Some(Prim::ARITY - len),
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
                        if n > m {
                            self.push(Frame::Args { skip: m as u16, app: c, env: self.e });
                        }
                        let n = n.min(m);
                        self.args = self.alloc(kind::FRAME, 0, n);
                        self.fill_args(args, 0, n);
                        self.v = Val::Obj(f);
                        self.apply()?;
                    }
                    None => {
                        self.push(Frame::Args { skip: 0, app: c, env: self.e });
                        self.eval(f);
                    }
                }
            }
            Code::Switch { scrut, .. } | Code::IfLit { scrut, .. } => match self.quick(scrut) {
                Some(v) => {
                    self.v = v;
                    self.match_value(c)?;
                }
                None => {
                    self.push(Frame::Match { code: c, env: self.e });
                    self.eval(scrut);
                }
            },
            Code::Lam { .. } => {
                let f = self.with_env(kind::CLO, c);
                self.give(Val::Obj(f));
            }
            Code::Let { rhss, body } => {
                self.e = self.alloc(kind::FRAME, self.e, rhss.len as usize);
                for i in 0..rhss.len as usize {
                    let rhs = self.item(rhss, i);
                    let x = match self.nodes[rhs as usize] {
                        // refers to the group itself: stays lazy
                        Code::Ref { depth: 0, .. } => self.with_env(kind::DELAY, rhs),
                        _ => self.delay(rhs),
                    };
                    self.heap.set(self.e, i, x as u64);
                }
                self.eval(body);
            }
            Code::MkCon { ctor, args } => {
                let tag = self.ctors[ctor as usize].tag;
                self.args = self.alloc(kind::CON, ctor << 16 | tag as u32, args.len as usize);
                self.fill_args(args, 0, args.len as usize);
                self.give(Val::Obj(self.args));
            }
        }
        Ok(())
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
                    self.push(Frame::Update(t));
                    self.heap.set_kind(t, kind::BUSY);
                }
                self.e = env;
                self.eval(c);
            }
            kind::BUSY => return Err(Error::InfiniteLoop),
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
                self.args = self.alloc(kind::FRAME, 0, n - skip);
                self.fill_args(args, skip, n - skip);
                self.apply()?;
            }
            Frame::Prim { prim, i, args } => {
                self.args = args;
                self.prim_from(prim, i as usize + 1)?;
            }
            Frame::Match { code, env } => {
                self.e = env;
                self.match_value(code)?;
            }
        }
        Ok(())
    }

    /// Go on with the arm of the `Switch` or `IfLit` that the value `v` selects, in the environment `e`.
    #[inline(always)]
    fn match_value(&mut self, code: CodeId) -> Step {
        let next = match self.nodes[code as usize] {
            Code::Switch { tag, nfields, on_match, on_fail, .. } => {
                let Val::Obj(k) = self.v else { return Err(Error::NotAConstructor) };
                if self.heap.kind(k) != kind::CON {
                    return Err(Error::NotAConstructor);
                }
                if self.heap.aux(k) as u16 != tag {
                    on_fail
                } else {
                    if nfields > 0 {
                        // `v` keeps the constructor alive
                        self.e = self.alloc(kind::FRAME, self.e, nfields as usize);
                        self.heap.copy(k, 0, self.e, 0, nfields as usize);
                    }
                    on_match
                }
            }
            Code::IfLit { lit, on_match, on_fail, .. } => {
                let lit = self.evaluated(lit).unwrap();
                if self.equal(self.v, lit)? { on_match } else { on_fail }
            }
            _ => unreachable!(),
        };
        self.eval(next);
        Ok(())
    }

    /// Apply the function `v` to the frame `args`, which nothing else refers to.
    #[inline(always)]
    fn apply(&mut self) -> Step {
        let Val::Obj(f) = self.v else { return Err(Error::NotAFunction) };
        let Some(missing) = self.missing(f) else { return Err(Error::NotAFunction) };
        let (kind, aux, len, n) = (self.heap.kind(f), self.heap.aux(f), self.heap.len(f), self.heap.len(self.args));
        if n < missing {
            let g = self.alloc(kind, aux, len + n);
            self.heap.copy(f, 0, g, 0, len);
            self.heap.copy(self.args, 0, g, len, n);
            self.give(Val::Obj(g));
            return Ok(());
        }
        if n > missing {
            let rest = self.alloc(kind::FRAME, 0, n - missing);
            self.heap.copy(self.args, missing, rest, 0, n - missing);
            self.push(Frame::Apply(rest));
        }
        // the first slot of a closure is its environment
        let have = if kind == kind::CLO { len - 1 } else { len };
        if have > 0 || n > missing {
            let all = self.alloc(kind::FRAME, 0, have + missing);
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
            kind::PRIM => self.prim_from(Prim::ALL[aux as usize], 0)?,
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
    fn prim_from(&mut self, prim: Prim, i: usize) -> Step {
        for i in i..Prim::ARITY {
            let t = self.heap.slot(self.args, i);
            if self.evaluated(t).is_none() {
                self.push(Frame::Prim { prim, i: i as u8, args: self.args });
                self.force(t);
                return Ok(());
            }
        }
        let a = self.evaluated(self.heap.slot(self.args, 0)).unwrap();
        let b = self.evaluated(self.heap.slot(self.args, 1)).unwrap();
        let v = self.call(prim, a, b)?;
        self.give(v);
        Ok(())
    }

    #[inline(always)]
    fn call(&mut self, prim: Prim, a: Val, b: Val) -> Result<Val, Error> {
        if let (Val::Int(x), Val::Int(y)) = (a, b) {
            let r = match prim {
                Prim::Add => x.checked_add(y),
                Prim::Sub => x.checked_sub(y),
                Prim::Mul => x.checked_mul(y),
                Prim::Lt => return Ok(self.bool(x < y)),
                Prim::Eq => return Ok(self.bool(x == y)),
            };
            if let Some(n) = r {
                return Ok(Val::Int(n));
            }
        }
        self.call_big(prim, a, b)
    }

    /// The built-ins on integers that do not fit in i64, or whose result does not.
    #[cold]
    #[inline(never)]
    fn call_big(&mut self, prim: Prim, a: Val, b: Val) -> Result<Val, Error> {
        let (x, y) = (self.big(a)?, self.big(b)?);
        // `x` and `y` are copies outside the heap: the allocation of the result may free `a` and `b`
        match prim {
            Prim::Add => self.integer(&(x + y)),
            Prim::Sub => self.integer(&(x - y)),
            Prim::Mul => self.integer(&(x * y)),
            Prim::Lt => Ok(self.bool(x.cmp(&y) == Ordering::Less)),
            Prim::Eq => Ok(self.bool(x == y)),
        }
    }

    /// A copy of an integer as a big integer.
    fn big(&self, v: Val) -> Result<BigInt, Error> {
        match v {
            Val::Int(n) => Ok(n.into()),
            Val::Obj(id) if self.heap.kind(id) == kind::BIG => {
                let digits = (0..self.heap.len(id)).flat_map(|i| {
                    let w = self.heap.word(id, i);
                    [w as u32, (w >> 32) as u32]
                });
                let sign = if self.heap.aux(id) == 1 { Sign::Minus } else { Sign::Plus };
                Ok(BigInt::from_biguint(sign, BigUint::new(digits.collect())))
            }
            Val::Obj(_) => Err(Error::NotANumber),
        }
    }

    /// The value of a big integer: a `BIG` object only if it does not fit in i64, so equal integers have one form.
    fn integer(&mut self, n: &BigInt) -> Result<Val, Error> {
        if let Ok(n) = i64::try_from(n) {
            return Ok(Val::Int(n));
        }
        let (sign, digits) = n.to_u64_digits();
        if digits.len() > MAX_SLOTS {
            return Err(Error::Overflow);
        }
        let id = self.alloc(kind::BIG, (sign == Sign::Minus) as u32, digits.len());
        for (i, d) in digits.into_iter().enumerate() {
            self.heap.set(id, i, d);
        }
        Ok(Val::Obj(id))
    }

    #[inline(always)]
    fn bool(&self, b: bool) -> Val {
        Val::Obj(self.bools[b as usize])
    }

    #[inline(always)]
    fn equal(&self, a: Val, b: Val) -> Result<bool, Error> {
        match (a, b) {
            (Val::Int(x), Val::Int(y)) => Ok(x == y),
            _ => Ok(self.big(a)? == self.big(b)?),
        }
    }

    /// An object for a literal.
    fn number(&mut self, n: &BigInt) -> Id {
        match self.integer(n).expect("a literal that fits in the heap") {
            Val::Obj(id) => id,
            Val::Int(n) => {
                let id = self.alloc(kind::INT, 0, 1);
                self.heap.set(id, 0, n as u64);
                id
            }
        }
    }
}
