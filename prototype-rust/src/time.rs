//! Dates and times (`eval/TimeFns.scala`): UNIX milliseconds and the fields of `Time.DateTime`, in the proleptic
//! Gregorian calendar without leap seconds. Days are counted with big integers, so any year works.

use crate::num::Q;
use crate::text::quote;
use num_bigint::BigInt;
use num_integer::Integer;
use num_traits::{Signed, ToPrimitive};

const MS_PER_MINUTE: i64 = 60_000;
const MS_PER_DAY: i64 = 86_400_000;
/// The Gregorian calendar repeats after 400 years.
const YEARS_PER_ERA: i64 = 400;
const DAYS_PER_ERA: i64 = 146_097;
/// From 0000-03-01 to 1970-01-01.
const DAYS_TO_1970: i64 = 719_468;

pub struct Fields {
    pub year: BigInt,
    pub month: i64,
    pub day: i64,
    pub hour: i64,
    pub minute: i64,
    pub second: i64,
    pub ms: i64,
}

fn small(n: &BigInt) -> i64 {
    n.to_i64().expect("a remainder is small")
}

fn days_in_month(year: &BigInt, month: i64) -> i64 {
    let divisible = |k: i64| year.is_multiple_of(&k.into());
    match month {
        2 if divisible(4) && (!divisible(100) || divisible(400)) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// Days from 1970-01-01 (`days_from_civil` of H. Hinnant); the month is in 1..=12, the day any number.
fn days_of(year: &BigInt, month: i64, day: &BigInt) -> BigInt {
    // years start in March, so that a leap day is the last one
    let year = if month <= 2 { year - 1 } else { year.clone() };
    let (era, year) = year.div_mod_floor(&YEARS_PER_ERA.into());
    let year = small(&year);
    let day_of_year = (153 * ((month + 9) % 12) + 2) / 5;
    let day_of_era = year * 365 + year / 4 - year / 100 + day_of_year;
    era * DAYS_PER_ERA + (day_of_era - DAYS_TO_1970 - 1) + day
}

/// The year, the month and the day of a day counted from 1970-01-01 (`civil_from_days`).
fn date_of(days: &BigInt) -> (BigInt, i64, i64) {
    let (era, day) = (days + DAYS_TO_1970).div_mod_floor(&DAYS_PER_ERA.into());
    let day = small(&day);
    let year = (day - day / 1460 + day / 36_524 - day / 146_096) / 365;
    let day_of_year = day - (365 * year + year / 4 - year / 100);
    let from_march = (5 * day_of_year + 2) / 153;
    let month = (from_march + 2) % 12 + 1;
    let year = era * YEARS_PER_ERA + year + i64::from(month <= 2);
    (year, month, day_of_year - (153 * from_march + 2) / 5 + 1)
}

/// The fields of a time seen at an offset in minutes. Fractions of both are cut toward negative infinity.
pub fn of_ms(offset: &Q, ms: &Q) -> Fields {
    let local = ms.floor() + offset.floor() * MS_PER_MINUTE;
    let (days, ms) = local.div_mod_floor(&MS_PER_DAY.into());
    let ms = small(&ms);
    let (year, month, day) = date_of(&days);
    Fields { year, month, day, hour: ms / 3_600_000, minute: ms / 60_000 % 60, second: ms / 1000 % 60, ms: ms % 1000 }
}

fn whole(name: &str, x: &Q) -> Result<BigInt, String> {
    if x.is_int() { Ok(x.n.clone()) } else { Err(format!("the {name} {} is not a whole number", x.show())) }
}

/// The fields from year to millisecond, or what is wrong with the first bad one.
pub fn fields(values: &[Q; 7]) -> Result<Fields, String> {
    let field = |name, i: usize, min: i64, max: i64| {
        let n = whole(name, &values[i])?.to_i64().filter(|n| (min..=max).contains(n));
        n.ok_or_else(|| format!("the {name} {} is out of range", values[i].show()))
    };
    let year = whole("year", &values[0])?;
    let month = field("month", 1, 1, 12)?;
    let last = days_in_month(&year, month);
    let day = whole("day", &values[2])?.to_i64().filter(|d| (1..=last).contains(d)).ok_or_else(|| {
        format!("the day {} is not in {}-{month:02}, which has {last} days", values[2].show(), year_text(&year))
    })?;
    let (hour, minute) = (field("hour", 3, 0, 23)?, field("minute", 4, 0, 59)?);
    let (second, ms) = (field("second", 5, 0, 59)?, field("ms", 6, 0, 999)?);
    Ok(Fields { year, month, day, hour, minute, second, ms })
}

pub fn to_ms(offset: &Q, f: &Fields) -> BigInt {
    let in_day = ((f.hour * 60 + f.minute) * 60 + f.second) * 1000 + f.ms;
    days_of(&f.year, f.month, &f.day.into()) * MS_PER_DAY + in_day - offset.floor() * MS_PER_MINUTE
}

/// From 1 for Monday to 7. A month or a day out of range counts on: month 13 is January of the next year.
pub fn weekday(year: &Q, month: &Q, day: &Q) -> i64 {
    let (years, month) = (month.floor() - 1i64).div_mod_floor(&12.into());
    let days = days_of(&(year.floor() + years), small(&month) + 1, &day.floor());
    // 1970-01-01 was a Thursday
    small(&(days + 3i64).mod_floor(&7.into())) + 1
}

// ---------------- ISO 8601 ----------------

fn year_text(year: &BigInt) -> String {
    match year.to_i64() {
        Some(y @ 0..=9999) => format!("{y:04}"),
        _ => format!("{}{:0>6}", if year.is_negative() { '-' } else { '+' }, year.abs().to_string()),
    }
}

pub fn write_iso(offset: &Q, ms: &Q) -> String {
    let f = of_ms(offset, ms);
    let (year, offset) = (year_text(&f.year), offset.floor());
    let zone = match offset.abs().div_rem(&60.into()) {
        _ if offset == 0.into() => "Z".to_string(),
        (hours, minutes) => {
            let sign = if offset.is_negative() { '-' } else { '+' };
            format!("{sign}{:0>2}:{:02}", hours.to_string(), small(&minutes))
        }
    };
    let (date, time) = (format!("{year}-{:02}-{:02}", f.month, f.day), (f.hour, f.minute, f.second, f.ms));
    format!("{date}T{:02}:{:02}:{:02}.{:03}{zone}", time.0, time.1, time.2, time.3)
}

/// The milliseconds of `YYYY-MM-DD`, or that with `Thh:mm:ss`, a fraction of 1 to 9 digits, and `Z` or `+hh:mm`.
pub fn parse_iso(s: &str) -> Result<BigInt, String> {
    let (values, offset) = read_iso(s).ok_or_else(|| {
        format!("{} is not a date (YYYY-MM-DD) or a date and time (YYYY-MM-DDThh:mm:ss) of ISO 8601", quote(s))
    })?;
    let offset = offset.map_err(|o| format!("the offset {o} is out of range"))?;
    Ok(to_ms(&offset.into(), &fields(&values.map(Q::from))?))
}

/// The fields and the offset, which may be out of range. `None`: the text has another form.
fn read_iso(s: &str) -> Option<([i64; 7], Result<i64, &str>)> {
    fn number(s: &mut &str, before: &str, digits: usize) -> Option<i64> {
        let (n, rest) = s.strip_prefix(before)?.split_at_checked(digits)?;
        *s = rest;
        if n.bytes().all(|c| c.is_ascii_digit()) { n.parse().ok() } else { None }
    }
    let mut rest = s;
    let date = [number(&mut rest, "", 4)?, number(&mut rest, "-", 2)?, number(&mut rest, "-", 2)?];
    if rest.is_empty() {
        return Some(([date[0], date[1], date[2], 0, 0, 0, 0], Ok(0)));
    }
    let time = [number(&mut rest, "T", 2)?, number(&mut rest, ":", 2)?, number(&mut rest, ":", 2)?];
    let mut ms = 0;
    if let Some(r) = rest.strip_prefix('.') {
        let end = r.find(|c: char| !c.is_ascii_digit()).unwrap_or(r.len());
        let (digits, r) = r.split_at(end);
        if !(1..=9).contains(&digits.len()) {
            return None;
        }
        ms = format!("{digits}00")[..3].parse().unwrap();
        rest = r;
    }
    let mut offset = Ok(0);
    let zone = rest;
    if let Some(r) = rest.strip_prefix('Z') {
        rest = r;
    } else if !rest.is_empty() {
        let sign = if rest.starts_with('-') { -1 } else { 1 };
        rest = rest.strip_prefix(['+', '-'])?;
        let (hours, minutes) = (number(&mut rest, "", 2)?, number(&mut rest, ":", 2)?);
        if hours > 23 || minutes > 59 {
            return Some(([0; 7], Err(&zone[..6])));
        }
        offset = Ok(sign * (hours * 60 + minutes));
    }
    rest.is_empty().then_some(([date[0], date[1], date[2], time[0], time[1], time[2], ms], offset))
}
