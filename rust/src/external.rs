//! Calls of functions in wasm modules (`extern`): how values are passed (`eval/Extern.scala`, version 2 of the format),
//! and what the machine asks the host to do. The machine stops at a call (`Machine::request`) and goes on with the
//! answer of the host (`Machine::answer`), because a host such as a page can only run a module outside of this one.
//!
//! The format: a `Num` is a byte for the sign (1: negative), then the numerator and the denominator, each with its
//! length in four bytes before it. A `Float` is its 8 bytes. A `Text` and a `Bytes` have their length before them. A
//! value of a sum type is the number of the constructor in four bytes, then the fields. The lowest byte comes first.

use crate::console::Console;
use crate::heap::{kind, Id};
use crate::machine::{fail_code, Error, Machine, Mode, Step, Val};
use crate::num::Q;
use crate::page::Ask;
use crate::prims::{self, wrong};
use num_bigint::{BigInt, BigUint, Sign};
use num_traits::Zero;
use std::sync::Arc;

/// A type of a value that is passed. A sum type is a number in `Function::sums`, since it can contain itself.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Passed {
    Num,
    Float,
    Text,
    Bytes,
    Sum(usize),
}

/// The constructors of a sum type: `C` names a constructor. Then the types of its fields.
pub type Sum<C> = Vec<(C, Vec<Passed>)>;

/// The type of a function in a module.
#[derive(Clone, Debug, PartialEq)]
pub struct Signature<C> {
    pub params: Vec<Passed>,
    pub result: Passed,
    pub sums: Vec<Sum<C>>,
    /// The function returns a computation.
    pub is_io: bool,
}

impl<C> Signature<C> {
    pub fn try_map<D, E>(self, f: &mut impl FnMut(C) -> Result<D, E>) -> Result<Signature<D>, E> {
        let mut sum = |ctors: Sum<C>| ctors.into_iter().map(|(c, fields)| Ok((f(c)?, fields))).collect();
        let sums = self.sums.into_iter().map(&mut sum).collect::<Result<_, _>>()?;
        Ok(Signature { params: self.params, result: self.result, sums, is_io: self.is_io })
    }
}

/// A wasm module that a program names.
#[derive(Clone, Debug)]
pub struct ModuleFile {
    /// as the program writes it
    pub name: String,
    pub bytes: Arc<[u8]>,
}

/// A function declared with `extern`.
#[derive(Clone, Debug)]
pub struct Function {
    /// its number in `Program::modules`
    pub module: usize,
    /// in the module
    pub name: String,
    /// in the program
    pub full_name: String,
    /// with the numbers of the constructors in `Program::ctors`
    pub signature: Signature<u32>,
}

/// A call that the host has to do.
pub struct Request<'a> {
    /// the number of the module, which stays the same in a run
    pub module: usize,
    pub file: &'a ModuleFile,
    pub function: &'a str,
    /// The call goes to the instance of the module that is kept during the run. Else, if the module has no imports,
    /// to a new instance.
    pub is_io: bool,
    pub bytes: &'a [u8],
    /// the arguments of the program, for WASI
    pub args: &'a [String],
}

pub enum Answer {
    Bytes(Vec<u8>),
    /// The function failed, and why.
    Trap(String),
    /// The module ended the program.
    Exit(i32),
}

/// Who runs the functions of modules. What a module writes goes to the console of the program.
pub trait Host {
    fn call(&mut self, request: Request, console: &mut Console) -> Answer;
}

/// A host without wasm modules.
pub struct NoModules;

impl Host for NoModules {
    fn call(&mut self, _: Request, _: &mut Console) -> Answer {
        Answer::Trap("this host cannot run wasm modules".to_string())
    }
}

/// What the machine waits for.
pub(crate) enum Waiting {
    /// `function`: its number in `functions`
    Call { function: usize, bytes: Vec<u8> },
    Ask(Ask),
}

