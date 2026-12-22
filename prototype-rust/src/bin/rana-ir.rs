//! Compares the intermediate code of trees that `rana.DumpCheck` of the Scala version wrote with the code that
//! `rana.DumpCode` wrote for the same programs.
//! usage: rana-ir [--all] PRELUDE.rct RIR_DIR PROGRAM.rct...
//! With --all, the files have the globals that the programs do not reach (no option `--used` of DumpCode).
#![forbid(unsafe_code)]

use rana_machine::check::{read, Checker};
use rana_machine::code::*;
use rana_machine::stored::Library;
use rana_machine::{compile, load, nest, opt};
use std::collections::HashMap;
use std::path::Path;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let run = std::thread::Builder::new().stack_size(nest::STACK).spawn(move || compare_all(&args));
    std::process::exit(run.expect("a thread").join().map_or(1, |same| if same { 0 } else { 1 }));
}

fn compare_all(args: &[String]) -> bool {
    let all = args.first().is_some_and(|a| a == "--all");
    let [prelude, codes, programs @ ..] = &args[usize::from(all)..] else {
        panic!("usage: rana-ir [--all] PRELUDE.rct RIR_DIR PROGRAM.rct...")
    };
    let tree = |path: &str, first| read::read(&std::fs::read(path).expect(path), first).expect(path);
    let mut checker = Checker::new();
    checker.check_prelude(tree(prelude, 0)).expect("a prelude without errors");
    let none = Library::default();
    let mut optimizer = opt::Optimizer::new(&checker, &none);
    let order = checker.slots.order.clone();
    let optimized = order.iter().filter_map(|k| Some((k.clone(), optimizer.global(k)?))).collect();
    checker.locals = optimizer.locals;
    let optimized = Library::of(optimized);

    let (mut same, mut different, mut skipped) = (0, 0, 0);
    for path in programs {
        let name = Path::new(path).file_stem().expect("a file name").to_string_lossy();
        let Ok(bytes) = std::fs::read(Path::new(codes).join(format!("{name}.rir"))) else {
            skipped += 1;
            continue;
        };
        let truth = load::load(&bytes).expect(&name);
        let mut c = checker.clone();
        let found = c.check_program(tree(path, c.sources.len())).and_then(|mut outcome| {
            let mut optimizer = opt::Optimizer::new(&c, &optimized);
            let tests = outcome.tests.len();
            if all {
                outcome.tests.extend(c.slots.order.iter().map(|slot| (slot.clone(), slot.clone())));
            }
            let mut program = compile::compile(&c, &outcome, &mut optimizer)?;
            program.tests.truncate(tests);
            Ok(program)
        });
        let result = found.map_err(|e| format!("{}: {}", e.code, e.msg)).and_then(|p| {
            Pairs { found: &p, truth: &truth, nodes: HashMap::new(), back: HashMap::new(), globals: Vec::new() }.programs()
        });
        match result {
            Ok(()) => same += 1,
            Err(e) => {
                different += 1;
                println!("{name}: {e}");
            }
        }
    }
    println!("{same} the same, {different} different, {skipped} without code");
    different == 0
}

/// The nodes of the two programs that stand for each other. Shared code must be shared in both.
struct Pairs<'a> {
    found: &'a Program,
    truth: &'a Program,
    nodes: HashMap<CodeId, CodeId>,
    back: HashMap<CodeId, CodeId>,
    globals: Vec<(u32, u32)>,
}

type Same = Result<(), String>;

