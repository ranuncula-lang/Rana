//! Running computations (`Eff`): `Machine.execStep`, `invoke` and `effRetStep` of the Scala version.
//!
//! They run on the stack of the machine. An operation cuts the frames from its handler up to the top out of the
//! stack and keeps them in a `RESUME` object, which the garbage collector marks through like any other. A
//! resumption is used at most once, so its frames are copied back and never read again.

use crate::heap::{kind, Id};
use crate::machine::{Error, fail, fail_code, unsupported, Frame, Host, Machine, Mode, Step, Val};
use crate::prims;

/// The kinds of computations: the low 8 bits of `aux` of an `IO` object. What the other bits say is in brackets.
pub mod io {
    /// slot 0: the result.
    pub const PURE: u32 = 0;
    /// slots: a computation, the function that takes its result.
    pub const THEN: u32 = 1;
    /// An operation of an effect [its key]. slots: the arguments.
    pub const OP: u32 = 2;
    /// An operation of the host [the built-in]. slots: the arguments.
    pub const ACT: u32 = 3;
    /// [the handler] slots: a computation, the arms, the arm for the result if there is one.
    pub const HANDLE: u32 = 4;
    /// slots: a resumption, the result of the operation.
    pub const RESUME: u32 = 5;
    /// slot 0: a list of computations.
    pub const ALL: u32 = 6;
}

/// How many slots of a `RESUME` object a frame takes.
const FRAME_SLOTS: usize = 2;

/// Only frames that wait for the result of a computation can be between an operation and its handler.
fn encode(f: Frame) -> (u64, Id, Id) {
    match f {
        Frame::Then(id) => (0, id, 0),
        Frame::Handle(id) => (1, id, 0),
        Frame::All { rest, results } => (2, rest, results),
        f => unreachable!("{f:?} was cut from the stack"),
    }
}

fn decode(kind: u64, a: Id, b: Id) -> Frame {
    match kind {
        0 => Frame::Then(a),
        1 => Frame::Handle(a),
        _ => Frame::All { rest: a, results: b },
    }
}

impl Machine {
    pub(crate) fn push_base(&mut self, host: Host) -> Step {
        self.handles.push(self.stack.len() as u32);
        self.push(Frame::Base(host))?;
        Ok(())
    }

    fn push_handler(&mut self, h: Id) -> Step {
        self.handles.push(self.stack.len() as u32);
        self.push(Frame::Handle(h))?;
        Ok(())
    }

    /// Go on with a finished computation; `result` is a thunk.
    pub(crate) fn finish_with(&mut self, result: Id) {
        self.io = result;
        self.mode = Mode::Finish;
    }

    /// A value reached a frame that belongs to a computation.
    pub(crate) fn return_to_effect(&mut self, f: Frame) -> Step {
        match f {
            Frame::Exec => match self.v {
                Val::Obj(id) if self.heap.kind(id) == kind::IO => {
                    self.io = id;
                    self.mode = Mode::Exec;
                }
                v => return fail(format!("tried to run {} as a computation (Eff)", self.kind_name(v))),
            },
            Frame::Pure => {
                let r = self.object(self.v)?;
                self.finish_with(r);
            }
            Frame::Acted(prim) => {
                if !self.prims[prim as usize].fails {
                    let r = self.object(self.v)?;
                    self.finish_with(r);
                    return Ok(());
                }
                let Val::Obj(k) = self.v else { unreachable!("an action did not return a Result") };
                let x = self.heap.slot(k, 0);
                if self.heap.aux(k) >> 16 == self.known.ok {
                    self.finish_with(x);
                    return Ok(());
                }
                // the error goes to `Fail.fail`; `v` keeps it alive
                let key = self.key("Fail.fail");
                self.io = self.alloc(kind::IO, io::OP | key << 8, 1)?;
                self.heap.set(self.io, 0, x as u64);
                if !self.invoke(key)? {
                    let name = self.new_int(prim as i64)?;
                    self.call_built_in(prims::ACT_FAILED, &[name, x])?;
                }
            }
            Frame::Console => prims::io::end_run_io(self)?,
            f => unreachable!("a value reached {f:?}"),
        }
        Ok(())
    }

