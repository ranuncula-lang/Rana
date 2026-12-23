//! Reading and writing `Json` values. Both have stacks of their own, so a document may be nested deeply.

use crate::heap::Id;
use crate::json::{escape, number_text, Problem, Read, Reader};
use crate::machine::{Error, Machine, Step};
use crate::num::{self, Literal};
use crate::room;
use super::add_escaped;

/// The constructors of `Json` in the order of the type.
const NULL: u16 = 0;
const BOOL: u16 = 1;
const NUMBER: u16 = 2;
const STRING: u16 = 3;
const ARRAY: u16 = 4;

/// An array or object that is being read. Its values so far are in `tmp`, `count` of them from `mark` on; in an object
/// each has its key before it.
struct Open {
    is_object: bool,
    mark: usize,
    count: usize,
}

impl Open {
    fn add(&mut self, m: &mut Machine, id: Id) -> Step {
        m.tmp.truncate(self.mark + self.count);
        room::push(&mut m.tmp, id)?;
        self.count += 1;
        Ok(())
    }

    fn add_key(&mut self, m: &mut Machine, r: &mut Reader) -> Result<(), Stop> {
        let key = key(r)?;
        let key = m.new_text(&key)?;
        Ok(self.add(m, key)?)
    }
}

/// A problem of the document, or an error of the machine.
enum Stop {
    Problem(Problem),
    Error(Box<Error>),
}

impl From<Problem> for Stop {
    fn from(p: Problem) -> Stop {
        Stop::Problem(p)
    }
}

impl From<Box<Error>> for Stop {
    fn from(e: Box<Error>) -> Stop {
        Stop::Error(e)
    }
}

pub fn parse(m: &mut Machine) -> Step {
    let text = m.s(0)?;
    let mut r = Reader::new(&text);
    match read(m, &mut r) {
        Ok(v) => m.give_ok(v),
        Err(Stop::Error(e)) => Err(e),
        Err(Stop::Problem(Problem::TooBig)) => m.give_error("OutOfRange"),
        Err(Stop::Problem(Problem::Invalid(at, msg))) => m.give_error_text("InvalidJson", &r.message(at, &msg)),
    }
}

fn read(m: &mut Machine, r: &mut Reader) -> Result<Id, Stop> {
    let mut open: Vec<Open> = Vec::new();
    loop {
        r.skip_spaces();
        let mut value = match r.peek() {
            Some(start @ (b'{' | b'[')) => {
                r.at += 1;
                r.skip_spaces();
                let mut new = Open { is_object: start == b'{', mark: m.tmp.len(), count: 0 };
                if r.skip(if new.is_object { b'}' } else { b']' }) {
                    close(m, new)?
                } else {
                    if new.is_object {
                        new.add_key(m, r)?;
                    }
                    room::push(&mut open, new)?;
                    continue;
                }
            }
            Some(b'"') => {
                let s = r.string()?;
                let t = m.new_text(&s)?;
                m.named("Json.String", &[t])?
            }
            Some(b't') => word(m, r, "true", true)?,
            Some(b'f') => word(m, r, "false", false)?,
            Some(b'n') => {
                r.word("null")?;
                m.named("Json.Null", &[])?
            }
            Some(b'-' | b'0'..=b'9') => {
                let q = r.number()?;
                let n = m.new_q(&q)?;
                m.named("Json.Number", &[n])?
            }
            _ => r.expected("a value")?,
        };
        // the value may be the last one of the arrays and objects around it
        loop {
            r.skip_spaces();
            let Some(o) = open.last_mut() else {
                return if r.at_end() { Ok(value) } else { Ok(r.unexpected()?) };
            };
            // of the objects made for the value only itself stays
            o.add(m, value)?;
            if r.skip(b',') {
                if o.is_object {
                    o.add_key(m, r)?;
                }
                break;
            }
            let (end, what) = if o.is_object { (b'}', "',' or '}'") } else { (b']', "',' or ']'") };
            if !r.skip(end) {
                r.expected(what)?;
            }
            value = close(m, open.pop().unwrap())?;
        }
    }
}

fn word(m: &mut Machine, r: &mut Reader, word: &str, value: bool) -> Result<Id, Stop> {
    r.word(word)?;
    let b = m.bool(value);
    let b = m.object(b)?;
    Ok(m.named("Json.Bool", &[b])?)
}

/// A key and the colon after it.
fn key(r: &mut Reader) -> Read<String> {
    r.skip_spaces();
    if r.peek() != Some(b'"') {
        r.expected("a key (a string)")?;
    }
    let key = r.string()?;
    r.skip_spaces();
    if !r.skip(b':') {
        r.expected("':'")?;
    }
    Ok(key)
}

