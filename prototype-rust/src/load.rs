//! Reads the files that `rana.DumpCode` of the Scala version writes (`rana/jvm/src/main/scala/rana/DumpCode.scala`
//! describes the format): the intermediate code of a program and of the prelude.

use crate::code::*;
use num_bigint::BigInt;

/// The version of the format.
pub const FORMAT: u64 = 1;

struct Reader<'a> {
    bytes: &'a [u8],
}

type Read<T> = Result<T, String>;

impl Reader<'_> {
    fn take(&mut self, n: usize) -> Read<&[u8]> {
        if n > self.bytes.len() {
            return Err("the file ends too early".to_string());
        }
        let (a, b) = self.bytes.split_at(n);
        self.bytes = b;
        Ok(a)
    }

    fn num(&mut self) -> Read<u64> {
        let mut v = 0;
        for shift in (0..64).step_by(7) {
            let b = self.take(1)?[0];
            v |= ((b & 0x7f) as u64) << shift;
            if b < 0x80 {
                return Ok(v);
            }
        }
        Err("a number is too long".to_string())
    }

    /// A number below `limit`: an index in a table that is already read, or a count.
    fn below(&mut self, limit: usize, what: &str) -> Read<u32> {
        let n = self.num()?;
        if n < limit as u64 { Ok(n as u32) } else { Err(format!("{what} {n} is out of range")) }
    }

    fn count(&mut self) -> Read<usize> {
        // every item takes at least one byte
        let limit = self.bytes.len() + 1;
        Ok(self.below(limit, "the count")? as usize)
    }

    fn text(&mut self) -> Read<String> {
        let n = self.count()?;
        String::from_utf8(self.take(n)?.to_vec()).map_err(|_| "a text is not UTF-8".to_string())
    }

    fn big(&mut self) -> Read<BigInt> {
        self.text()?.parse().map_err(|_| "a number is malformed".to_string())
    }

    fn list(&mut self, p: &mut Program) -> Read<List> {
        let n = self.count()?;
        let items = (0..n).map(|_| self.node(p)).collect::<Read<Vec<_>>>()?;
        if n >= 0x1_0000 {
            return Err("too many operands".to_string());
        }
        Ok(p.list(&items))
    }

    /// The index of a node that is already read.
    fn node(&mut self, p: &Program) -> Read<CodeId> {
        self.below(p.nodes.len(), "the node")
    }

    fn flag(&mut self) -> Read<bool> {
        Ok(self.below(2, "the flag")? == 1)
    }
}

fn small(n: u64) -> Read<u16> {
    u16::try_from(n).map_err(|_| "a count of fields is too large".to_string())
}

/// `globals`: how many there are, which the file says only after the nodes. They are checked at the end.
fn node(r: &mut Reader, p: &mut Program, max_glob: &mut u64) -> Read<Code> {
    Ok(match r.num()? {
        tag @ 0..=6 => {
            let l = match tag {
                0 => Lit::Num(r.big()?),
                1 => Lit::Ratio(r.big()?, r.big()?),
                2 => Lit::Float(u64::from_le_bytes(r.take(8)?.try_into().unwrap())),
                3 => Lit::Text(r.text()?),
                4 => Lit::Con(r.below(p.ctors.len(), "the constructor")?),
                5 => Lit::Prim(r.below(p.prims.len(), "the built-in")?),
                _ => Lit::Op { key: { let k = r.text()?; p.text_index(&k) }, arity: r.below(256, "the arity")? },
            };
            p.lits.push(l);
            Code::Lit(p.lits.len() as u32 - 1)
        }
        7 => Code::Ref { depth: r.num()? as u32, idx: r.num()? as u32 },
        8 => {
            let g = r.num()?;
            *max_glob = g.max(*max_glob);
            Code::Glob(g as u32)
        }
        9 => Code::Lam { arity: small(r.num()?)? as u32, body: r.node(p)? },
        10 => Code::Let { rhss: r.list(p)?, body: r.node(p)? },
        11 => Code::App { f: r.node(p)?, args: r.list(p)? },
        12 => Code::MkCon { ctor: r.below(p.ctors.len(), "the constructor")?, args: r.list(p)? },
        13 => Code::Switch {
            scrut: r.node(p)?,
            tag: small(r.num()?)?,
            nfields: small(r.num()?)?,
            on_match: r.node(p)?,
            on_fail: r.node(p)?,
        },
        14 => {
            let scrut = r.node(p)?;
            let Code::Lit(lit) = p.nodes[r.node(p)? as usize] else { return Err("not a literal".to_string()) };
            Code::IfLit { scrut, lit, on_match: r.node(p)?, on_fail: r.node(p)? }
        }
        15 => {
            p.texts.push(r.text()?);
            Code::NoMatch(p.texts.len() as u32 - 1)
        }
        16 => Code::Select { scrut: r.node(p)?, arms: r.list(p)? },
        17 => {
            let comp = r.node(p)?;
            let mut ops = Vec::new();
            for _ in 0..r.count()? {
                let key = r.text()?;
                ops.push(Op { key: p.text_index(&key), wrap: r.flag()?, arm: r.node(p)? });
            }
            let pure = if r.flag()? { Some(r.node(p)?) } else { None };
            let wrap = r.flag()?;
            p.handlers.push(Handler { comp, ops, pure: pure.map(|c| (c, wrap)) });
            Code::MkHandle(p.handlers.len() as u32 - 1)
        }
        t => return Err(format!("the kind of node {t} is unknown")),
    })
}

pub fn load(bytes: &[u8]) -> Result<Program, String> {
    let mut r = Reader { bytes };
    if r.take(4)? != b"RIR\n" {
        return Err("not a file of rana.DumpCode".to_string());
    }
    let format = r.num()?;
    if format != FORMAT {
        return Err(format!("the file has the format {format}, and this program reads the format {FORMAT}"));
    }
    let _version = r.text()?;
    let mut p = Program::empty();
    for _ in 0..r.count()? {
        let (name, type_name) = (r.text()?, r.text()?);
        let (tag, arity) = (small(r.num()?)?, small(r.num()?)?);
        let fields = if r.flag()? { Some((0..r.count()?).map(|_| r.text()).collect::<Read<_>>()?) } else { None };
        p.ctors.push(Ctor { name, type_name, tag, arity, fields });
    }
    for _ in 0..r.count()? {
        let name = r.text()?;
        let c = r.below(p.ctors.len(), "the constructor")?;
        p.prelude.insert(name, c);
    }
    for _ in 0..r.count()? {
        let prim = Prim { name: r.text()?, arity: r.below(256, "the arity")? };
        p.prims.push(prim);
    }
    let mut max_glob = 0;
    for _ in 0..r.count()? {
        let n = node(&mut r, &mut p, &mut max_glob)?;
        p.nodes.push(n);
    }
    for _ in 0..r.count()? {
        let name = r.text()?;
        let code = r.node(&p)?;
        p.globals.push(Global { name, code });
    }
    if max_glob >= p.globals.len() as u64 {
        return Err(format!("the global {max_glob} is out of range"));
    }
    let n = p.globals.len();
    p.entry = if r.flag()? { Some(r.below(n, "the global")?) } else { None };
    p.inspect = if r.flag()? { Some(r.below(n, "the global")?) } else { None };
    for _ in 0..r.count()? {
        let test = (r.text()?, r.below(n, "the global")?);
        p.tests.push(test);
    }
    if r.bytes.is_empty() { Ok(p) } else { Err("the file has more than one program".to_string()) }
}