    /// Run the computation `io`.
    pub(crate) fn exec_step(&mut self) -> Step {
        let (aux, id) = (self.heap.aux(self.io), self.io);
        let x = aux >> 8;
        match aux & 0xff {
            io::PURE => self.finish_with(self.heap.slot(id, 0)),
            io::THEN => {
                self.push(Frame::Then(self.heap.slot(id, 1)))?;
                self.push(Frame::Exec)?;
                self.force(self.heap.slot(id, 0));
            }
            io::HANDLE => {
                self.push_handler(id)?;
                self.push(Frame::Exec)?;
                self.force(self.heap.slot(id, 0));
            }
            io::OP => {
                if !self.invoke(x)? {
                    let key = &self.texts[x as usize];
                    if key == "Http.send" {
                        return unsupported(key);
                    }
                    return fail(format!("the operation `{key}` is not handled (no `handle` for it)"));
                }
            }
            io::ACT => {
                if !self.invoke(self.prims[x as usize].key)? {
                    self.act(x as u16)?;
                }
            }
            io::RESUME => {
                let r = self.heap.slot(id, 0);
                if self.heap.aux(r) == 1 {
                    let msg = "`resume` was used twice for the same operation (an operation can be resumed at most once)";
                    return fail_code("R0009", msg);
                }
                self.heap.set_aux(r, 1);
                for i in (0..self.heap.len(r)).step_by(FRAME_SLOTS) {
                    let ids = self.heap.word(r, i + 1);
                    match decode(self.heap.word(r, i), ids as Id, (ids >> 32) as Id) {
                        Frame::Handle(h) => self.push_handler(h)?,
                        f => self.push(f)?,
                    }
                }
                self.finish_with(self.heap.slot(id, 1));
            }
            _ => self.call_built_in(prims::ALL, &[self.heap.slot(id, 0)])?,
        }
        Ok(())
    }

    /// Do an operation of the host with the arguments of `io`.
    fn act(&mut self, prim: u16) -> Step {
        let base = self.handles.iter().rev().find_map(|&i| match self.stack[i as usize] {
            Frame::Base(host) => Some(host),
            _ => None,
        });
        let info = self.prims[prim as usize];
        // without imports a wasm module has only what the page gave it before the run
        let given = ["Io.args", "Io.exit", "Io.read-all-bytes", "#entry-failed"];
        match base {
            Some(Host::All) if cfg!(target_arch = "wasm32") && !self.is_page && !info.stdio && !given.contains(&info.name) => {
                return unsupported(format!("{} on this host", info.name));
            }
            Some(Host::All) => {}
            Some(Host::Stdio) if info.stdio => {}
            Some(Host::Stdio) => {
                let name = info.name;
                let msg = "is not standard input or output (handle it with `handle`)";
                return fail_code("R0010", format!("Test.run-io: the operation `{name}` {msg}"));
            }
            _ => return fail_code("R0999", format!("internal error: unhandled operation {}", info.name)),
        }
        let n = self.heap.len(self.io);
        self.args = self.alloc(kind::FRAME, 0, n)?;
        self.heap.copy(self.io, 0, self.args, 0, n);
        self.push(Frame::Acted(prim))?;
        self.prim_from(prim, 0)
    }

