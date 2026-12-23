//! Which values the arms of a `case` do not handle, and which arms no value reaches.
//!
//! The arms are rows of patterns, one for each value that is still to be looked at. A constructor in the first column
//! splits the rows into those for each constructor of its type, whose fields become columns.

use super::core::Literal;
use super::state::*;
use super::tree::{ExprKind, ExprRef, Pos};
use crate::nest;
use crate::num::{float_text, Q};
use crate::text::quote;

/// What a pattern says about a value.
#[derive(Clone)]
pub enum Cover {
    Any,
    Literal(ExprRef),
    Ctor(CtorRef, Vec<Cover>),
}

type Row = Vec<Cover>;

/// The time to look at the arms can grow exponentially with their number.
const MAX_STEPS: usize = 50000;

/// The check of one `case`.
pub struct Coverage {
    pos: Pos,
    steps: usize,
    /// the arms so far that have no guard
    rows: Vec<Row>,
}

impl Coverage {
    pub fn new(pos: Pos) -> Self {
        Coverage { pos, steps: 0, rows: Vec::new() }
    }

    /// Whether a value reaches an arm with this pattern after the arms before it.
    pub fn is_reached(&mut self, pattern: &Cover) -> Checked<bool> {
        let rows = std::mem::take(&mut self.rows);
        let answer = self.is_useful(&rows, vec![pattern.clone()]);
        self.rows = rows;
        answer
    }

    pub fn add(&mut self, pattern: Cover) {
        self.rows.push(vec![pattern]);
    }

    /// The arms must handle every value.
    pub fn check_complete(mut self) -> Checked<()> {
        let rows = std::mem::take(&mut self.rows);
        match self.missing(&rows, 1)?.as_deref() {
            None => Ok(()),
            Some([Cover::Any]) => fail("E0549", self.pos, "`case` does not handle every value: add a last arm `| _ -> ...` for the values not listed"),
            Some([value]) => fail("E0497", self.pos, format!("`case` does not handle the case `{}`", text(value, true))),
            Some(_) => fail("E0498", self.pos, "`case` does not handle all cases"),
        }
    }

    fn step(&mut self) -> Checked<()> {
        self.steps += 1;
        if self.steps > MAX_STEPS {
            return fail("E0624", self.pos, "implementation limit: `case` is too complex to check for missing or unreachable arms");
        }
        Ok(())
    }

    /// Whether some values match the patterns `q` and none of the rows.
    fn is_useful(&mut self, rows: &[Row], mut q: Row) -> Checked<bool> {
        let _level = nest::level()?;
        self.step()?;
        if q.is_empty() {
            return Ok(rows.is_empty());
        }
        match q.remove(0) {
            Cover::Ctor(c, mut fields) => {
                fields.append(&mut q);
                self.is_useful(&rows_of_ctor(&c, rows), fields)
            }
            Cover::Literal(l) => self.is_useful(&rows_of_literal(&l, rows), q),
            Cover::Any => {
                let heads = self.heads(rows)?;
                if !is_complete(&heads) {
                    return self.is_useful(&rows_of_others(rows), q);
                }
                for c in heads[0].all() {
                    let mut patterns = vec![Cover::Any; c.ctor().arity];
                    patterns.extend(q.iter().cloned());
                    if self.is_useful(&rows_of_ctor(&c, rows), patterns)? {
                        return Ok(true);
                    }
                }
                Ok(false)
            }
        }
    }

    /// Patterns for `columns` values that no row matches.
    fn missing(&mut self, rows: &[Row], columns: usize) -> Checked<Option<Row>> {
        let _level = nest::level()?;
        self.step()?;
        if columns == 0 {
            return Ok(rows.is_empty().then(Vec::new));
        }
        let heads = self.heads(rows)?;
        if is_complete(&heads) {
            for c in heads[0].all() {
                let arity = c.ctor().arity;
                if let Some(mut found) = self.missing(&rows_of_ctor(&c, rows), arity + columns - 1)? {
                    let rest = found.split_off(arity);
                    let mut row = vec![Cover::Ctor(c, found)];
                    row.extend(rest);
                    return Ok(Some(row));
                }
            }
            return Ok(None);
        }
        let first = match heads.first() {
            None => Cover::Any,
            Some(c) => {
                let absent = c.all().find(|a| heads.iter().all(|h| h.index != a.index)).expect("one that is not there");
                let arity = absent.ctor().arity;
                Cover::Ctor(absent, vec![Cover::Any; arity])
            }
        };
        let found = self.missing(&rows_of_others(rows), columns - 1)?;
        Ok(found.map(|rest| [first].into_iter().chain(rest).collect()))
    }

