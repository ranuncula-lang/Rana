//! `inspect` and messages (`eval/Show.scala`).

use crate::heap::{kind, Id};
use crate::machine::{fail, Error, Machine, Val};
use crate::num;

/// Text safe for a terminal, in one line: control characters are written as in `inspect`.
pub fn safe(s: &str) -> String {
    let mut out = String::new();
    for c in s.chars() {
        match c {
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            '\0'..='\u{1f}' | '\u{7f}'..='\u{9f}' => out.push_str(&format!("\\u{{{:X}}}", c as u32)),
            _ => out.push(c),
        }
    }
    out
}

/// Quotes and escapes; other invisible characters stay, unlike in `text::quote`.
fn quote(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\r' => out.push_str("\\r"),
            _ => out.push_str(&safe(c.encode_utf8(&mut [0; 4]))),
        }
    }
    out + "\""
}

enum Item {
    Text(&'static str),
    Name(String),
    Value { id: Id, nested: bool },
}

impl Machine {
    /// What a value is, for messages.
    pub(crate) fn kind_name(&self, v: Val) -> String {
        let Val::Obj(id) = v else { return "a number".to_string() };
        match self.heap.kind(id) {
            kind::BIG | kind::RATIO => "a number",
            kind::FLOAT => "a Float",
            kind::TEXT => "a text",
            kind::CON => return format!("the value `{}`", self.ctors[(self.heap.aux(id) >> 16) as usize].name),
            kind::CLO | kind::PRIM | kind::CONFN => "a function",
            kind::IO => "a computation (Eff)",
            _ => "a value",
        }.to_string()
    }

    /// The inspect form of a value that is evaluated in full.
    pub(crate) fn inspect(&self, id: Id) -> Result<String, Box<Error>> {
        let mut out = String::new();
        let mut work = vec![Item::Value { id, nested: false }];
        while let Some(item) = work.pop() {
            let (id, nested) = match item {
                Item::Text(s) => {
                    out.push_str(s);
                    continue;
                }
                Item::Name(s) => {
                    out.push_str(&s);
                    continue;
                }
                Item::Value { id, nested } => (id, nested),
            };
            let v = self.evaluated(id).unwrap();
            if let Some(q) = self.q_of(v) {
                out.push_str(&q.show());
                continue;
            }
            let Val::Obj(id) = v else { unreachable!() };
            let (n, fields) = (self.heap.len(id), |i| self.heap.slot(id, i));
            match self.heap.kind(id) {
                kind::TEXT => out.push_str(&quote(&self.str_of(id))),
                kind::FLOAT => out.push_str(&num::float_inspect(f64::from_bits(self.heap.word(id, 0)))),
                kind::REGEX => out.push_str(&format!("#re({})", quote(&self.str_of(self.heap.resolve(fields(0)))))),
                kind::CON => {
                    let c = &self.ctors[(self.heap.aux(id) >> 16) as usize];
                    if c.list {
                        out.push('[');
                        work.push(Item::Text("]"));
                        for (i, &x) in self.items(id).iter().enumerate().rev() {
                            work.push(Item::Value { id: x, nested: true });
                            if i > 0 {
                                work.push(Item::Text(" "));
                            }
                        }
                    } else if let (Some(names), true) = (&c.fields, n > 0 && c.name.contains('.')) {
                        out.push_str(&format!("#record({}", c.name));
                        work.push(Item::Text(")"));
                        for (i, name) in names.iter().enumerate().rev() {
                            work.push(Item::Text(")"));
                            work.push(Item::Value { id: fields(i), nested: false });
                            work.push(Item::Name(format!(" ({name} ")));
                        }
                    } else {
                        let brackets = nested && n > 0;
                        out.push_str(if brackets { "(" } else { "" });
                        out.push_str(&c.name);
                        work.push(Item::Text(if brackets { ")" } else { "" }));
                        for i in (0..n).rev() {
                            work.push(Item::Value { id: fields(i), nested: true });
                            work.push(Item::Text(" "));
                        }
                    }
                }
                _ => return fail(format!("{} has no `inspect`", self.kind_name(v))),
            }
        }
        Ok(out)
    }

    /// A text as it is, else its inspect form.
    pub(crate) fn display(&self, id: Id) -> Result<String, Box<Error>> {
        match self.evaluated(id) {
            Some(Val::Obj(t)) if self.heap.kind(t) == kind::TEXT => Ok(self.str_of(t)),
            _ => self.inspect(id),
        }
    }
}