    /// Find the innermost handler with an arm for the operation `io`, not looking past the innermost `Base`. If
    /// there is one, cut the frames from it up to the top off the stack and call the arm with the arguments and
    /// `resume`.
    fn invoke(&mut self, key: u32) -> Result<bool, Box<Error>> {
        for n in (0..self.handles.len()).rev() {
            let at = self.handles[n] as usize;
            let Frame::Handle(h) = self.stack[at] else { return Ok(false) };
            let info = &self.handlers[(self.heap.aux(h) >> 8) as usize];
            let Some(arm) = info.keys.iter().position(|&k| k == key) else { continue };
            let wrap = info.wraps[arm];
            // the frames stay on the stack, where the collector sees them, until they are copied
            let count = self.stack.len() - at;
            self.check_room(FRAME_SLOTS * count)?;
            let r = self.alloc(kind::RESUME, 0, FRAME_SLOTS * count)?;
            for i in 0..count {
                let (kind, a, b) = encode(self.stack[at + i]);
                self.heap.set(r, FRAME_SLOTS * i, kind);
                self.heap.set(r, FRAME_SLOTS * i + 1, a as u64 | (b as u64) << 32);
            }
            self.tmp.push(r);
            self.stack.truncate(at);
            self.handles.truncate(n);
            let resume = self.alloc(kind::PRIM, prims::RESUME as u32, 1)?;
            self.heap.set(resume, 0, r as u64);
            self.tmp.push(resume);
            let given = self.heap.len(self.io);
            let args = self.alloc(kind::FRAME, 0, given + 1)?;
            self.heap.copy(self.io, 0, args, 0, given);
            self.heap.set(args, given, resume as u64);
            self.tmp.clear();
            self.push(if wrap { Frame::Pure } else { Frame::Exec })?;
            self.push(Frame::Apply(args))?;
            // `h` is in `r`, and nothing is allocated before the arm is taken
            self.force(self.heap.slot(h, 1 + arm));
            return Ok(true);
        }
        Ok(false)
    }

    /// Give the result `io` of a computation to the frame on top.
    pub(crate) fn finish_step(&mut self) -> Step {
        // the frame stays on the stack while objects are made
        match *self.stack.last().unwrap() {
            Frame::Then(f) => {
                let args = self.alloc(kind::FRAME, 0, 1)?;
                self.heap.set(args, 0, self.io as u64);
                self.stack.pop();
                self.push(Frame::Exec)?;
                self.push(Frame::Apply(args))?;
                self.force(f);
            }
            Frame::Handle(h) => {
                let info = &self.handlers[(self.heap.aux(h) >> 8) as usize];
                let (pure, arms) = (info.pure, info.keys.len());
                let args = if pure.is_some() { self.alloc(kind::FRAME, 0, 1)? } else { 0 };
                self.stack.pop();
                self.handles.pop();
                if let Some(wrap) = pure {
                    self.heap.set(args, 0, self.io as u64);
                    self.push(if wrap { Frame::Pure } else { Frame::Exec })?;
                    self.push(Frame::Apply(args))?;
                    self.force(self.heap.slot(h, 1 + arms));
                }
            }
            Frame::All { rest, .. } => {
                let results = self.alloc(kind::CON, self.known.cons << 16 | 1, 2)?;
                let Some(Frame::All { results: old, .. }) = self.stack.pop() else { unreachable!() };
                self.heap.set(results, 0, self.io as u64);
                self.heap.set(results, 1, old as u64);
                self.next_of_all(rest, results)?;
            }
            Frame::Base(_) => {
                self.stack.pop();
                self.handles.pop();
                self.force(self.io);
            }
            f => unreachable!("a computation finished at {f:?}"),
        }
        Ok(())
    }

    /// `Io.all`: run the first of the computations `rest`, whose cells are evaluated, or finish.
    pub(crate) fn next_of_all(&mut self, rest: Id, results: Id) -> Step {
        let Some(Val::Obj(k)) = self.evaluated(rest) else { unreachable!() };
        if self.heap.len(k) == 2 {
            self.push(Frame::All { rest: self.heap.slot(k, 1), results })?;
            self.push(Frame::Exec)?;
            self.force(self.heap.slot(k, 0));
        } else {
            self.tmp.push(results);
            let mut items = self.items(results)?;
            items.reverse();
            let all = self.list(&items)?;
            self.finish_with(all);
            self.tmp.clear();
        }
        Ok(())
    }
}
