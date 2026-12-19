//! Standard extension of Ranuncula: regular expressions (reference "Regular expressions", "Standard extensions").
//! A wasm32 module without imports, exchanging values in the form of reference "Passing format".
//!
//! Functions (types written on the Ranuncula side; Regex is passed as the Text of an already validated pattern):
//!   compile  : -> Text (Result Unit Text)              ok unit if valid, err description otherwise
//!   matches  : -> Text Text Bool                       whether the whole text matches
//!   find     : -> Text Text (Maybe Text)
//!   find_all : -> Text Text (List Text)
//!   groups   : -> Text Text (Maybe (List (Maybe Text)))
//!   named_groups : -> Text Text (Maybe (List (Pair Text Text)))  in name order; groups that did not match are left out
//!   replace  : -> Text Text Text Text                  pattern, replacement, target
//!   split    : -> Text Text (List Text)
//!
//! Rana-Scala adds functions that compile a pattern once and then match by its number (answer to P3: a standard
//! extension may keep state as long as results do not change). Rana calls them on one kept instance:
//!   new_pattern : -> Text (Result Num Text)    the number of the compiled pattern, or a description if invalid
//!   <f>_id      : the functions above with the pattern replaced by its number, written as a raw u32
//! and `dealloc`, so that the kept instance frees the argument and result areas.

use regex::Regex;
use std::cell::RefCell;

/// version of the passing format (reference "Extensions" D55). Rana does not load modules where this is not 2 (version 2 since 0.23)
#[no_mangle]
pub extern "C" fn ranuncula_abi_version() -> i32 {
    2
}

#[no_mangle]
pub extern "C" fn alloc(n: i32) -> i32 {
    let mut v: Vec<u8> = Vec::with_capacity(n.max(1) as usize);
    let p = v.as_mut_ptr();
    std::mem::forget(v);
    p as i32
}

#[no_mangle]
pub extern "C" fn dealloc(p: i32, n: i32) {
    // areas from alloc (capacity n, at least 1) and from ret (a boxed slice of exactly n bytes; never empty)
    unsafe { drop(Vec::from_raw_parts(p as usize as *mut u8, 0, n.max(1) as usize)) }
}

static mut RET: [u32; 2] = [0, 0];

/// place the result bytes and return the offset of an 8-byte area holding their offset and length
fn ret(v: Vec<u8>) -> i32 {
    let b = v.into_boxed_slice();
    let len = b.len() as u32;
    let p = Box::into_raw(b) as *mut u8 as u32;
    unsafe {
        RET = [p, len];
        std::ptr::addr_of!(RET) as i32
    }
}

struct Reader<'a> {
    b: &'a [u8],
    i: usize,
}

impl<'a> Reader<'a> {
    fn u32(&mut self) -> u32 {
        let v = u32::from_le_bytes(self.b[self.i..self.i + 4].try_into().unwrap());
        self.i += 4;
        v
    }
    fn text(&mut self) -> String {
        let n = self.u32() as usize;
        let s = String::from_utf8_lossy(&self.b[self.i..self.i + n]).into_owned();
        self.i += n;
        s
    }
}

fn args<'a>(p: i32, n: i32) -> Reader<'a> {
    let b = unsafe { std::slice::from_raw_parts(p as usize as *const u8, n as usize) };
    Reader { b, i: 0 }
}

fn w_u32(o: &mut Vec<u8>, v: u32) {
    o.extend_from_slice(&v.to_le_bytes());
}
fn w_text(o: &mut Vec<u8>, s: &str) {
    w_u32(o, s.len() as u32);
    o.extend_from_slice(s.as_bytes());
}
/// List Text: cons (1) repeated, ending with nil (0)
fn w_list(o: &mut Vec<u8>, items: &[&str]) {
    for s in items {
        w_u32(o, 1);
        w_text(o, s);
    }
    w_u32(o, 0);
}

/// build an already validated pattern (one that went through #re or regex.compile)
fn re(p: &str) -> Regex {
    Regex::new(p).expect("validated pattern")
}

