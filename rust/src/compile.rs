//! The core becomes the intermediate code (`code.rs`): variables become a frame and a slot in it, globals an index.
//! Only the globals that the entry (or a test) can reach are compiled.

use crate::builtins;
use crate::check::core::*;
use crate::check::external::Passing;
use crate::check::names::last_part;
use crate::check::program::Outcome;
use crate::check::types::Name;
use crate::check::Checker;
use crate::code::*;
use crate::diag::Error;
use crate::external::Function;
use crate::nest;
use crate::opt::Optimizer;
use std::collections::HashMap;
use std::rc::Rc;

struct Compiler<'a> {
    checker: &'a Checker,
    program: Program,
    /// the globals that code refers to, in the order they were found
    found: Vec<Name>,
    globals: HashMap<Name, u32>,
    ctors: HashMap<Name, u32>,
    prims: HashMap<Name, u32>,
    keys: HashMap<Name, u32>,
    /// the frame and the slot of each variable
    places: HashMap<LocalId, (u32, u32)>,
    /// the number of frames around the code
    level: u32,
}

pub fn compile(checker: &Checker, outcome: &Outcome, optimizer: &mut Optimizer) -> Result<Program, Error> {
    let mut c = Compiler {
        checker,
        program: Program::empty(),
        found: Vec::new(),
        globals: HashMap::new(),
        ctors: HashMap::new(),
        prims: HashMap::new(),
        keys: HashMap::new(),
        places: HashMap::new(),
        level: 0,
    };
    for sum in checker.sums.iter().filter(|s| s.path.is_none()) {
        for ctor in &sum.ctors {
            let index = c.ctor(&ctor.name)?;
            c.program.prelude.insert(last_part(&ctor.name).to_string(), index);
        }
    }
    c.program.entry = outcome.entry.as_ref().map(|slot| c.global(slot));
    c.program.inspect = outcome.inspect.as_ref().map(|slot| c.global(slot));
    for (name, slot) in &outcome.tests {
        let global = c.global(slot);
        c.program.tests.push((name.to_string(), global));
    }
    let mut next = 0;
    while let Some(name) = c.found.get(next).cloned() {
        let code = optimizer.global(&name).ok_or_else(|| Error::internal(format!("no global {name}")))?;
        nest::check()?;
        let node = c.code(&code)?;
        c.program.define(next as u32, node);
        next += 1;
    }
    c.functions()?;
    Ok(c.program)
}

