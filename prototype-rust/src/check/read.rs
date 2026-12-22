//! Reads the trees that `rana.DumpCheck` of the Scala version writes (`rana/jvm/src/main/scala/rana/DumpCheck.scala`
//! describes the format).

use super::core::Literal;
use super::tree::*;
use super::types::Name;
use std::rc::Rc;

/// The version of the format.
pub const FORMAT: usize = 2;

type Read<T> = Result<T, String>;

struct Reader<'a> {
    bytes: &'a [u8],
    texts: Vec<Name>,
    nodes: Vec<ExprRef>,
    first_source: usize,
}

/// Reads a tree. Its sources get the numbers from `first_source` on.
pub fn read(bytes: &[u8], first_source: usize) -> Read<Tree> {
    let bytes = bytes.strip_prefix(b"RCT\n").ok_or("not a tree of rana.DumpCheck")?;
    let mut r = Reader { bytes, texts: Vec::new(), nodes: Vec::new(), first_source };
    let format = r.num()?;
    if format != FORMAT {
        return Err(format!("the format is {format}, but this program reads {FORMAT}"));
    }
    r.texts = r.list(Reader::text)?;
    let sources = r.list(Reader::name)?;
    for _ in 0..r.num()? {
        let node = r.node()?;
        r.nodes.push(node);
    }
    let tree = Tree {
        sources,
        sums: r.list(|r| r.sum().map(Rc::new))?,
        operations: r.list(|r| {
            let name = r.name()?;
            r.num()?; // the number of arguments
            Ok(name)
        })?,
        uncommon_fields: r.list(Reader::name)?,
        builtins: r.list(|r| Ok(Builtin { name: r.name()?, is_io: r.flag()?, ty: r.expr()? }))?,
        externs: r.list(|r| {
            Ok(Extern { ty: r.expr()?, module: r.name()?, function: r.name()?, name: r.name()?, pos: r.pos()? })
        })?,
        items: r.items()?,
        namespaces: r.list(Reader::namespace)?,
        entry: r.option(|r| Ok((r.name()?, r.pos()?)))?,
        needs_entry: r.flag()?,
        base: r.name()?,
    };
    if r.bytes.is_empty() {
        Ok(tree)
    } else {
        Err("the file has more than a tree".to_string())
    }
}

