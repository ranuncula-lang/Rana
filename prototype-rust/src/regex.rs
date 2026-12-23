//! Compiled regular expressions (the crate `regex`, as in `stdext/regex`). A pattern is compiled once and then has a
//! number, so the pattern of `#re( )` that the desugaring checks is ready when the program runs.

use regex::{Regex, RegexBuilder};
use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

/// The limit of the size of a compiled pattern. It counts the memory, which a system with 64 bits needs more of (less
/// than twice as much): with the limit for each, every pattern that the module for WebAssembly accepts is accepted.
const LIMIT: usize = 10 << 20;
const LIMIT_HERE: usize = if cfg!(target_pointer_width = "64") { 2 * LIMIT } else { LIMIT };

fn compile(pattern: &str) -> Result<Regex, String> {
    RegexBuilder::new(pattern).size_limit(LIMIT_HERE).build().map_err(|e| match e {
        regex::Error::CompiledTooBig(_) => regex::Error::CompiledTooBig(LIMIT).to_string(),
        e => e.to_string(),
    })
}

pub struct Pattern {
    pub any: Regex,
    /// The pattern for a whole text, made when it is first used. The error of a pattern that cannot be put in
    /// `\A(?:...)\z`, such as one that ends in a comment of `(?x)`.
    whole: std::cell::OnceCell<Result<Regex, String>>,
}

impl Pattern {
    pub fn matches_all_of(&self, text: &str) -> Result<bool, String> {
        let make = || compile(&format!(r"\A(?:{})\z", self.any.as_str()));
        self.whole.get_or_init(make).as_ref().map(|r| r.is_match(text)).map_err(String::clone)
    }

    /// The names of the groups that matched, sorted, and what they matched.
    pub fn named_groups<'t>(&self, text: &'t str) -> Option<Vec<(&str, &'t str)>> {
        let found = self.any.captures(text)?;
        let names = self.any.capture_names().flatten();
        let mut groups: Vec<_> = names.filter_map(|n| Some((n, found.name(n)?.as_str()))).collect();
        groups.sort();
        Some(groups)
    }
}

#[derive(Default)]
struct Patterns {
    all: Vec<Rc<Pattern>>,
    numbers: HashMap<String, u32>,
}

thread_local! {
    static PATTERNS: RefCell<Patterns> = RefCell::default();
}

/// The number of a pattern, or what is wrong with it.
pub fn number(pattern: &str) -> Result<u32, String> {
    PATTERNS.with_borrow_mut(|p| {
        if let Some(&n) = p.numbers.get(pattern) {
            return Ok(n);
        }
        let any = compile(pattern)?;
        let n = p.all.len() as u32;
        p.all.push(Rc::new(Pattern { any, whole: Default::default() }));
        p.numbers.insert(pattern.to_string(), n);
        Ok(n)
    })
}

/// The pattern with a number that `number` returned on this thread.
pub fn get(number: u32) -> Rc<Pattern> {
    PATTERNS.with_borrow(|p| p.all[number as usize].clone())
}
