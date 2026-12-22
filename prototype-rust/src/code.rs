//! The intermediate code (docs/implementation.md, section 6), limited to the nodes of this prototype.
//!
//! Nodes live in one vector and name each other by index, so the code is plain data: the machine copies a node
//! out of the vector and keeps no borrow of the program while it changes the heap.

use num_bigint::BigInt;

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
}

/// The built-in functions. Both arguments are strict.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Prim {
    Add,
    Sub,
    Mul,
    Lt,
    Eq,
}

impl Prim {
    pub const ALL: [Prim; 5] = [Prim::Add, Prim::Sub, Prim::Mul, Prim::Lt, Prim::Eq];
    pub const ARITY: usize = 2;

    pub fn name(self) -> &'static str {
        ["+", "-", "*", "<", "="][self as usize]
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Lit {
    Num(BigInt),
    Prim(Prim),
    /// A constructor as a value: a constant without fields, a function otherwise.
    Con(u32),
}

#[derive(Clone, Debug)]
pub struct Ctor {
    pub name: &'static str,
    pub tag: u16,
    pub arity: u16,
}

#[derive(Clone, Debug)]
pub struct Global {
    pub name: &'static str,
    pub code: CodeId,
}

/// Index of `True` and `False` in `Program::ctors` (tags as in the prelude).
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
    pub ctors: Vec<Ctor>,
    pub globals: Vec<Global>,
}

const UNDEFINED: CodeId = u32::MAX;

impl Default for Program {
    fn default() -> Self {
        Self::new()
    }
}

impl Program {
    pub fn new() -> Self {
        let ctor = |name, tag, arity| Ctor { name, tag, arity };
        Program {
            nodes: Vec::new(),
            lists: Vec::new(),
            lits: Vec::new(),
            ctors: vec![ctor("True", 0, 0), ctor("False", 1, 0), ctor("Nil", 0, 0), ctor("Cons", 1, 2)],
            globals: Vec::new(),
        }
    }

    fn node(&mut self, c: Code) -> CodeId {
        self.nodes.push(c);
        (self.nodes.len() - 1) as CodeId
    }

    fn list(&mut self, items: &[CodeId]) -> List {
        assert!(items.len() < 0x1_0000, "too many operands");
        let start = self.lists.len() as u32;
        self.lists.extend_from_slice(items);
        List { start, len: items.len() as u32 }
    }

    /// Declare a global, so that code can point at it before it is defined.
    pub fn declare(&mut self, name: &'static str) -> u32 {
        self.globals.push(Global { name, code: UNDEFINED });
        (self.globals.len() - 1) as u32
    }

    pub fn define(&mut self, global: u32, code: CodeId) {
        self.globals[global as usize].code = code;
    }

    /// Declare a constructor and return its index.
    pub fn ctor(&mut self, name: &'static str, tag: u16, arity: u16) -> u32 {
        self.ctors.push(Ctor { name, tag, arity });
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

    pub fn prim(&mut self, p: Prim, a: CodeId, b: CodeId) -> CodeId {
        let f = self.lit(Lit::Prim(p));
        self.app(f, &[a, b])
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
                Lit::Prim(p) => p.name().to_string(),
                Lit::Con(k) => self.ctors[*k as usize].name.to_string(),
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
        }
    }
}