#[no_mangle]
pub extern "C" fn compile(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let pat = a.text();
    let mut o = Vec::new();
    match Regex::new(&pat) {
        Ok(_) => {
            w_u32(&mut o, 0); // ok
            w_u32(&mut o, 0); // unit
        }
        Err(e) => {
            w_u32(&mut o, 1);
            w_text(&mut o, &e.to_string());
        }
    }
    ret(o)
}

#[no_mangle]
pub extern "C" fn matches(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let pat = a.text();
    let s = a.text();
    let r = re(&format!(r"\A(?:{pat})\z"));
    let mut o = Vec::new();
    w_u32(&mut o, if r.is_match(&s) { 0 } else { 1 }); // Bool: true is 0, false is 1
    ret(o)
}

#[no_mangle]
pub extern "C" fn find(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let r = re(&a.text());
    let s = a.text();
    let mut o = Vec::new();
    match r.find(&s) {
        Some(m) => {
            w_u32(&mut o, 1);
            w_text(&mut o, m.as_str());
        }
        None => w_u32(&mut o, 0),
    }
    ret(o)
}

#[no_mangle]
pub extern "C" fn find_all(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let r = re(&a.text());
    let s = a.text();
    let items: Vec<&str> = r.find_iter(&s).map(|m| m.as_str()).collect();
    let mut o = Vec::new();
    w_list(&mut o, &items);
    ret(o)
}

#[no_mangle]
pub extern "C" fn groups(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let r = re(&a.text());
    let s = a.text();
    let mut o = Vec::new();
    match r.captures(&s) {
        None => w_u32(&mut o, 0),
        Some(c) => {
            w_u32(&mut o, 1);
            for g in c.iter() {
                w_u32(&mut o, 1); // cons
                match g {
                    Some(m) => {
                        w_u32(&mut o, 1);
                        w_text(&mut o, m.as_str());
                    }
                    None => w_u32(&mut o, 0),
                }
            }
            w_u32(&mut o, 0); // nil
        }
    }
    ret(o)
}

#[no_mangle]
pub extern "C" fn named_groups(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let r = re(&a.text());
    let s = a.text();
    let mut o = Vec::new();
    match r.captures(&s) {
        None => w_u32(&mut o, 0),
        Some(c) => {
            w_u32(&mut o, 1);
            let mut items: Vec<(&str, &str)> = r
                .capture_names()
                .flatten()
                .filter_map(|name| c.name(name).map(|m| (name, m.as_str())))
                .collect();
            items.sort();
            for (name, v) in items {
                w_u32(&mut o, 1); // cons
                w_u32(&mut o, 0); // pair
                w_text(&mut o, name);
                w_text(&mut o, v);
            }
            w_u32(&mut o, 0); // nil
        }
    }
    ret(o)
}

#[no_mangle]
pub extern "C" fn replace(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let r = re(&a.text());
    let rep = a.text();
    let s = a.text();
    let mut o = Vec::new();
    w_text(&mut o, &r.replace_all(&s, rep.as_str()));
    ret(o)
}

#[no_mangle]
pub extern "C" fn split(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let r = re(&a.text());
    let s = a.text();
    let items: Vec<&str> = r.split(&s).collect();
    let mut o = Vec::new();
    w_list(&mut o, &items);
    ret(o)
}

// ---- compiled patterns, by number ----

struct Pat {
    re: Regex,
    /// the pattern anchored at both ends, for matches (built on first use)
    whole: Option<Regex>,
}

thread_local! {
    static PATS: RefCell<Vec<Pat>> = RefCell::new(Vec::new());
}

