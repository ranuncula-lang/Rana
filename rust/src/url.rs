//! URLs (`eval/UrlFns.scala`): reading a URI reference of RFC 3986, writing one, and percent-encoding. The scheme and
//! the host become lower case, the path and the fragment stay encoded, the query is decoded. A character outside
//! ASCII is read as its UTF-8 bytes in %XX, except in the host, where it is an error.

use crate::text::quote;

/// The error of a text that is not a URL is what is wrong with it.
type Parsed<T> = Result<T, String>;

fn is_unreserved(c: char) -> bool {
    c.is_ascii_alphanumeric() || "-._~".contains(c)
}

fn is_sub_delimiter(c: char) -> bool {
    "!$&'()*+,;=".contains(c)
}

fn is_path_char(c: char) -> bool {
    is_unreserved(c) || is_sub_delimiter(c) || c == ':' || c == '@'
}

fn is_scheme_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || "+-.".contains(c)
}

fn is_scheme(s: &str) -> bool {
    s.starts_with(|c: char| c.is_ascii_alphabetic()) && s.chars().all(is_scheme_char)
}

/// The byte of `%XX` at the start of a text.
fn escaped_byte(s: &str) -> Option<u8> {
    let digits = s.strip_prefix('%')?.get(..2)?;
    if digits.starts_with('+') { None } else { u8::from_str_radix(digits, 16).ok() }
}

/// The first three characters, for messages.
fn start_of(s: &str) -> String {
    quote(&s.chars().take(3).collect::<String>())
}

fn describe(c: char) -> String {
    match c {
        '\0'..=' ' | '\x7f'..='\u{9f}' => format!("U+{:04X}", c as u32),
        _ => format!("'{c}'"),
    }
}

/// Checks that a part has only allowed characters and `%XX`.
fn check(s: &str, part: &str, allowed: impl Fn(char) -> bool) -> Parsed<()> {
    for (i, c) in s.char_indices() {
        if c == '%' && escaped_byte(&s[i..]).is_none() {
            return Err(format!("invalid percent-encoding {} in the {part}", start_of(&s[i..])));
        }
        if c != '%' && !allowed(c) {
            return Err(format!("the character {} cannot be in the {part}", describe(c)));
        }
    }
    Ok(())
}

// ---------------- percent-encoding ----------------

/// The bytes of a text with `%XX`. `plus`: a `+` is a space.
fn decoded_bytes(s: &str, plus: bool) -> Parsed<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len());
    let mut i = 0;
    while let Some(&b) = s.as_bytes().get(i) {
        i += 1;
        match b {
            b'%' => {
                let Some(byte) = escaped_byte(&s[i - 1..]) else {
                    return Err(format!("invalid percent-encoding {}", start_of(&s[i - 1..])));
                };
                out.push(byte);
                i += 2;
            }
            b'+' if plus => out.push(b' '),
            _ => out.push(b),
        }
    }
    Ok(out)
}

pub fn decode(s: &str) -> Parsed<String> {
    String::from_utf8(decoded_bytes(s, false)?).map_err(|_| format!("the decoded bytes of {} are not UTF-8", quote(s)))
}

/// A key or value of a query. Bytes that are not UTF-8 become U+FFFD.
fn decode_query(s: &str) -> Parsed<String> {
    Ok(String::from_utf8_lossy(&decoded_bytes(s, true)?).into_owned())
}

/// The characters outside ASCII and those that `keep` does not allow as `%XX`.
fn encode_with(s: &str, keep: impl Fn(char) -> bool) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c.is_ascii() && keep(c) {
            out.push(c);
        } else {
            c.encode_utf8(&mut [0; 4]).bytes().for_each(|b| out.push_str(&format!("%{b:02X}")));
        }
    }
    out
}

pub fn encode(s: &str) -> String {
    encode_with(s, is_unreserved)
}

/// The parts of a path between `/` without the empty ones, decoded where that is possible.
pub fn segments(path: &str) -> Vec<String> {
    path.split('/').filter(|s| !s.is_empty()).map(|s| decode(s).unwrap_or_else(|_| s.to_string())).collect()
}

// ---------------- IP literals ----------------