impl Compiler<'_> {
    fn global(&mut self, name: &Name) -> u32 {
        if let Some(g) = self.globals.get(name) {
            return *g;
        }
        let g = self.program.declare(name);
        self.globals.insert(name.clone(), g);
        self.found.push(name.clone());
        g
    }

    fn ctor(&mut self, name: &Name) -> Result<u32, Error> {
        if let Some(c) = self.ctors.get(name) {
            return Ok(*c);
        }
        let c = self.checker.ctors.get(name).ok_or_else(|| Error::internal(format!("no constructor {name}")))?;
        let ctor = c.ctor();
        let small = |n: usize| u16::try_from(n).map_err(|_| Error::internal(format!("{name} is too large")));
        let index = self.program.ctors.len() as u32;
        self.program.ctors.push(Ctor {
            name: name.to_string(),
            type_name: c.sum.name.to_string(),
            tag: small(c.index)?,
            arity: small(ctor.arity)?,
            fields: ctor.fields.as_ref().map(|fields| fields.iter().map(|f| f.to_string()).collect()),
        });
        self.ctors.insert(name.clone(), index);
        Ok(index)
    }

    fn prim(&mut self, name: &Name) -> Result<u32, Error> {
        if let Some(p) = self.prims.get(name) {
            return Ok(*p);
        }
        let arity = builtins::arity(name).ok_or_else(|| Error::internal(format!("no built-in {name}")))?;
        let index = self.program.prims.len() as u32;
        self.program.prims.push(Prim { name: name.to_string(), arity });
        self.prims.insert(name.clone(), index);
        Ok(index)
    }

    /// The functions declared with `extern` that the code refers to, which get new numbers.
    fn functions(&mut self) -> Result<(), Error> {
        let checker = self.checker;
        for p in 0..self.program.prims.len() {
            let Some(k) = self.program.prims[p].name.strip_prefix("#extern:") else { continue };
            let k: usize = k.parse().expect("the number of an extern");
            let (declared, Passing { module, signature }) = (&checker.externs[k], &checker.signatures[&k]);
            let known = self.program.modules.iter().position(|m| m.name == module.file.name);
            let module = known.unwrap_or_else(|| {
                self.program.modules.push(module.file.clone());
                self.program.modules.len() - 1
            });
            let signature = signature.clone().try_map(&mut |name: Name| self.ctor(&name))?;
            let (name, full_name) = (declared.function.to_string(), declared.name.to_string());
            self.program.prims[p].name = format!("#extern:{}", self.program.functions.len());
            self.program.functions.push(Function { module, name, full_name, signature });
        }
        Ok(())
    }

    /// The index of the name of an operation.
    fn key(&mut self, name: &Name) -> u32 {
        *self.keys.entry(name.clone()).or_insert_with(|| {
            self.program.texts.push(name.to_string());
            self.program.texts.len() as u32 - 1
        })
    }

    fn literal(&mut self, l: Lit) -> CodeId {
        self.program.lits.push(l);
        self.program.node(Code::Lit(self.program.lits.len() as u32 - 1))
    }

    fn code(&mut self, code: &Core) -> Result<CodeId, Error> {
        let _level = nest::level()?;
        Ok(match code {
            Core::Local(id, _) => {
                let place = self.places.get(id).ok_or_else(|| Error::internal("unbound local".to_string()))?;
                self.program.var(self.level - place.0, place.1)
            }
            Core::Global(name, _) => {
                let g = self.global(name);
                self.program.glob(g)
            }
            Core::Prim(name, _) => {
                let p = self.prim(name)?;
                self.literal(Lit::Prim(p))
            }
            Core::Lit(l) => {
                let l = literal_value(l);
                self.literal(l)
            }
            Core::Con(name, _) => {
                let c = self.ctor(name)?;
                self.literal(Lit::Con(c))
            }
            Core::Perform(key, arity) => {
                let key = self.key(key);
                self.literal(Lit::Op { key, arity: *arity as u32 })
            }
            Core::App(f, args, _) => match &**f {
                Core::Con(name, _) if self.checker.ctors.get(name).is_some_and(|c| c.ctor().arity == args.len()) => {
                    let ctor = self.ctor(name)?;
                    let args = self.list(args)?;
                    self.program.node(Code::MkCon { ctor, args })
                }
                _ => {
                    let f = self.code(f)?;
                    let args = self.list(args)?;
                    self.program.node(Code::App { f, args })
                }
            },
            Core::Lam(params, body) => {
                let body = self.in_frame(params.iter().copied(), |c| c.code(body))?;
                self.program.lam(params.len() as u32, body)
            }
            Core::Let(bindings, body) => {
                let (rhss, body) = self.in_frame(bindings.iter().map(|(id, _)| *id), |c| {
                    let values: Vec<_> = bindings.iter().map(|(_, value)| value.clone()).collect();
                    Ok((c.list(&values)?, c.code(body)?))
                })?;
                self.program.node(Code::Let { rhss, body })
            }
            Core::Match(value, arms, _) => {
                let scrut = self.code(value)?;
                // equal arms (the optimizer puts an arm in several places) are compiled once
                let mut codes: Vec<CodeId> = Vec::new();
                for (i, arm) in arms.iter().enumerate() {
                    let known = arms[..i].iter().position(|a| same(a, arm));
                    let code = match known {
                        Some(k) => codes[k],
                        None => self.code(arm)?,
                    };
                    codes.push(code);
                }
                self.program.select(scrut, &codes)
            }
            Core::Handle(computation, arms, _) => {
                let comp = self.code(computation)?;
                let mut handler = Handler { comp, ops: Vec::new(), pure: None };
                for a in arms {
                    let arm = self.code(&a.code)?;
                    if &*a.key == "pure" {
                        handler.pure = Some((arm, a.wrap));
                    } else {
                        handler.ops.push(Op { key: self.key(&a.key), arm, wrap: a.wrap });
                    }
                }
                self.program.handlers.push(handler);
                self.program.node(Code::MkHandle(self.program.handlers.len() as u32 - 1))
            }
            Core::Hole(_) => return Err(Error::internal("unresolved implementation".to_string())),
        })
    }

    #[inline(never)]
    fn list(&mut self, items: &[CoreRef]) -> Result<List, Error> {
        let mut codes = Vec::with_capacity(items.len());
        for item in items {
            codes.push(self.code(item)?);
        }
        Ok(self.program.list(&codes))
    }

    /// Compiles what is inside a new frame with these variables.
    fn in_frame<T>(
        &mut self,
        ids: impl Iterator<Item = LocalId>,
        inside: impl FnOnce(&mut Self) -> Result<T, Error>,
    ) -> Result<T, Error> {
        self.level += 1;
        // copies of code can repeat a variable
        let hidden: Vec<_> =
            ids.zip(0..).map(|(id, slot)| (id, self.places.insert(id, (self.level, slot)))).collect();
        let result = inside(self);
        for (id, place) in hidden.into_iter().rev() {
            match place {
                Some(place) => self.places.insert(id, place),
                None => self.places.remove(&id),
            };
        }
        self.level -= 1;
        result
    }
}

