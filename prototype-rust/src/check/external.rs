//! Declarations with `extern`: their types, and the wasm modules that they name.

use super::core::Core;
use super::infer::Typed;
use super::state::*;
use super::tree::{Extern, Pos};
use super::types::*;
use crate::cases::GivenFiles;
use crate::external::{ModuleFile, Passed, Signature, Sum};
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;
use std::sync::Arc;

/// The version of the way values are passed to modules.
const ABI: i32 = 2;
const MAX_MODULE: u64 = 64 << 20;
const MAX_TYPE_DEPTH: usize = 200;

/// The modules that the program names, each read once.
#[derive(Clone, Default)]
pub struct Modules {
    /// the folder where relative paths start
    pub base: String,
    /// the files that a host without a file system gave, with their paths
    pub given: Option<GivenFiles>,
    loaded: HashMap<Name, Rc<Module>>,
}

/// How the values of a function are passed to its module.
#[derive(Clone)]
pub struct Passing {
    pub module: Rc<Module>,
    pub signature: Signature<Name>,
}

/// The sum types that a function passes, with their numbers.
#[derive(Default)]
struct Sums {
    numbers: HashMap<String, usize>,
    list: Vec<Sum<Name>>,
}

impl Checker {
    /// The type and the code of the extern with the number `k`.
    pub fn infer_extern(&mut self, k: usize, pos: Pos) -> Checked<Typed> {
        if let Some(done) = self.extern_code.get(&k) {
            return Ok(done.clone());
        }
        let declared = self.externs[k].clone();
        let (ty, passing) = self.check_extern(&declared)?;
        self.signatures.insert(k, passing);
        let done = (ty, Core::Prim(format!("#extern:{k}").into(), pos).into());
        self.extern_code.insert(k, done.clone());
        Ok(done)
    }

    fn check_extern(&mut self, declared: &Extern) -> Checked<(TypeId, Passing)> {
        let pos = declared.pos;
        let ty = self.annotation(&declared.ty)?;
        if !self.types.free_vars(ty).is_empty() {
            return fail("E0433", pos, "`extern`: the type must be concrete (no type variables)");
        }
        let (params, result) = self.types.split_function(ty);
        let (is_io, result) = self.extern_result(result, pos)?;
        if params.is_empty() && !is_io {
            return fail("E0434", pos, "`extern`: the type must be a function type or a non-function `Io a`");
        }
        let mut sums = Sums::default();
        let params = params.into_iter().map(|t| self.passed(t, 0, &mut sums, pos)).collect::<Checked<_>>()?;
        let result = self.passed(result, 0, &mut sums, pos)?;
        let signature = Signature { params, result, sums: sums.list, is_io };
        let module = self.load_module(&declared.module).or_else(|(code, msg)| fail(code, pos, format!("`extern`: {msg}")))?;
        let file = &declared.module;
        if let Some((from, name)) = module.imports.iter().find(|(from, _)| from != "wasi_snapshot_preview1") {
            return fail("E0435", pos, format!("`extern`: the module `{file}` imports `{from}.{name}`, which cannot be provided (only WASI 0.1 imports are provided)"));
        }
        if !module.imports.is_empty() && !is_io {
            let name = &declared.name;
            return fail("E0436", pos, format!("`extern`: the module `{file}` has imports, so `{name}` must be declared with an Io return type"));
        }
        for function in [&*declared.function, "alloc"] {
            if !module.functions.contains_key(function) {
                return fail("E0437", pos, format!("`extern`: the module `{file}` does not export the function `{function}`"));
            }
        }
        Ok((ty, Passing { module, signature }))
    }

    /// Whether the result is a computation, and the type of its value.
    fn extern_result(&mut self, result: TypeId, pos: Pos) -> Checked<(bool, TypeId)> {
        let Type::Con(d, args) = self.types.view(result) else { return Ok((false, result)) };
        if d != self.builtin.eff || args.len() != 2 {
            return Ok((false, result));
        }
        let (effects, tail) = self.types.split_row(args[0]);
        let is_io = match effects[..] {
            [effect] => matches!(self.types.view(effect), Type::Con(d, _) if d == self.builtin.io),
            _ => false,
        };
        if !is_io || !matches!(self.types.view(tail), Type::EmptyRow) {
            return fail("E0539", pos, "`extern`: a function with effects is declared with the type `Eff {Io} a`");
        }
        Ok((true, args[1]))
    }

