//! The functions of `Path` and `Io.glob` (`PathFns` of the Scala version). `/` separates the parts.

use std::collections::HashSet;

pub fn absolute(p: &str) -> bool {
    p.starts_with('/')
}

fn parts(p: &str) -> Vec<&str> {
    p.split('/').filter(|x| !x.is_empty() && *x != ".").collect()
}

pub fn join(a: &str, b: &str) -> String {
    if absolute(b) || a.is_empty() {
        b.to_string()
    } else if a.ends_with('/') {
        format!("{a}{b}")
    } else {
        format!("{a}/{b}")
    }
}

pub fn split(p: &str) -> Vec<String> {
    let root = if absolute(p) { Some("/") } else { None };
    root.into_iter().chain(parts(p)).map(String::from).collect()
}

fn build(abs: bool, ps: &[&str]) -> String {
    format!("{}{}", if abs { "/" } else { "" }, ps.join("/"))
}

pub fn parent(p: &str) -> Option<String> {
    match &parts(p)[..] {
        [] => None,
        [_] => absolute(p).then(|| "/".to_string()),
        [init @ .., _] => Some(build(absolute(p), init)),
    }
}

pub fn name(p: &str) -> Option<String> {
    parts(p).last().filter(|n| **n != "..").map(|n| n.to_string())
}

/// The name without its extension, and the extension.
fn cut(n: &str) -> (&str, Option<&str>) {
    match n.rfind('.') {
        Some(k) if k > 0 && k < n.len() - 1 => (&n[..k], Some(&n[k + 1..])),
        _ => (n, None),
    }
}

pub fn extension(p: &str) -> Option<String> {
    cut(&name(p)?).1.map(String::from)
}

pub fn stem(p: &str) -> Option<String> {
    Some(cut(&name(p)?).0.to_string())
}

pub fn with_name(n: &str, p: &str) -> String {
    match (name(p), parent(p)) {
        (None, _) => p.to_string(),
        (_, Some(q)) => join(&q, n),
        _ => n.to_string(),
    }
}

pub fn with_stem(s: &str, p: &str) -> String {
    match name(p) {
        None => p.to_string(),
        Some(n) => with_name(&cut(&n).1.map_or(s.to_string(), |e| format!("{s}.{e}")), p),
    }
}

pub fn with_extension(e: &str, p: &str) -> String {
    let e = e.strip_prefix('.').unwrap_or(e);
    match name(p) {
        None => p.to_string(),
        Some(n) if e.is_empty() => with_name(cut(&n).0, p),
        Some(n) => with_name(&format!("{}.{e}", cut(&n).0), p),
    }
}

fn normal_parts(p: &str) -> (bool, Vec<&str>) {
    let abs = absolute(p);
    let mut out: Vec<&str> = Vec::new();
    for x in parts(p) {
        if x != ".." {
            out.push(x);
        } else if out.last().is_some_and(|y| *y != "..") {
            out.pop();
        } else if !abs {
            out.push(x);
        }
    }
    (abs, out)
}

pub fn normalize(p: &str) -> String {
    match normal_parts(p) {
        (false, ps) if ps.is_empty() => ".".to_string(),
        (abs, ps) => build(abs, &ps),
    }
}

pub fn relative_to(base: &str, p: &str) -> Option<String> {
    let ((ab, bs), (ap, ps)) = (normal_parts(base), normal_parts(p));
    if ab != ap {
        return None;
    }
    let rest = ps.strip_prefix(&bs[..])?;
    Some(if rest.is_empty() { ".".to_string() } else { rest.join("/") })
}

/// Whether a name matches a pattern where `*` stands for any characters.
fn matches(pattern: &str, name: &str) -> bool {
    if name.starts_with('.') && !pattern.starts_with('.') {
        return false;
    }
    let pieces: Vec<&str> = pattern.split('*').collect();
    let (Some(mut rest), true) = (name.strip_prefix(pieces[0]), pieces.len() > 1) else { return pattern == name };
    for piece in &pieces[1..pieces.len() - 1] {
        let Some(i) = rest.find(piece) else { return false };
        rest = &rest[i + piece.len()..];
    }
    rest.ends_with(pieces[pieces.len() - 1])
}

pub fn exists(p: &str) -> bool {
    std::path::Path::new(p).exists()
}

pub fn is_dir(p: &str) -> bool {
    std::path::Path::new(p).is_dir()
}

/// The names in a folder that are valid UTF-8.
pub fn names(dir: &str) -> Option<Vec<String>> {
    let dir = std::fs::read_dir(if dir.is_empty() { "." } else { dir }).ok()?;
    Some(dir.flatten().filter_map(|e| e.file_name().into_string().ok()).collect())
}

/// `Err`: the folder of the fixed part cannot be read.
pub fn glob(pattern: &str) -> Result<Vec<String>, String> {
    let segments = parts(pattern);
    let fixed = segments.iter().take_while(|s| !s.contains('*')).count();
    let base = build(absolute(pattern), &segments[..fixed]);
    if fixed == segments.len() {
        return Ok(if !base.is_empty() && exists(&base) { vec![base] } else { Vec::new() });
    }
    if names(&base).is_none() {
        return Err(if base.is_empty() { ".".to_string() } else { base });
    }
    let folder = |p: &str| is_dir(p) && !std::path::Path::new(p).is_symlink();
    let mut found = HashSet::new();
    let mut seen = HashSet::new();
    let mut work = vec![(base, fixed)];
    while let Some((dir, at)) = work.pop() {
        if !seen.insert((dir.clone(), at)) {
            continue;
        }
        let Some(&s) = segments.get(at) else {
            if !dir.is_empty() {
                found.insert(dir);
            }
            continue;
        };
        let last = at + 1 == segments.len();
        if !s.contains('*') {
            let p = join(&dir, s);
            if if last { exists(&p) } else { is_dir(&p) } {
                work.push((p, at + 1));
            }
            continue;
        }
        if s == "**" {
            if !last {
                work.push((dir.clone(), at + 1));
            } else if !dir.is_empty() {
                found.insert(dir.clone());
            }
        }
        for n in names(&dir).unwrap_or_default() {
            let p = join(&dir, &n);
            if s == "**" {
                if n.starts_with('.') {
                } else if folder(&p) {
                    work.push((p, at));
                } else if last {
                    found.insert(p);
                }
            } else if matches(s, &n) && (last || is_dir(&p)) {
                work.push((p, at + 1));
            }
        }
    }
    let mut all: Vec<_> = found.into_iter().collect();
    all.sort();
    Ok(all)
}