fn is_ipv4(s: &str) -> bool {
    let is_byte = |p: &str| {
        (1..=3).contains(&p.len())
            && p.bytes().all(|c| c.is_ascii_digit())
            && (p.len() == 1 || !p.starts_with('0'))
            && p.parse::<u32>().unwrap() <= 255
    };
    s.split('.').count() == 4 && s.split('.').all(is_byte)
}

/// 16 bits of an IPv6 address.
fn is_group(s: &str) -> bool {
    (1..=4).contains(&s.len()) && s.bytes().all(|c| c.is_ascii_hexdigit())
}

fn is_ipv6(s: &str) -> bool {
    // the number of groups; the last two may be an IPv4 address
    let groups = |part: &str| {
        if part.is_empty() {
            return Some(0);
        }
        let all: Vec<&str> = part.split(':').collect();
        let (last, first) = all.split_last()?;
        match first.iter().all(|g| is_group(g)) {
            true if is_group(last) => Some(all.len()),
            true if is_ipv4(last) => Some(first.len() + 2),
            _ => None,
        }
    };
    match s.split_once("::") {
        None => groups(s) == Some(8),
        Some((a, b)) => {
            let ends_in_group = a.is_empty() || a.split(':').all(is_group);
            ends_in_group && !b.contains("::") && groups(a).zip(groups(b)).is_some_and(|(x, y)| x + y <= 7)
        }
    }
}

/// `v`, hexadecimal digits, `.` and at least one character.
fn is_future_ip(s: &str) -> bool {
    let parts = s.strip_prefix(['v', 'V']).and_then(|r| r.split_once('.'));
    parts.is_some_and(|(version, address)| {
        !version.is_empty()
            && version.bytes().all(|c| c.is_ascii_hexdigit())
            && !address.is_empty()
            && address.chars().all(|c| is_unreserved(c) || is_sub_delimiter(c) || c == ':')
    })
}

fn is_ip_literal(s: &str) -> bool {
    is_ipv6(s) || is_future_ip(s)
}

// ---------------- reading ----------------

pub struct Url {
    pub scheme: String,
    pub host: String,
    /// The digits.
    pub port: Option<String>,
    pub path: String,
    pub query: Vec<(String, String)>,
    pub fragment: Option<String>,
}

pub fn parse(s: &str) -> Parsed<Url> {
    // a scheme ends at the first ':', if there is no '/', '?' or '#' before it
    let (scheme, rest) = match s.find([':', '/', '?', '#']) {
        Some(0) if s.starts_with(':') => return Err("a URL cannot start with ':'".into()),
        Some(i) if s[i..].starts_with(':') => {
            if !is_scheme(&s[..i]) {
                return Err(format!("invalid scheme {}", quote(&s[..i])));
            }
            (s[..i].to_lowercase(), &s[i + 1..])
        }
        _ => (String::new(), s),
    };
    check_ascii_authority(rest)?;
    let rest = encode_with(rest, |_| true);
    let (rest, fragment) = match rest.split_once('#') {
        Some((r, f)) => (r, Some(f)),
        None => (rest.as_str(), None),
    };
    let (rest, query) = match rest.split_once('?') {
        Some((r, q)) => (r, Some(q)),
        None => (rest, None),
    };
    let (host, port, path) = match rest.strip_prefix("//") {
        Some(r) => {
            let (authority, path) = r.split_at(r.find('/').unwrap_or(r.len()));
            let (host, port) = host_and_port(authority)?;
            (host, port, path)
        }
        None => (String::new(), None, rest),
    };
    check(path, "path", |c| is_path_char(c) || c == '/')?;
    let is_query_char = |c| is_path_char(c) || c == '/' || c == '?';
    check(query.unwrap_or(""), "query", is_query_char)?;
    check(fragment.unwrap_or(""), "fragment", is_query_char)?;
    let pair = |kv: &str| {
        let (k, v) = kv.split_once('=').unwrap_or((kv, ""));
        Ok((decode_query(k)?, decode_query(v)?))
    };
    let query = query.unwrap_or("").split('&').filter(|kv| !kv.is_empty()).map(pair).collect::<Parsed<_>>()?;
    Ok(Url { scheme, host, port, path: path.to_string(), query, fragment: fragment.map(String::from) })
}