impl Reader<'_> {
    fn take(&mut self, n: usize) -> Read<&[u8]> {
        if n > self.bytes.len() {
            return Err("the file ends too early".to_string());
        }
        let (taken, rest) = self.bytes.split_at(n);
        self.bytes = rest;
        Ok(taken)
    }

    fn num(&mut self) -> Read<usize> {
        let mut n = 0;
        for shift in (0..63).step_by(7) {
            let byte = usize::from(self.take(1)?[0]);
            n |= (byte & 0x7f) << shift;
            if byte < 0x80 {
                return Ok(n);
            }
        }
        Err("a number is too long".to_string())
    }

    fn flag(&mut self) -> Read<bool> {
        Ok(self.num()? != 0)
    }

    fn list<T>(&mut self, item: impl Fn(&mut Self) -> Read<T>) -> Read<Vec<T>> {
        (0..self.num()?).map(|_| item(self)).collect()
    }

    fn option<T>(&mut self, item: impl Fn(&mut Self) -> Read<T>) -> Read<Option<T>> {
        if self.flag()? { item(self).map(Some) } else { Ok(None) }
    }

    fn text(&mut self) -> Read<Name> {
        let n = self.num()?;
        let text = std::str::from_utf8(self.take(n)?).map_err(|_| "a text is not UTF-8")?;
        Ok(text.into())
    }

    fn name(&mut self) -> Read<Name> {
        let i = self.num()?;
        self.texts.get(i).cloned().ok_or_else(|| format!("the text {i} is out of range"))
    }

    fn pos(&mut self) -> Read<Pos> {
        Ok(Pos { source: self.first_source + self.num()?, offset: self.num()? })
    }

    fn expr(&mut self) -> Read<ExprRef> {
        let i = self.num()?;
        self.nodes.get(i).cloned().ok_or_else(|| format!("the node {i} is out of range"))
    }

    fn node(&mut self) -> Read<ExprRef> {
        let tag = self.num()?;
        let pos = self.pos()?;
        let kind = match tag {
            0 => ExprKind::Var(self.name()?),
            1 => ExprKind::Lit(Literal::Num(self.name()?)),
            2 => {
                let bits = u64::from_str_radix(&self.name()?, 16).map_err(|_| "a float is malformed")?;
                ExprKind::Lit(Literal::Float(bits))
            }
            3 => ExprKind::Lit(Literal::Text(self.name()?)),
            4 => ExprKind::App(self.expr()?, self.list(Reader::expr)?),
            5 => ExprKind::Lambda(self.list(Reader::expr)?, self.expr()?),
            6 => ExprKind::CaseLambda(self.num()?, self.expr()?),
            7 => ExprKind::Bind(self.name()?, self.expr()?, self.expr()?),
            8 => ExprKind::Sugar(self.name()?, self.list(|r| Ok((r.expr()?, r.flag()?)))?),
            9 => ExprKind::Case(
                self.expr()?,
                self.list(|r| {
                    Ok(Arm {
                        patterns: r.list(Reader::pattern)?,
                        guard: r.option(Reader::expr)?,
                        body: r.expr()?,
                        pos: r.pos()?,
                    })
                })?,
            ),
            10 => ExprKind::Destructure(self.pattern()?, self.expr()?, self.expr()?),
            11 => ExprKind::Block(
                self.list(|r| {
                    Ok(LocalDef {
                        name: r.name()?,
                        pos: r.pos()?,
                        annotation: r.option(Reader::expr)?,
                        value: r.expr()?,
                    })
                })?,
                self.expr()?,
            ),
            12 => ExprKind::At(self.expr()?, self.expr()?),
            13 => ExprKind::Handle(
                self.expr()?,
                self.list(|r| Ok(HandleArm { op: r.name()?, pos: r.pos()?, function: r.expr()? }))?,
            ),
            _ => return Err(format!("unknown node {tag}")),
        };
        Ok(Expr::new(kind, pos))
    }

    fn pattern(&mut self) -> Read<Pattern> {
        let tag = self.num()?;
        let pos = self.pos()?;
        let kind = match tag {
            0 => PatternKind::Wild,
            1 => PatternKind::Var(self.name()?),
            2 => PatternKind::Lit(self.expr()?),
            3 => PatternKind::Ctor(self.name()?, self.list(Reader::pattern_arg)?),
            4 => PatternKind::List {
                front: self.list(Reader::pattern)?,
                rest: self.option(|r| Ok((r.name()?, r.pos()?)))?,
                back: self.list(Reader::pattern)?,
            },
            _ => return Err(format!("unknown pattern {tag}")),
        };
        Ok(Pattern { kind, pos })
    }

    fn pattern_arg(&mut self) -> Read<PatternArg> {
        if self.flag()? {
            Ok(PatternArg::Field(self.name()?, self.pos()?, self.option(Reader::pattern)?))
        } else {
            self.pattern().map(PatternArg::Positional)
        }
    }

    fn sum(&mut self) -> Read<SumType> {
        Ok(SumType {
            name: self.name()?,
            path: self.option(|r| r.list(Reader::name))?,
            params: self.num()?,
            ctors: self.list(|r| {
                Ok(Ctor {
                    name: r.name()?,
                    arity: r.num()?,
                    fields: r.option(|r| r.list(Reader::name))?,
                    strict: r.list(Reader::flag)?,
                })
            })?,
        })
    }

    fn namespace(&mut self) -> Read<Namespace> {
        Ok(Namespace { name: self.name()?, path: self.list(Reader::name)?, pos: self.pos()?, items: self.items()? })
    }

    fn items(&mut self) -> Read<Vec<Item>> {
        self.list(Reader::item)
    }

    fn item(&mut self) -> Read<Item> {
        let tag = self.num()?;
        if tag == 5 {
            let ns = self.namespace()?;
            return Ok(Item { name: ns.name.clone(), pos: ns.pos, kind: ItemKind::Namespace(ns) });
        }
        let name = self.name()?;
        let pos = self.pos()?;
        let kind = match tag {
            0 => ItemKind::Type(self.expr()?),
            1 => ItemKind::Annotation {
                ty: self.expr()?,
                needs: self.list(|r| {
                    Ok(Where { var: r.name()?, names: r.list(|r| Ok((r.name()?, r.pos()?)))? })
                })?,
            },
            2 => ItemKind::Def { value: self.expr()?, generated: self.flag()? },
            3 => ItemKind::Declaration(self.expr()?),
            4 => ItemKind::Implementation {
                ty: self.expr()?,
                value: self.expr()?,
                derived: self.flag()?,
                conditional: self.flag()?,
            },
            6 => ItemKind::Effect(self.num()?),
            7 => ItemKind::Deprecated(self.name()?),
            _ => return Err(format!("unknown item {tag}")),
        };
        Ok(Item { name, pos, kind })
    }
}