fn literal_value(l: &Literal) -> Lit {
    let int = |s: &str| s.parse().expect("the checker makes well-formed numbers");
    match l {
        Literal::Num(n) => match n.split_once('/') {
            Some((n, d)) => Lit::Ratio(int(n), int(d)),
            None => Lit::Num(int(n)),
        },
        Literal::Float(bits) => Lit::Float(*bits),
        Literal::Text(s) => Lit::Text(s.to_string()),
    }
}

/// Whether two arms are the same code. Literals count as the same only if they are the same object, or small numbers
/// (as in the Scala version, which shares only those).
fn same(a: &CoreRef, b: &CoreRef) -> bool {
    if Rc::ptr_eq(a, b) {
        return true;
    }
    let Some(_level) = nest::enter() else { return false };
    let all = |a: &[CoreRef], b: &[CoreRef]| a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b));
    match (&**a, &**b) {
        (Core::Local(a, p), Core::Local(b, q)) => a == b && p == q,
        (Core::Global(a, p), Core::Global(b, q)) => a == b && p == q,
        (Core::Prim(a, p), Core::Prim(b, q)) => a == b && p == q,
        (Core::Con(a, p), Core::Con(b, q)) => a == b && p == q,
        (Core::Lit(Literal::Num(a)), Core::Lit(Literal::Num(b))) => {
            a == b && a.parse().is_ok_and(|n: i64| (-256..1024).contains(&n))
        }
        (Core::Perform(a, n), Core::Perform(b, m)) => a == b && n == m,
        (Core::Lam(a, x), Core::Lam(b, y)) => a == b && same(x, y),
        (Core::App(f, a, p), Core::App(g, b, q)) => p == q && same(f, g) && all(a, b),
        (Core::Match(f, a, p), Core::Match(g, b, q)) => p == q && same(f, g) && all(a, b),
        (Core::Let(a, x), Core::Let(b, y)) => {
            a.len() == b.len() && a.iter().zip(b).all(|((i, a), (j, b))| i == j && same(a, b)) && same(x, y)
        }
        (Core::Handle(f, a, p), Core::Handle(g, b, q)) => {
            let arm = |(a, b): (&HandlerArm, &HandlerArm)| a.key == b.key && a.wrap == b.wrap && same(&a.code, &b.code);
            p == q && same(f, g) && a.len() == b.len() && a.iter().zip(b).all(arm)
        }
        _ => false,
    }
}