    /// How a value of this type is passed to a module, which is only possible for some types.
    fn passed(&mut self, t: TypeId, depth: usize, sums: &mut Sums, pos: Pos) -> Checked<Passed> {
        if depth > MAX_TYPE_DEPTH {
            return fail("E0431", pos, "`extern`: the type is nested too deeply");
        }
        let BuiltinTypes { num, float, text, bytes, .. } = self.builtin;
        match self.types.view(t) {
            Type::Con(d, _) if d == num => Ok(Passed::Num),
            Type::Con(d, _) if d == float => Ok(Passed::Float),
            Type::Con(d, _) if d == text => Ok(Passed::Text),
            Type::Con(d, _) if d == bytes => Ok(Passed::Bytes),
            Type::Con(d, args) if self.types.decls[d].is_sum => {
                let shown = self.types.show(t);
                if let Some(i) = sums.numbers.get(&shown) {
                    return Ok(Passed::Sum(*i));
                }
                let i = sums.list.len();
                sums.numbers.insert(shown, i);
                sums.list.push(Vec::new());
                let name = &self.types.decls[d].name;
                let sum = self.sums.iter().find(|s| s.name == *name).expect("a sum type").clone();
                for (ctor, fields) in sum.ctors.iter().zip(self.types.fields_of(d, &args)) {
                    let fields = fields.into_iter().map(|f| self.passed(f, depth + 1, sums, pos)).collect::<Checked<_>>()?;
                    sums.list[i].push((ctor.name.clone(), fields));
                }
                Ok(Passed::Sum(i))
            }
            _ => {
                let ty = self.types.show(t);
                fail("E0432", pos, format!("`extern`: only Num, Bytes, Float, Text and types defined with `type` can be passed (`{ty}` cannot)"))
            }
        }
    }

    // ---- modules ----

    fn load_module(&mut self, file: &Name) -> Result<Rc<Module>, (&'static str, String)> {
        if let Some(module) = self.modules.loaded.get(file) {
            return Ok(module.clone());
        }
        let path = Path::new(&self.modules.base).join(&**file);
        let bytes: Option<Arc<[u8]>> = match &self.modules.given {
            Some(files) => files.get(&*path.to_string_lossy()).cloned(),
            None => read_file(&path).map(Arc::from),
        };
        let bytes = bytes.ok_or_else(|| ("E0704", format!("cannot read the module file `{file}`")))?;
        let refused = |why: String| ("E0705", format!("cannot load the module file `{file}` as wasm: {why}"));
        let module = Module::read(file, &bytes).ok_or_else(|| refused("it is not a valid module".into()))?;
        if let (Some(_), Some((from, name))) = (&self.modules.given, module.imports.first()) {
            let why = "the browser version cannot use modules with imports such as WASI";
            return Err(refused(format!("{why} (import: {from}.{name})")));
        }
        match module.version {
            Version::Missing => {
                return Err(("E0702", format!("the module `{file}` does not export ranuncula_abi_version : () -> i32, which returns its ABI version")))
            }
            Version::Known(v) if v != ABI => {
                return Err(("E0701", format!("the module `{file}` uses ABI version {v} (ranuncula_abi_version); Rana supports {ABI}")))
            }
            Version::Known(_) | Version::Computed => (),
        }
        let module = Rc::new(module);
        self.modules.loaded.insert(file.clone(), module.clone());
        Ok(module)
    }
}

fn read_file(path: &Path) -> Option<Vec<u8>> {
    let info = std::fs::metadata(path).ok()?;
    if !info.is_file() || info.len() > MAX_MODULE {
        return None;
    }
    std::fs::read(path).ok()
}

/// What the checker needs to know about a wasm module.
pub struct Module {
    pub file: ModuleFile,
    /// module and name
    imports: Vec<(String, String)>,
    /// the exported functions
    functions: HashMap<String, usize>,
    version: Version,
}

/// What `ranuncula_abi_version` returns.
enum Version {
    /// there is no such function : () -> i32
    Missing,
    Known(i32),
    /// it does more than to return a constant, so only a run of the module can tell
    Computed,
}

const VOID: u8 = 0x40;
const I32: u8 = 0x7f;