    /// The constructors in the first column.
    fn heads(&self, rows: &[Row]) -> Checked<Vec<CtorRef>> {
        let ctor = |r: &Row| match &r[0] {
            Cover::Ctor(c, _) => Some(c.clone()),
            _ => None,
        };
        let found: Vec<_> = rows.iter().filter_map(ctor).collect();
        let Some(first) = found.first() else { return Ok(found) };
        if rows.iter().any(|r| matches!(r[0], Cover::Literal(_))) {
            return fail("E0496", self.pos, "constructors and literals are mixed in the same position");
        }
        if let Some(other) = found.iter().find(|c| c.sum.name != first.sum.name) {
            let (a, b) = (first.short_name(), other.short_name());
            return fail("E0495", self.pos, format!("constructors of different types, `{a}` and `{b}`, appear in the same position"));
        }
        Ok(found)
    }
}

/// Whether the constructors are all those of their type.
fn is_complete(heads: &[CtorRef]) -> bool {
    heads.first().is_some_and(|c| c.all().all(|a| heads.iter().any(|h| h.index == a.index)))
}

/// What the rows say about the fields and the other columns, for the values made with `c`.
fn rows_of_ctor(c: &CtorRef, rows: &[Row]) -> Vec<Row> {
    let row = |r: &Row| {
        let mut fields = match &r[0] {
            Cover::Ctor(d, fields) if d.index == c.index && d.sum.name == c.sum.name => fields.clone(),
            Cover::Any => vec![Cover::Any; c.ctor().arity],
            _ => return None,
        };
        fields.extend_from_slice(&r[1..]);
        Some(fields)
    };
    rows.iter().filter_map(row).collect()
}

fn rows_of_literal(l: &ExprRef, rows: &[Row]) -> Vec<Row> {
    let matches = |r: &&Row| match &r[0] {
        Cover::Literal(m) => is_same_literal(l, m),
        Cover::Any => true,
        Cover::Ctor(..) => false,
    };
    rows.iter().filter(matches).map(|r| r[1..].to_vec()).collect()
}

/// The rows for the values that the first column does not name.
fn rows_of_others(rows: &[Row]) -> Vec<Row> {
    rows.iter().filter(|r| matches!(r[0], Cover::Any)).map(|r| r[1..].to_vec()).collect()
}

fn is_same_literal(a: &ExprRef, b: &ExprRef) -> bool {
    match (&a.kind, &b.kind) {
        (ExprKind::Lit(Literal::Float(a)), ExprKind::Lit(Literal::Float(b))) => f64::from_bits(*a) == f64::from_bits(*b),
        (ExprKind::Lit(a), ExprKind::Lit(b)) => a == b,
        _ => false,
    }
}

/// A pattern as a program writes it. `is_whole`: it is not a field of another.
fn text(c: &Cover, is_whole: bool) -> String {
    let Some(_level) = nest::enter() else { return "...".into() };
    match c {
        Cover::Any => "_".into(),
        Cover::Literal(l) => match &l.kind {
            ExprKind::Lit(Literal::Num(n)) => Q::exact(n).map_or("?".into(), |q| q.show()),
            ExprKind::Lit(Literal::Float(bits)) => float_text(f64::from_bits(*bits)),
            ExprKind::Lit(Literal::Text(s)) => quote(s),
            _ => "?".into(),
        },
        Cover::Ctor(c, fields) if fields.is_empty() => {
            if &*c.ctor().name == "Nil" && c.sum.path.is_none() { "[]" } else { c.short_name() }.into()
        }
        Cover::Ctor(c, fields) => {
            let mut parts = vec![c.short_name().to_string()];
            parts.extend(fields.iter().map(|f| text(f, false)));
            let all = parts.join(" ");
            if is_whole { all } else { format!("({all})") }
        }
    }
}