impl Machine {
    /// The call that the run waits for. `None` in a page if it waits for something else (`Machine::ask`).
    pub fn request(&self) -> Option<Request<'_>> {
        let Some(Waiting::Call { function, bytes }) = &self.waiting else { return None };
        let f = &self.functions[*function];
        let (file, args) = (&self.modules[f.module], &self.program_args);
        Some(Request { module: f.module, file, function: &f.name, is_io: f.signature.is_io, bytes, args })
    }

    /// Does the call that the run waits for.
    pub(crate) fn call_host(&mut self, host: &mut dyn Host) {
        let mut console = std::mem::take(self.console());
        let answer = host.call(self.request().expect("a request"), &mut console);
        *self.console() = console;
        self.answer(answer);
    }

    /// Goes on after a request, when the run continues.
    pub fn answer(&mut self, answer: Answer) {
        let waiting = self.waiting.take().expect("a request");
        self.answered = Some((waiting, answer));
    }

    /// Gives the value of an answer.
    pub(crate) fn take_answer(&mut self, waiting: Waiting, answer: Answer) -> Step {
        let function = match waiting {
            Waiting::Call { function, .. } => function,
            Waiting::Ask(ask) => return self.take_page_answer(ask, answer),
        };
        let name = |m: &Machine| m.functions[function].full_name.clone();
        let bytes = match answer {
            Answer::Bytes(bytes) => bytes,
            Answer::Trap(msg) => return fail_code("R0008", format!("the wasm function {} trapped: {msg}", name(self))),
            Answer::Exit(code) => return Err(Box::new(Error::Exit(if (0..=255).contains(&code) { code } else { 1 }))),
        };
        let signature = self.functions[function].signature.clone();
        let mut reader = Reader { bytes: &bytes };
        let value = self.read_value(&signature, &mut reader)?.filter(|_| reader.bytes.is_empty());
        let Some(value) = value else {
            let msg = "do not match the declared type";
            return fail_code("R0007", format!("the bytes returned by the wasm function {} {msg}", name(self)));
        };
        let value = self.evaluated(value).expect("a new value");
        self.give(value);
        self.tmp.clear();
        Ok(())
    }

    /// Reads a value, with a stack of its own for the constructors that are not complete yet. `Ok(None)`: the bytes are
    /// not such a value.
    fn read_value(&mut self, signature: &Signature<u32>, r: &mut Reader) -> Result<Option<Id>, Box<Error>> {
        struct Open<'a> {
            ctor: u32,
            types: &'a [Passed],
            fields: Vec<Id>,
        }
        let mut open: Vec<Open> = Vec::new();
        let mut ty = signature.result;
        loop {
            let value = match ty {
                Passed::Num => match r.num() {
                    Some(q) => Some(self.new_q(&q)?),
                    None => return Ok(None),
                },
                Passed::Float => match r.take(8) {
                    Some(b) => Some(self.new_float(u64::from_le_bytes(b.try_into().expect("8 bytes")))?),
                    None => return Ok(None),
                },
                Passed::Text => match r.sized().and_then(|b| std::str::from_utf8(b).ok()) {
                    Some(s) => Some(self.new_text(s)?),
                    None => return Ok(None),
                },
                Passed::Bytes => match r.sized() {
                    Some(b) => Some(self.new_bytes(b)?),
                    None => return Ok(None),
                },
                Passed::Sum(i) => {
                    let Some((ctor, types)) = r.number().and_then(|tag| signature.sums[i].get(tag)) else { return Ok(None) };
                    open.push(Open { ctor: *ctor, types, fields: Vec::new() });
                    None
                }
            };
            if let (Some(value), Some(last)) = (value, open.last_mut()) {
                last.fields.push(value);
            } else if value.is_some() {
                return Ok(value);
            }
            // complete the constructors that have all their fields
            while let Some(last) = open.pop_if(|o| o.fields.len() == o.types.len()) {
                self.check_room(0)?;
                let value = if last.fields.is_empty() { self.constant(last.ctor)? } else { self.con(last.ctor, &last.fields)? };
                match open.last_mut() {
                    Some(outer) => outer.fields.push(value),
                    None => return Ok(Some(value)),
                }
            }
            let last = open.last().expect("a constructor that is not complete");
            ty = last.types[last.fields.len()];
        }
    }

    /// The bytes of the arguments in the array `args`, which are evaluated in full.
    fn write_values(&self, signature: &Signature<u32>, args: &[Id]) -> Result<Vec<u8>, Box<Error>> {
        let mut out = Vec::new();
        let mut todo: Vec<(Id, Passed)> = args.iter().copied().zip(signature.params.iter().copied()).rev().collect();
        while let Some((id, ty)) = todo.pop() {
            let value = self.evaluated(id).expect("an evaluated argument");
            let object = |k: u8, what: &str| match value {
                Val::Obj(id) if self.heap.kind(id) == k => Ok(id),
                _ => wrong(what),
            };
            match ty {
                Passed::Num => {
                    let Some(q) = self.q_of(value) else { return wrong("a Num") };
                    out.push(u8::from(q.n.sign() == Sign::Minus));
                    for part in [&q.n, &q.d] {
                        let digits = if part.is_zero() { Vec::new() } else { part.magnitude().to_bytes_le() };
                        write_sized(&mut out, &digits);
                    }
                }
                Passed::Float => out.extend(self.heap.word(object(kind::FLOAT, "a Float")?, 0).to_le_bytes()),
                Passed::Text => write_sized(&mut out, &self.heap.bytes(object(kind::TEXT, "a Text")?)),
                Passed::Bytes => write_sized(&mut out, &self.heap.bytes(object(kind::BYTES, "a Bytes")?)),
                Passed::Sum(i) => {
                    let id = object(kind::CON, "a value of a sum type")?;
                    let tag = self.heap.aux(id) & 0xffff;
                    out.extend(tag.to_le_bytes());
                    let fields = signature.sums[i][tag as usize].1.iter().enumerate();
                    todo.extend(fields.rev().map(|(k, ty)| (self.heap.slot(id, k), *ty)));
                }
            }
        }
        Ok(out)
    }
}