/// A character outside ASCII in the host is an error, since names are not converted to punycode.
fn check_ascii_authority(rest: &str) -> Parsed<()> {
    let Some(r) = rest.strip_prefix("//") else { return Ok(()) };
    let authority = &r[..r.find(['/', '?', '#']).unwrap_or(r.len())];
    if authority.is_ascii() {
        return Ok(());
    }
    let (host, port) = match authority.rfind(':') {
        Some(i) if authority.rfind(']').is_none_or(|end| i > end) => (&authority[..i], &authority[i + 1..]),
        _ => (authority, ""),
    };
    if !host.is_ascii() {
        return Err(format!("the host {} has characters outside ASCII: write it in punycode (xn--...)", quote(host)));
    }
    Err(format!("the port {} is not a number", quote(port)))
}

fn host_and_port(authority: &str) -> Parsed<(String, Option<String>)> {
    if authority.contains('@') {
        return Err("user information (user@host) is not supported".into());
    }
    let (host, port) = if let Some(r) = authority.strip_prefix('[') {
        let Some((literal, after)) = r.split_once(']') else {
            return Err(format!("the IP literal {} is not closed with ']'", quote(authority)));
        };
        let host = &authority[..literal.len() + 2];
        if !is_ip_literal(literal) {
            return Err(format!("invalid IP literal {}", quote(host)));
        }
        match after.chars().next() {
            Some(c) if c != ':' => return Err(format!("the character {} cannot follow an IP literal", describe(c))),
            c => (host, c.map(|_| &after[1..])),
        }
    } else {
        let (host, port) = authority.rsplit_once(':').map_or((authority, None), |(h, p)| (h, Some(p)));
        check(host, "host", |c| is_unreserved(c) || is_sub_delimiter(c))?;
        (host, port)
    };
    let port = port.unwrap_or("");
    if !port.bytes().all(|c| c.is_ascii_digit()) {
        return Err(format!("the port {} is not a number", quote(port)));
    }
    Ok((lower_host(host), Some(port.to_string()).filter(|p| !p.is_empty())))
}

/// The host in lower case, but the digits of `%XX` in upper case.
fn lower_host(host: &str) -> String {
    let mut out = host.to_ascii_lowercase();
    for (i, _) in host.match_indices('%') {
        if let Some(escape) = out.get_mut(i..i + 3) {
            escape.make_ascii_uppercase();
        }
    }
    out
}

// ---------------- writing ----------------

impl Url {
    /// The URL as text. What cannot be in a part is percent-encoded, so that `parse` reads the same meaning.
    pub fn write(&self) -> String {
        let mut out = String::new();
        if !self.scheme.is_empty() {
            out += &if is_scheme(&self.scheme) { self.scheme.clone() } else { encode_with(&self.scheme, is_scheme_char) };
            out += ":";
        }
        let path = encode_with(&self.path, |c| is_path_char(c) || c == '/' || c == '%');
        if !self.host.is_empty() || self.port.is_some() {
            out += "//";
            out += &encode_host(&self.host);
            if let Some(p) = &self.port {
                out += &format!(":{p}");
            }
            if !path.is_empty() && !path.starts_with('/') {
                out += "/";
            }
        } else if path.starts_with("//") {
            // an empty authority, so that the path is not read as one
            out += "//";
        } else if self.scheme.is_empty() && path.split('/').next().is_some_and(|s| s.contains(':')) {
            out += "./";
        }
        out += &path;
        let query: Vec<_> = self.query.iter().map(|(k, v)| format!("{}={}", encode(k), encode(v))).collect();
        if !query.is_empty() {
            out += &format!("?{}", query.join("&"));
        }
        if let Some(f) = &self.fragment {
            out += "#";
            out += &encode_with(f, |c| is_path_char(c) || "/?%".contains(c));
        }
        out
    }
}

/// An IP literal as it is; in a name, what cannot be there is percent-encoded and valid `%XX` stay.
fn encode_host(host: &str) -> String {
    if host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).is_some_and(is_ip_literal) {
        return host.to_string();
    }
    let part = |(i, c): (usize, char)| {
        if escaped_byte(&host[i..]).is_some() || is_unreserved(c) || is_sub_delimiter(c) {
            c.to_string()
        } else {
            encode_with(c.encode_utf8(&mut [0; 4]), |_| false)
        }
    };
    host.char_indices().map(part).collect()
}
