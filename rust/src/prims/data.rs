//! The functions of `Url` and `Time`, and the offset of the time zone.

use crate::heap::Id;
use crate::machine::{Error, Machine, Step, Val};
use crate::num::Q;
use crate::time;
use crate::url::{self, Url};

impl Machine {
    /// The fields of a value built by a constructor.
    fn fields_of(&self, id: Id) -> Vec<Id> {
        (0..self.heap.len(id)).map(|i| self.child(id, i)).collect()
    }

    fn nums_of(&self, id: Id) -> Result<Vec<Q>, Box<Error>> {
        self.fields_of(id).into_iter().map(|f| self.num(f)).collect()
    }

    fn maybe_text(&mut self, s: Option<&str>) -> Result<Id, Box<Error>> {
        let Some(s) = s else { return Ok(self.consts.none) };
        let t = self.new_text(s)?;
        self.con(self.known.some, &[t])
    }

    /// `Ok` with a number, or `Err (InvalidTime "...")`.
    fn give_time(&mut self, ms: Result<num_bigint::BigInt, String>) -> Step {
        match ms {
            Ok(ms) => {
                let n = self.int_object(&ms)?;
                self.give_ok(n)
            }
            Err(e) => self.give_error_text("InvalidTime", &e),
        }
    }
}

pub fn url_parse(m: &mut Machine) -> Step {
    let u = match url::parse(&m.s(0)?) {
        Ok(u) => u,
        Err(e) => return m.give_error_text("InvalidUrl", &e),
    };
    let (scheme, host) = (m.new_text(&u.scheme)?, m.new_text(&u.host)?);
    let port = match u.port {
        Some(digits) => {
            let n = m.int_object(&digits.parse().expect("digits"))?;
            m.con(m.known.some, &[n])?
        }
        None => m.consts.none,
    };
    let path = m.new_text(&u.path)?;
    let mut pairs = Vec::new();
    for (k, v) in &u.query {
        let (k, v) = (m.new_text(k)?, m.new_text(v)?);
        pairs.push(m.con(m.known.pair, &[k, v])?);
    }
    let query = m.list(&pairs)?;
    let fragment = m.maybe_text(u.fragment.as_deref())?;
    let u = m.named("Url.Url", &[scheme, host, port, path, query, fragment])?;
    m.give_ok(u)
}

/// The argument is evaluated in full.
pub fn url_write(m: &mut Machine) -> Step {
    let fields = m.fields_of(m.child(m.args, 0));
    let inside = |maybe: Id| m.fields_of(maybe).first().copied();
    let pair = |p: Id| (m.str_of(m.child(p, 0)), m.str_of(m.child(p, 1)));
    let u = Url {
        scheme: m.str_of(fields[0]),
        host: m.str_of(fields[1]),
        port: inside(fields[2]).map(|n| Ok::<_, Box<Error>>(m.num(n)?.show())).transpose()?,
        path: m.str_of(fields[3]),
        query: m.items(fields[4])?.into_iter().map(pair).collect(),
        fragment: inside(fields[5]).map(|t| m.str_of(t)),
    };
    m.give_text(&u.write())
}

pub fn url_decode(m: &mut Machine) -> Step {
    match url::decode(&m.short(0)?) {
        Ok(s) => {
            let t = m.new_text(&s)?;
            m.give_ok(t)
        }
        Err(e) => m.give_error_text("InvalidUrl", &e),
    }
}

pub fn time_of_ms(m: &mut Machine) -> Step {
    let f = time::of_ms(&m.q(0)?, &m.q(1)?);
    let mut fields = vec![m.int_object(&f.year)?];
    for n in [f.month, f.day, f.hour, f.minute, f.second, f.ms] {
        fields.push(m.new_int(n)?);
    }
    let d = m.named("Time.DateTime", &fields)?;
    m.give_object(d)
}

pub fn time_to_ms(m: &mut Machine) -> Step {
    let values = m.nums_of(m.child(m.args, 1))?.try_into().expect("the fields of Time.DateTime");
    let ms = time::fields(&values);
    let offset = m.q(0)?;
    m.give_time(ms.map(|f| time::to_ms(&offset, &f)))
}

pub fn weekday(m: &mut Machine) -> Step {
    let values = m.nums_of(m.child(m.args, 0))?;
    m.give(Val::Int(time::weekday(&values[0], &values[1], &values[2])));
    Ok(())
}

pub fn time_parse_iso(m: &mut Machine) -> Step {
    let ms = time::parse_iso(&m.s(0)?);
    m.give_time(ms)
}