/// The built-in `#extern-call`: the number of the function, and an array with the arguments.
pub(crate) fn call(m: &mut Machine) -> Step {
    let Val::Int(function) = m.arg(0) else { return wrong("the number of a function") };
    let (function, args) = (function as usize, m.array(1)?);
    let bytes = m.write_values(&m.functions[function].signature, &args)?;
    m.waiting = Some(Waiting::Call { function, bytes });
    m.mode = Mode::Wait;
    Ok(())
}

/// The value of the name `#extern:k`: a function, or a computation if it has no parameters.
pub(crate) fn value_of(m: &mut Machine, k: usize) -> Result<Id, Box<Error>> {
    let signature = &m.functions[k].signature;
    let (arity, is_io) = (signature.params.len(), signature.is_io);
    let name = m.functions[k].full_name.clone();
    let start = |m: &mut Machine| {
        // the arguments follow the number of the function
        let all: Vec<Id> = (0..m.heap.len(m.args)).map(|i| m.child(m.args, i)).collect();
        let args = m.new_array(&all[1..])?;
        m.call_built_in(prims::EXTERN_CALL, &[all[0], args])?;
        Ok(())
    };
    m.add_partial(&name, arity, is_io, &[k as i64], start)
}

fn write_sized(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend((bytes.len() as u32).to_le_bytes());
    out.extend(bytes);
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let (taken, rest) = self.bytes.split_at_checked(n)?;
        self.bytes = rest;
        Some(taken)
    }

    fn number(&mut self) -> Option<usize> {
        self.take(4).map(|b| u32::from_le_bytes(b.try_into().expect("4 bytes")) as usize)
    }

    fn sized(&mut self) -> Option<&'a [u8]> {
        let n = self.number()?;
        self.take(n)
    }

    fn num(&mut self) -> Option<Q> {
        let sign = match self.take(1)? {
            [0] => Sign::Plus,
            [1] => Sign::Minus,
            _ => return None,
        };
        let [n, d] = [self.sized()?, self.sized()?].map(BigUint::from_bytes_le);
        (!d.is_zero()).then(|| Q::new(BigInt::from_biguint(sign, n), d.into()))
    }
}