impl Pairs<'_> {
    fn programs(&mut self) -> Same {
        let (p, q) = (self.found, self.truth);
        let name = |p: &Program, g: Option<u32>| g.map(|g| p.globals[g as usize].name.clone());
        equal(name(p, p.entry), name(q, q.entry), "the entry")?;
        equal(name(p, p.inspect), name(q, q.inspect), "the inspect")?;
        let tests = |p: &Program| p.tests.iter().map(|(n, g)| (n.clone(), name(p, Some(*g)))).collect::<Vec<_>>();
        equal(tests(p), tests(q), "the tests")?;
        let mut names: Vec<_> = p.prelude.keys().chain(q.prelude.keys()).collect();
        names.sort();
        for n in names {
            let ctor = |p: &Program| p.prelude.get(n).map(|c| text(&p.ctors[*c as usize]));
            equal(ctor(p), ctor(q), "a constructor of the prelude")?;
        }
        let numbers: HashMap<_, _> = q.globals.iter().zip(0u32..).map(|(g, i)| (&g.name, i)).collect();
        for (g, i) in p.globals.iter().zip(0u32..) {
            let j = *numbers.get(&g.name).ok_or(format!("the global {} is not in the file", g.name))?;
            self.globals.push((i, j));
        }
        equal(p.globals.len(), q.globals.len(), "the number of globals")?;
        for (i, j) in self.globals.clone() {
            let (g, h) = (&p.globals[i as usize], &q.globals[j as usize]);
            self.code(g.code, h.code).map_err(|e| format!("{}: {e}", g.name))?;
        }
        Ok(())
    }

    fn all(&mut self, a: List, b: List) -> Same {
        let (a, b) = (self.found.items(a), self.truth.items(b));
        equal(a.len(), b.len(), "the number of parts")?;
        a.iter().zip(b).try_for_each(|(a, b)| self.code(*a, *b))
    }

    fn code(&mut self, a: CodeId, b: CodeId) -> Same {
        if let Some(c) = self.nodes.get(&a) {
            return equal(*c, b, "shared code");
        }
        if self.back.contains_key(&b) {
            return Err(format!("the code {} is shared only in the file", short(self.truth, b)));
        }
        self.nodes.insert(a, b);
        self.back.insert(b, a);
        let (p, q) = (self.found, self.truth);
        match (p.nodes[a as usize], q.nodes[b as usize]) {
            (Code::Lit(i), Code::Lit(j)) => equal(literal(p, i), literal(q, j), "a literal"),
            (Code::Ref { depth: a, idx: i }, Code::Ref { depth: b, idx: j }) => equal((a, i), (b, j), "a variable"),
            (Code::Glob(g), Code::Glob(h)) => {
                equal(&p.globals[g as usize].name, &q.globals[h as usize].name, "a global")
            }
            (Code::Lam { arity: m, body: a }, Code::Lam { arity: n, body: b }) => {
                equal(m, n, "the number of parameters")?;
                self.code(a, b)
            }
            (Code::Let { rhss: x, body: a }, Code::Let { rhss: y, body: b }) => {
                self.all(x, y)?;
                self.code(a, b)
            }
            (Code::App { f, args: x }, Code::App { f: g, args: y }) => {
                self.code(f, g)?;
                self.all(x, y)
            }
            (Code::MkCon { ctor: c, args: x }, Code::MkCon { ctor: d, args: y }) => {
                equal(text(&p.ctors[c as usize]), text(&q.ctors[d as usize]), "a constructor")?;
                self.all(x, y)
            }
            (Code::Select { scrut: s, arms: x }, Code::Select { scrut: t, arms: y }) => {
                self.code(s, t)?;
                self.all(x, y)
            }
            (Code::MkHandle(h), Code::MkHandle(k)) => {
                let (h, k) = (&p.handlers[h as usize], &q.handlers[k as usize]);
                self.code(h.comp, k.comp)?;
                equal(h.ops.len(), k.ops.len(), "the number of operations")?;
                for (a, b) in h.ops.iter().zip(&k.ops) {
                    equal((&p.texts[a.key as usize], a.wrap), (&q.texts[b.key as usize], b.wrap), "an operation")?;
                    self.code(a.arm, b.arm)?;
                }
                match (h.pure, k.pure) {
                    (Some((a, v)), Some((b, w))) => {
                        equal(v, w, "the arm of pure")?;
                        self.code(a, b)
                    }
                    (a, b) => equal(a.is_some(), b.is_some(), "the arm of pure"),
                }
            }
            _ => Err(format!("{} instead of {}", short(p, a), short(q, b))),
        }
    }
}

fn equal<T: PartialEq + std::fmt::Debug>(a: T, b: T, what: &str) -> Same {
    if a == b { Ok(()) } else { Err(format!("{what}: {a:?} instead of {b:?}")) }
}

fn text(c: &Ctor) -> String {
    format!("{} {} {} {} {:?}", c.name, c.type_name, c.tag, c.arity, c.fields)
}

fn literal(p: &Program, i: u32) -> String {
    match &p.lits[i as usize] {
        Lit::Prim(k) => format!("{:?}", p.prims[*k as usize]),
        Lit::Con(c) => text(&p.ctors[*c as usize]),
        Lit::Op { key, arity } => format!("{} {arity}", p.texts[*key as usize]),
        l => format!("{l:?}"),
    }
}

fn short(p: &Program, c: CodeId) -> String {
    p.show(c).chars().take(300).collect()
}
