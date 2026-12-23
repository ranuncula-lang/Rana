//! The intermediate code (docs/implementation.md, section 6).
//!
//! Nodes live in one vector and name each other by index, so the code is plain data: the machine copies a node
//! out of the vector and keeps no borrow of the program while it changes the heap.

use crate::external::{Function, ModuleFile};
use num_bigint::BigInt;
use std::collections::HashMap;

/// Index of a node in `Program::nodes`.
pub type CodeId = u32;

/// A run of node indexes in `Program::lists`: arguments, right sides or fields.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct List {
    pub start: u32,
    pub len: u32,
}

/// A node of the code.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Code {
    /// A constant, by its index in `Program::lits`.
    Lit(u32),
    /// A variable: frames outward, slot.
    Ref { depth: u32, idx: u32 },
    /// A global, by its index in `Program::globals`.
    Glob(u32),
    Lam { arity: u32, body: CodeId },
    /// Bindings that see each other, in a new frame.
    Let { rhss: List, body: CodeId },
    App { f: CodeId, args: List },
    /// A constructor (an index in `Program::ctors`) applied to all its fields (the fields stay lazy).
    MkCon { ctor: u32, args: List },
    /// Evaluate `scrut`; on constructor `tag`, `on_match` in a frame of its fields (no frame if there are none),
    /// else `on_fail`.
    Switch { scrut: CodeId, tag: u16, nfields: u16, on_match: CodeId, on_fail: CodeId },
    /// Evaluate `scrut`; if it equals the literal, `on_match`, else `on_fail`.
    IfLit { scrut: CodeId, lit: u32, on_match: CodeId, on_fail: CodeId },
    /// A value of a sum type applied to its arms: on constructor k, arm k applied to the fields.
    Select { scrut: CodeId, arms: List },
    /// No arm of a `case` matched. Its place in the source, by its index in `Program::texts`.
    NoMatch(u32),
    /// `handle comp | ops`: builds the computation. By its index in `Program::handlers`.
    MkHandle(u32),
    /// Evaluate `first`, then go on with `then`. Only the code of `library.rs` uses it.
    Seq { first: CodeId, then: CodeId },
}

/// The parts of a `handle`. A key is an index in `Program::texts`.
#[derive(Clone, Debug)]
pub struct Handler {
    pub comp: CodeId,
    pub ops: Vec<Op>,
    /// The arm for the result, and whether its value is wrapped in `pure`.
    pub pure: Option<(CodeId, bool)>,
}

#[derive(Clone, Debug)]
pub struct Op {
    pub key: u32,
    pub arm: CodeId,
    /// The value of the arm is not a computation: it is wrapped in `pure`.
    pub wrap: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Lit {
    Num(BigInt),
    /// Reduced, the denominator above 1.
    Ratio(BigInt, BigInt),
    /// The bits of an f64.
    Float(u64),
    Text(String),
    /// A built-in, by its index in `Program::prims`.
    Prim(u32),
    /// A constructor as a value: a constant without fields, a function otherwise.
    Con(u32),
    /// An operation of an effect as a value: a computation without arguments, a function otherwise. The key is an
    /// index in `Program::texts`.
    Op { key: u32, arity: u32 },
}

#[derive(Clone, Debug)]
pub struct Ctor {
    pub name: String,
    pub type_name: String,
    pub tag: u16,
    pub arity: u16,
    pub fields: Option<Vec<String>>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Prim {
    pub name: String,
    pub arity: u32,
}

#[derive(Clone, Debug)]
pub struct Global {
    pub name: String,
    pub code: CodeId,
}

/// Indexes in `Program::ctors` of a program built by hand (tags as in the prelude).
pub const TRUE: u32 = 0;
pub const FALSE: u32 = 1;
pub const NIL: u32 = 2;
pub const CONS: u32 = 3;

/// A program, and the functions that build one. The operands of a node are built before the node.
#[derive(Clone, Debug)]
pub struct Program {
    pub nodes: Vec<Code>,
    pub lists: Vec<CodeId>,
    pub lits: Vec<Lit>,
    pub texts: Vec<String>,
    pub handlers: Vec<Handler>,
    pub ctors: Vec<Ctor>,
    /// The constructors of the prelude by their short names.
    pub prelude: HashMap<String, u32>,
    pub prims: Vec<Prim>,
    pub globals: Vec<Global>,
    /// The global to run, and the one with the text of a value that is not a computation.
    pub entry: Option<u32>,
    pub inspect: Option<u32>,
    /// The tests: name and global.
    pub tests: Vec<(String, u32)>,
    /// The functions declared with `extern`: `k` is the one of the built-in `#extern:k`.
    pub functions: Vec<Function>,
    pub modules: Vec<ModuleFile>,
}

const UNDEFINED: CodeId = u32::MAX;

impl Default for Program {
    fn default() -> Self {
        Self::new()
    }
}

impl Program {
    /// A program with the constructors that the built-ins use, and no code.
    pub fn new() -> Self {
        let mut p = Self::empty();
        for (type_name, ctors) in [
            ("Bool", &[("True", 0), ("False", 0)][..]),
            ("List", &[("Nil", 0), ("Cons", 2)]),
            ("Unit", &[("Unit", 0)]),
            ("Maybe", &[("None", 0), ("Some", 1)]),
            ("Order", &[("Lt", 0), ("Eq", 0), ("Gt", 0)]),
            ("Pair", &[("Pair", 2)]),
            ("Result", &[("Ok", 1), ("Err", 1)]),
        ] {
            for (tag, &(name, arity)) in ctors.iter().enumerate() {
                let i = p.ctor(name, tag as u16, arity);
                p.ctors[i as usize].type_name = type_name.to_string();
                p.prelude.insert(name.to_string(), i);
            }
        }
        p
    }

