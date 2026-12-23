//! The functions of `Regex`. A `REGEX` object has its pattern in slot 0, and in `aux` the number of the compiled
//! pattern plus 1, or 0 before it is first used.

use crate::heap::{kind, Id};
use crate::machine::{fail_code, Error, Machine, Step, Val};
use crate::room;
use crate::regex::{self, Pattern};
use std::rc::Rc;

fn regex_arg(m: &Machine) -> Result<Id, Box<Error>> {
    match m.arg(0) {
        Val::Obj(r) if m.heap.kind(r) == kind::REGEX => Ok(r),
        _ => super::wrong("a Regex"),
    }
}

/// The compiled pattern of the first argument.
fn pattern(m: &mut Machine) -> Result<Rc<Pattern>, Box<Error>> {
    let r = regex_arg(m)?;
    if m.heap.aux(r) == 0 {
        let Ok(number) = regex::number(&m.str_of(m.child(r, 0))) else { return super::wrong("a valid pattern") };
        m.heap.set_aux(r, number + 1);
    }
    Ok(regex::get(m.heap.aux(r) - 1))
}

/// A `REGEX` object for the pattern in the first argument.
fn new_regex(m: &mut Machine, aux: u32) -> Result<Id, Box<Error>> {
    let r = m.alloc(kind::REGEX, aux, 1)?;
    m.heap.set(r, 0, m.heap.slot(m.args, 0) as u64);
    Ok(m.keep(r))
}

pub fn text_of(m: &mut Machine) -> Step {
    let r = regex_arg(m)?;
    m.force(m.heap.slot(r, 0));
    Ok(())
}

/// The desugaring checked the pattern.
pub fn checked(m: &mut Machine) -> Step {
    let _ = m.s(0)?;
    let r = new_regex(m, 0)?;
    m.give_object(r)
}

pub fn compile(m: &mut Machine) -> Step {
    match regex::number(&m.s(0)?) {
        Ok(number) => {
            let r = new_regex(m, number + 1)?;
            m.give_ok(r)
        }
        Err(msg) => m.give_error_text("InvalidRegex", &msg),
    }
}

pub fn matches(m: &mut Machine) -> Step {
    match pattern(m)?.matches_all_of(&m.s(1)?) {
        Ok(b) => m.give_bool(b),
        // the Scala version stops there too, inside of its module for regular expressions
        Err(_) => fail_code("R0008", "the wasm function regex.matches_id trapped: Trapped on unreachable instruction"),
    }
}

pub fn find(m: &mut Machine) -> Step {
    let found = pattern(m)?.any.find(&m.s(1)?).map(|f| f.as_str().to_string());
    m.give_maybe_text(found)
}

pub fn find_all(m: &mut Machine) -> Step {
    let (p, text) = (pattern(m)?, m.s(1)?);
    m.give_texts(p.any.find_iter(&text).map(|f| f.as_str()))
}

pub fn groups(m: &mut Machine) -> Step {
    let (p, text) = (pattern(m)?, m.s(1)?);
    let Some(found) = p.any.captures(&text) else { return m.give_maybe(None) };
    let mut groups = Vec::new();
    for g in found.iter() {
        groups.push(match g {
            Some(g) => {
                let t = m.new_text(g.as_str())?;
                m.con(m.known.some, &[t])?
            }
            None => m.consts.none,
        });
    }
    let l = m.list(&groups)?;
    m.give_maybe(Some(l))
}

pub fn named_groups(m: &mut Machine) -> Step {
    let (p, text) = (pattern(m)?, m.s(1)?);
    let Some(found) = p.named_groups(&text) else { return m.give_maybe(None) };
    let mut pairs = Vec::new();
    for (name, value) in found {
        pairs.push((m.new_text(name)?, m.new_text(value)?));
    }
    let map = m.map_of_sorted(&pairs)?;
    m.give_maybe(Some(map))
}

pub fn replace(m: &mut Machine) -> Step {
    let (with, text) = (m.s(1)?, m.s(2)?);
    let p = pattern(m)?;
    let (mut out, mut from) = (String::new(), 0);
    let mut add = |found: ::regex::Match, new: &str| {
        room::add(&mut out, &text[from..found.start()])?;
        from = found.end();
        room::add(&mut out, new)
    };
    if with.contains('$') {
        for groups in p.any.captures_iter(&text) {
            let mut new = String::new();
            groups.expand(&with, &mut new);
            add(groups.get_match(), &new)?;
        }
    } else {
        for found in p.any.find_iter(&text) {
            add(found, &with)?;
        }
    }
    room::add(&mut out, &text[from..])?;
    m.give_text(&out)
}

pub fn split(m: &mut Machine) -> Step {
    let (p, text) = (pattern(m)?, m.s(1)?);
    m.give_texts(p.any.split(&text))
}