impl Module {
    /// Reads the sections with types, imports, functions, exports and code. None: this is not a wasm module.
    fn read(name: &str, all: &Arc<[u8]>) -> Option<Module> {
        let mut file = Reader { bytes: all };
        if file.take(8)? != b"\0asm\x01\0\0\0" {
            return None;
        }
        let mut types = Vec::new();
        let mut imports = Vec::new();
        // the numbers of the types of the functions, first of those that are imported
        let mut signatures = Vec::new();
        let mut functions = HashMap::new();
        let mut bodies = Vec::new();
        while !file.bytes.is_empty() {
            let section = file.byte()?;
            let mut r = Reader { bytes: file.sized()? };
            let count = if matches!(section, 1 | 2 | 3 | 7 | 10) { r.number()? } else { 0 };
            for _ in 0..count {
                match section {
                    1 => {
                        r.byte()?;
                        types.push((r.sized()?, r.sized()?));
                    }
                    2 => {
                        imports.push((r.name()?, r.name()?));
                        match r.byte()? {
                            0 => signatures.push(r.number()?),
                            1 => {
                                r.byte()?;
                                r.limits()?;
                            }
                            2 => r.limits()?,
                            _ => _ = r.take(2)?,
                        }
                    }
                    3 => signatures.push(r.number()?),
                    7 => {
                        let (name, kind, index) = (r.name()?, r.byte()?, r.number()?);
                        if kind == 0 {
                            functions.insert(name, index);
                        }
                    }
                    _ => bodies.push(r.sized()?),
                }
            }
        }
        let imported = signatures.len().checked_sub(bodies.len())?;
        let code = Code { types, signatures, imported, bodies };
        let version = match functions.get("ranuncula_abi_version") {
            Some(f) if code.result(*f)? == I32 => code.constant(*f, 0).map_or(Version::Computed, Version::Known),
            _ => Version::Missing,
        };
        let file = ModuleFile { name: name.to_string(), bytes: all.clone() };
        Some(Module { file, imports, functions, version })
    }
}

struct Code<'a> {
    /// parameters and results
    types: Vec<(&'a [u8], &'a [u8])>,
    signatures: Vec<usize>,
    /// how many functions are imported
    imported: usize,
    bodies: Vec<&'a [u8]>,
}

impl Code<'_> {
    /// The type of the result of a function without parameters: `VOID` if it has none. Another function gives 0.
    fn result(&self, function: usize) -> Option<u8> {
        Some(match self.types.get(*self.signatures.get(function)?)? {
            ([], []) => VOID,
            ([], [result]) => *result,
            _ => 0,
        })
    }

    /// The number that a function returns, if it does nothing else than to return a constant or the result of such a
    /// function. (A module can call the functions that set it up before that.)
    fn constant(&self, function: usize, depth: usize) -> Option<i32> {
        let mut r = Reader { bytes: self.bodies.get(function.checked_sub(self.imported)?)? };
        if depth > 8 || r.number()? != 0 {
            return None;
        }
        let mut value = None;
        loop {
            match r.byte()? {
                0x41 => value = Some(r.signed()?),
                0x10 => {
                    let called = r.number()?;
                    match self.result(called)? {
                        VOID => (),
                        I32 => value = Some(self.constant(called, depth + 1)?),
                        _ => return None,
                    }
                }
                0x0b | 0x0f => return value,
                _ => return None,
            }
        }
    }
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

    fn byte(&mut self) -> Option<u8> {
        self.take(1).map(|b| b[0])
    }

    /// An unsigned number: 7 bits in each byte, the lowest first.
    fn number(&mut self) -> Option<usize> {
        let (mut n, mut shift) = (0, 0);
        loop {
            let b = self.byte()?;
            n |= usize::from(b & 0x7f).checked_shl(shift)?;
            shift += 7;
            if b < 0x80 {
                return Some(n);
            }
        }
    }

    fn signed(&mut self) -> Option<i32> {
        let (mut n, mut shift) = (0i32, 0);
        loop {
            let b = self.byte()?;
            n |= i32::from(b & 0x7f).checked_shl(shift)?;
            shift += 7;
            if b < 0x80 {
                let is_negative = b & 0x40 != 0 && shift < 32;
                return Some(if is_negative { n | (-1 << shift) } else { n });
            }
        }
    }

    fn sized(&mut self) -> Option<&'a [u8]> {
        let n = self.number()?;
        self.take(n)
    }

    fn name(&mut self) -> Option<String> {
        String::from_utf8(self.sized()?.to_vec()).ok()
    }

    /// The size of a memory or a table.
    fn limits(&mut self) -> Option<()> {
        let has_maximum = self.byte()? & 1 != 0;
        self.number()?;
        if has_maximum {
            self.number()?;
        }
        Some(())
    }
}