    pub(crate) fn empty() -> Self {
        Program {
            nodes: Vec::new(),
            lists: Vec::new(),
            lits: Vec::new(),
            texts: Vec::new(),
            handlers: Vec::new(),
            ctors: Vec::new(),
            prelude: HashMap::new(),
            prims: Vec::new(),
            globals: Vec::new(),
            entry: None,
            inspect: None,
            tests: Vec::new(),
            functions: Vec::new(),
            modules: Vec::new(),
        }
    }

    pub(crate) fn node(&mut self, c: Code) -> CodeId {
        self.nodes.push(c);
        (self.nodes.len() - 1) as CodeId
    }

    pub(crate) fn list(&mut self, items: &[CodeId]) -> List {
        assert!(items.len() < 0x1_0000, "too many operands");
        let start = self.lists.len() as u32;
        self.lists.extend_from_slice(items);
        List { start, len: items.len() as u32 }
    }

    /// Declare a global, so that code can point at it before it is defined.
    pub fn declare(&mut self, name: &str) -> u32 {
        self.globals.push(Global { name: name.to_string(), code: UNDEFINED });
        (self.globals.len() - 1) as u32
    }

    pub fn define(&mut self, global: u32, code: CodeId) {
        self.globals[global as usize].code = code;
    }

    /// Declare a constructor and return its index.
    pub fn ctor(&mut self, name: &str, tag: u16, arity: u16) -> u32 {
        self.ctors.push(Ctor { name: name.to_string(), type_name: String::new(), tag, arity, fields: None });
        (self.ctors.len() - 1) as u32
    }

    pub fn lit(&mut self, l: Lit) -> CodeId {
        let known = self.lits.iter().position(|x| *x == l);
        let i = known.unwrap_or_else(|| {
            self.lits.push(l);
            self.lits.len() - 1
        });
        self.node(Code::Lit(i as u32))
    }

    pub fn num(&mut self, v: impl Into<BigInt>) -> CodeId {
        self.lit(Lit::Num(v.into()))
    }

    pub fn var(&mut self, depth: u32, idx: u32) -> CodeId {
        self.node(Code::Ref { depth, idx })
    }

    pub fn glob(&mut self, global: u32) -> CodeId {
        self.node(Code::Glob(global))
    }

    pub fn lam(&mut self, arity: u32, body: CodeId) -> CodeId {
        assert!(arity > 0 && arity < 0x1_0000, "bad arity");
        self.node(Code::Lam { arity, body })
    }

    pub fn let_(&mut self, rhss: &[CodeId], body: CodeId) -> CodeId {
        let rhss = self.list(rhss);
        self.node(Code::Let { rhss, body })
    }

    pub fn app(&mut self, f: CodeId, args: &[CodeId]) -> CodeId {
        let args = self.list(args);
        self.node(Code::App { f, args })
    }

    /// The index of a built-in in `prims`.
    pub fn prim_index(&mut self, name: &str, arity: u32) -> u32 {
        let known = self.prims.iter().position(|p| p.name == name);
        known.unwrap_or_else(|| {
            self.prims.push(Prim { name: name.to_string(), arity });
            self.prims.len() - 1
        }) as u32
    }

    /// The index of a text in `texts`.
    pub fn text_index(&mut self, s: &str) -> u32 {
        let known = self.texts.iter().position(|t| t == s);
        known.unwrap_or_else(|| {
            self.texts.push(s.to_string());
            self.texts.len() - 1
        }) as u32
    }

    /// A built-in applied to all its arguments.
    pub fn prim(&mut self, name: &str, args: &[CodeId]) -> CodeId {
        let i = self.prim_index(name, args.len() as u32);
        let f = self.lit(Lit::Prim(i));
        self.app(f, args)
    }