/// The value of an array or object that is read to its end. Of a key that is there more than once, the last value counts.
fn close(m: &mut Machine, o: Open) -> Result<Id, Box<Error>> {
    room::check(size_of::<Id>() * o.count)?;
    let values = m.tmp[o.mark..o.mark + o.count].to_vec();
    if !o.is_object {
        let l = m.list(&values)?;
        return m.named("Json.Array", &[l]);
    }
    let mut pairs: Vec<(Id, Id)> = values.chunks(2).map(|pair| (pair[0], pair[1])).collect();
    pairs.reverse();
    // this keeps the order of equal keys, and `dedup` the first of them
    pairs.sort_by(|a, b| m.heap.compare_texts(a.0, b.0));
    pairs.dedup_by(|a, b| m.heap.same_text(a.0, b.0));
    let map = m.map_of_sorted(&pairs)?;
    m.named("Json.Object", &[map])
}

/// The number that is the shortest decimal for a Float; `Null` if it is not finite.
pub fn of_float(m: &mut Machine) -> Step {
    let x = m.f(0)?;
    let v = match num::literal(&num::float_text(x)) {
        _ if !x.is_finite() => m.named("Json.Null", &[])?,
        Literal::Num(q) => {
            let n = m.new_q(&q)?;
            m.named("Json.Number", &[n])?
        }
        _ => return super::wrong("a number"),
    };
    m.give_object(v)
}

/// The text of the evaluated value in the first argument. `pretty`: a line for each element, indented by two spaces.
pub fn write(m: &mut Machine, pretty: bool) -> Step {
    enum Work {
        Value(Id, usize),
        /// What is before an element: its key in an object. The first one has no comma.
        Before { first: bool, key: Option<Id>, depth: usize },
        /// The cell of an array, and whether it is the first one.
        Rest(Id, bool, usize),
        Close(char, usize),
    }
    let new_line = |out: &mut String, depth: usize| {
        if pretty {
            out.push('\n');
            out.push_str(&"  ".repeat(depth));
        }
    };
    let mut out = String::new();
    let mut work = vec![Work::Value(m.child(m.args, 0), 0)];
    while let Some(w) = work.pop() {
        let (Work::Value(_, depth) | Work::Before { depth, .. } | Work::Rest(.., depth) | Work::Close(_, depth)) = w;
        room::lengthen(&mut out, 2 * depth + 16)?;
        let (value, depth) = match w {
            Work::Value(value, depth) => (value, depth),
            Work::Before { first, key, depth } => {
                if !first {
                    out.push(',');
                }
                new_line(&mut out, depth);
                if let Some(key) = key {
                    write_string(m, &mut out, key)?;
                    out.push_str(if pretty { ": " } else { ":" });
                }
                continue;
            }
            Work::Rest(cell, first, depth) => {
                if m.heap.len(cell) == 2 {
                    room::push(&mut work, Work::Rest(m.child(cell, 1), false, depth))?;
                    room::push(&mut work, Work::Value(m.child(cell, 0), depth))?;
                    room::push(&mut work, Work::Before { first, key: None, depth })?;
                }
                continue;
            }
            Work::Close(c, depth) => {
                new_line(&mut out, depth);
                out.push(c);
                continue;
            }
        };
        let tag = m.heap.aux(value) as u16;
        let (start, end, elements) = match tag {
            NULL => {
                out.push_str("null");
                continue;
            }
            BOOL => {
                out.push_str(if m.heap.aux(m.child(value, 0)) as u16 == 0 { "true" } else { "false" });
                continue;
            }
            NUMBER => {
                let number = number_text(&m.num(m.child(value, 0))?);
                room::lengthen(&mut out, number.len())?;
                out.push_str(&number);
                continue;
            }
            STRING => {
                write_string(m, &mut out, m.child(value, 0))?;
                continue;
            }
            ARRAY => ('[', ']', Vec::new()),
            _ => ('{', '}', m.entries_of(m.child(value, 0))?),
        };
        out.push(start);
        if m.heap.len(m.child(value, 0)) == 0 {
            out.push(end);
            continue;
        }
        room::push(&mut work, Work::Close(end, depth))?;
        if tag == ARRAY {
            room::push(&mut work, Work::Rest(m.child(value, 0), true, depth + 1))?;
        }
        for (i, (key, x)) in elements.into_iter().enumerate().rev() {
            room::push(&mut work, Work::Value(x, depth + 1))?;
            room::push(&mut work, Work::Before { first: i == 0, key: Some(key), depth: depth + 1 })?;
        }
    }
    m.give_text(&out)
}

fn write_string(m: &Machine, out: &mut String, text: Id) -> Step {
    room::add(out, "\"")?;
    add_escaped(out, &m.text_of(text)?, |piece| {
        let mut escaped = String::new();
        escape(&mut escaped, piece);
        escaped
    })?;
    // also for the colon
    room::lengthen(out, 8)?;
    out.push('"');
    Ok(())
}
