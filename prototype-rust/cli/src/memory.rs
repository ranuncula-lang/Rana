//! The limit of the memory: `--max-memory`, `RANA_MAX_MEMORY`, or half of the memory of the computer.

use crate::output::eprintln;
use crate::{refuse, Stop};
use rana_machine::diag::safe;

const NO_LIMIT: usize = usize::MAX;
const LEAST: u64 = 1024;

/// A size such as `512M`; `None` if it is not one.
fn parse(s: &str) -> Option<usize> {
    if s == "none" {
        return Some(NO_LIMIT);
    }
    let (digits, unit) = match s.char_indices().last()? {
        (i, 'K') => (&s[..i], 1 << 10),
        (i, 'M') => (&s[..i], 1 << 20),
        (i, 'G') => (&s[..i], 1 << 30),
        _ => (s, 1u64),
    };
    if digits.is_empty() || !digits.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let size = digits.parse::<u64>().ok()?.checked_mul(unit)?;
    // the OCaml version, whose integers have 63 bits, had this limit
    (LEAST..1 << 62).contains(&size).then_some(size as usize)
}

fn message(what: &str, value: &str) -> String {
    format!("invalid value for {what}: {} (write a whole number of at least 1K with the unit K, M or G, such as 512M, or `none` for no limit)", safe(value, true))
}

pub fn from_option(value: &str) -> Result<usize, Stop> {
    parse(value).ok_or_else(|| refuse("E0802", &message("--max-memory", value), None))
}

pub fn default() -> Result<usize, Stop> {
    match std::env::var_os("RANA_MAX_MEMORY").map(|v| v.to_string_lossy().into_owned()) {
        None => Ok(half_of_all().unwrap_or(4 << 30)),
        Some(value) => parse(&value).ok_or_else(|| {
            eprintln(&format!("syntax error [E0802]: {}", message("RANA_MAX_MEMORY", &value)));
            Stop(2)
        }),
    }
}

/// Half of the memory of the computer, where Linux tells it.
fn half_of_all() -> Option<usize> {
    let info = std::fs::read_to_string("/proc/meminfo").ok()?;
    let kilobytes = info.lines().find_map(|l| l.strip_prefix("MemTotal:"))?.split_whitespace().next()?;
    Some(kilobytes.parse::<usize>().ok()? * 1024 / 2)
}