#[no_mangle]
pub extern "C" fn new_pattern(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let pat = a.text();
    let mut o = Vec::new();
    match Regex::new(&pat) {
        Ok(re) => {
            let id = PATS.with(|ps| {
                let mut ps = ps.borrow_mut();
                ps.push(Pat { re, whole: None });
                ps.len() - 1
            });
            w_u32(&mut o, 0); // ok
            o.push(0); // Num: sign
            let b = (id as u32).to_le_bytes();
            let k = b.iter().rposition(|&x| x != 0).map_or(0, |i| i + 1);
            w_u32(&mut o, k as u32);
            o.extend_from_slice(&b[..k]);
            w_u32(&mut o, 1); // denominator 1
            o.push(1);
        }
        Err(e) => {
            w_u32(&mut o, 1);
            w_text(&mut o, &e.to_string());
        }
    }
    ret(o)
}

fn with_pat<T>(a: &mut Reader, f: impl FnOnce(&mut Pat, &mut Reader) -> T) -> T {
    let id = a.u32() as usize;
    PATS.with(|ps| f(&mut ps.borrow_mut()[id], a))
}

#[no_mangle]
pub extern "C" fn matches_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let m = with_pat(&mut a, |pt, a| {
        let s = a.text();
        if pt.whole.is_none() {
            pt.whole = Some(re(&format!(r"\A(?:{})\z", pt.re.as_str())));
        }
        pt.whole.as_ref().unwrap().is_match(&s)
    });
    let mut o = Vec::new();
    w_u32(&mut o, if m { 0 } else { 1 });
    ret(o)
}

#[no_mangle]
pub extern "C" fn find_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let mut o = Vec::new();
    with_pat(&mut a, |pt, a| {
        let s = a.text();
        match pt.re.find(&s) {
            Some(m) => {
                w_u32(&mut o, 1);
                w_text(&mut o, m.as_str());
            }
            None => w_u32(&mut o, 0),
        }
    });
    ret(o)
}

#[no_mangle]
pub extern "C" fn find_all_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let mut o = Vec::new();
    with_pat(&mut a, |pt, a| {
        let s = a.text();
        let items: Vec<&str> = pt.re.find_iter(&s).map(|m| m.as_str()).collect();
        w_list(&mut o, &items);
    });
    ret(o)
}

#[no_mangle]
pub extern "C" fn groups_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let mut o = Vec::new();
    with_pat(&mut a, |pt, a| {
        let s = a.text();
        match pt.re.captures(&s) {
            None => w_u32(&mut o, 0),
            Some(c) => {
                w_u32(&mut o, 1);
                for g in c.iter() {
                    w_u32(&mut o, 1);
                    match g {
                        Some(m) => {
                            w_u32(&mut o, 1);
                            w_text(&mut o, m.as_str());
                        }
                        None => w_u32(&mut o, 0),
                    }
                }
                w_u32(&mut o, 0);
            }
        }
    });
    ret(o)
}

#[no_mangle]
pub extern "C" fn named_groups_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let mut o = Vec::new();
    with_pat(&mut a, |pt, a| {
        let s = a.text();
        let r = &pt.re;
        match r.captures(&s) {
            None => w_u32(&mut o, 0),
            Some(c) => {
                w_u32(&mut o, 1);
                let mut items: Vec<(&str, &str)> = r
                    .capture_names()
                    .flatten()
                    .filter_map(|name| c.name(name).map(|m| (name, m.as_str())))
                    .collect();
                items.sort();
                for (name, v) in items {
                    w_u32(&mut o, 1);
                    w_u32(&mut o, 0);
                    w_text(&mut o, name);
                    w_text(&mut o, v);
                }
                w_u32(&mut o, 0);
            }
        }
    });
    ret(o)
}

#[no_mangle]
pub extern "C" fn replace_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let mut o = Vec::new();
    with_pat(&mut a, |pt, a| {
        let rep = a.text();
        let s = a.text();
        w_text(&mut o, &pt.re.replace_all(&s, rep.as_str()));
    });
    ret(o)
}

#[no_mangle]
pub extern "C" fn split_id(p: i32, n: i32) -> i32 {
    let mut a = args(p, n);
    let mut o = Vec::new();
    with_pat(&mut a, |pt, a| {
        let s = a.text();
        let items: Vec<&str> = pt.re.split(&s).collect();
        w_list(&mut o, &items);
    });
    ret(o)
}