    pub fn text(&mut self, s: &str) -> CodeId {
        self.lit(Lit::Text(s.to_string()))
    }

    /// An operation of an effect.
    pub fn op(&mut self, key: &str, arity: u32) -> CodeId {
        let key = self.text_index(key);
        self.lit(Lit::Op { key, arity })
    }

    /// `ops`: key, arm, wrap.
    pub fn handle(&mut self, comp: CodeId, ops: &[(&str, CodeId, bool)], pure: Option<(CodeId, bool)>) -> CodeId {
        let ops = ops.iter().map(|&(key, arm, wrap)| Op { key: self.text_index(key), arm, wrap }).collect();
        self.handlers.push(Handler { comp, ops, pure });
        self.node(Code::MkHandle(self.handlers.len() as u32 - 1))
    }

    pub fn select(&mut self, scrut: CodeId, arms: &[CodeId]) -> CodeId {
        let arms = self.list(arms);
        self.node(Code::Select { scrut, arms })
    }

    pub fn con(&mut self, ctor: u32, args: &[CodeId]) -> CodeId {
        assert_eq!(args.len(), self.ctors[ctor as usize].arity as usize, "a constructor takes all its fields");
        if args.is_empty() {
            return self.lit(Lit::Con(ctor));
        }
        let args = self.list(args);
        self.node(Code::MkCon { ctor, args })
    }

    pub fn switch(&mut self, scrut: CodeId, ctor: u32, on_match: CodeId, on_fail: CodeId) -> CodeId {
        let Ctor { tag, arity: nfields, .. } = self.ctors[ctor as usize];
        self.node(Code::Switch { scrut, tag, nfields, on_match, on_fail })
    }

    pub fn if_lit(&mut self, scrut: CodeId, lit: impl Into<BigInt>, on_match: CodeId, on_fail: CodeId) -> CodeId {
        let l = self.num(lit);
        let Code::Lit(lit) = self.nodes[l as usize] else { unreachable!() };
        self.node(Code::IfLit { scrut, lit, on_match, on_fail })
    }

    pub fn items(&self, l: List) -> &[CodeId] {
        &self.lists[l.start as usize..(l.start + l.len) as usize]
    }

    /// Text of code in the form of `Code.show` of the Scala version, to compare with `rana.DumpIr`. Literals and
    /// built-ins are printed by name (`DumpIr` prints only their class). For tests and debugging: this one recurses.
    pub fn show(&self, c: CodeId) -> String {
        let all = |items: List| self.items(items).iter().map(|&i| self.show(i)).collect::<Vec<_>>();
        match self.nodes[c as usize] {
            Code::Lit(i) => match &self.lits[i as usize] {
                Lit::Num(n) => n.to_string(),
                Lit::Ratio(n, d) => format!("{n}/{d}"),
                Lit::Float(b) => format!("{:?}f", f64::from_bits(*b)),
                Lit::Text(s) => format!("{s:?}"),
                Lit::Prim(p) => self.prims[*p as usize].name.clone(),
                Lit::Con(k) => self.ctors[*k as usize].name.clone(),
                Lit::Op { key, .. } => self.texts[*key as usize].clone(),
            },
            Code::Ref { depth, idx } => format!("r{depth}.{idx}"),
            Code::Glob(g) => self.globals[g as usize].name.to_string(),
            Code::Lam { arity, body } => format!("(\\{arity}. {})", self.show(body)),
            Code::Let { rhss, body } => format!("(let [{}] in {})", all(rhss).join("; "), self.show(body)),
            Code::App { f, args } => format!("({} {})", self.show(f), all(args).join(" ")),
            Code::MkCon { ctor, args } => format!("({} {})", self.ctors[ctor as usize].name, all(args).join(" ")),
            Code::Switch { scrut, tag, nfields, on_match, on_fail } => format!(
                "(switch {} #{tag}/{nfields} => {} | {})",
                self.show(scrut),
                self.show(on_match),
                self.show(on_fail)
            ),
            Code::IfLit { scrut, on_match, on_fail, .. } => {
                format!("(iflit {} => {} | {})", self.show(scrut), self.show(on_match), self.show(on_fail))
            }
            Code::Select { scrut, arms } => format!("(select {} {})", self.show(scrut), all(arms).join(" | ")),
            Code::NoMatch(_) => "<no match>".to_string(),
            Code::MkHandle(h) => {
                let h = &self.handlers[h as usize];
                let keys: Vec<_> = h.ops.iter().map(|o| self.texts[o.key as usize].as_str()).collect();
                format!("(handle {} {})", self.show(h.comp), keys.join(" "))
            }
            Code::Seq { first, then } => format!("(seq {} {})", self.show(first), self.show(then)),
        }
    }
}
