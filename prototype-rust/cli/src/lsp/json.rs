//! JSON values for the messages of `rana lsp`.

use rana_machine::json::{Problem, Reader};
use std::fmt::{Display, Formatter, Result as Written, Write};

/// Deeper values are an error, as the reader is recursive.
const MAX_DEPTH: usize = 1_000;

#[derive(Clone, PartialEq, Debug)]
pub enum Json {
    Null,
    Bool(bool),
    /// as it is written
    Num(String),
    Str(String),
    List(Vec<Json>),
    Object(Vec<(String, Json)>),
}

impl Json {
    pub fn parse(text: &str) -> Result<Json, String> {
        let mut reader = Reader::new(text);
        reader.is_lossy = true;
        let value = value(&mut reader, text, 0).and_then(|v| {
            reader.skip_spaces();
            if reader.at_end() { Ok(v) } else { reader.unexpected() }
        });
        value.map_err(|problem| match problem {
            Problem::Invalid(at, msg) => reader.message(at, &msg),
            Problem::TooBig => "the exponent of a number is too large".to_string(),
        })
    }

    /// The value of a key, or `Null`.
    pub fn get(&self, key: &str) -> &Json {
        match self {
            Json::Object(fields) => fields.iter().find(|(k, _)| k == key).map_or(&Json::Null, |(_, v)| v),
            _ => &Json::Null,
        }
    }

    /// `get` for one key after the other.
    pub fn at(&self, keys: &[&str]) -> &Json {
        keys.iter().fold(self, |value, key| value.get(key))
    }

    pub fn text(&self) -> Option<&str> {
        match self {
            Json::Str(s) => Some(s),
            _ => None,
        }
    }

    pub fn number(&self) -> Option<usize> {
        match self {
            Json::Num(n) => n.parse().ok(),
            _ => None,
        }
    }

    pub fn items(&self) -> &[Json] {
        match self {
            Json::List(items) => items,
            _ => &[],
        }
    }
}

impl From<&str> for Json {
    fn from(s: &str) -> Json {
        Json::Str(s.to_string())
    }
}

impl From<String> for Json {
    fn from(s: String) -> Json {
        Json::Str(s)
    }
}

impl From<usize> for Json {
    fn from(n: usize) -> Json {
        Json::Num(n.to_string())
    }
}

impl From<bool> for Json {
    fn from(b: bool) -> Json {
        Json::Bool(b)
    }
}

impl From<Vec<Json>> for Json {
    fn from(items: Vec<Json>) -> Json {
        Json::List(items)
    }
}

/// `{ "key": value, }`, where each value becomes `Json`.
macro_rules! object {
    ($($key:literal: $value:expr),* $(,)?) => {
        $crate::lsp::json::Json::Object(vec![$(($key.to_string(), $crate::lsp::json::Json::from($value))),*])
    };
}
pub(crate) use object;

fn value(r: &mut Reader, text: &str, depth: usize) -> Result<Json, Problem> {
    if depth > MAX_DEPTH {
        return Err(Problem::Invalid(r.at, "nested too deeply".to_string()));
    }
    r.skip_spaces();
    let start = r.at;
    match r.peek() {
        Some(b'{') => {
            r.at += 1;
            let mut fields = Vec::new();
            r.skip_spaces();
            if r.skip(b'}') {
                return Ok(Json::Object(fields));
            }
            loop {
                r.skip_spaces();
                if r.peek() != Some(b'"') {
                    return r.expected("a key");
                }
                let key = r.string()?;
                r.skip_spaces();
                if !r.skip(b':') {
                    return r.expected("':'");
                }
                fields.push((key, value(r, text, depth + 1)?));
                r.skip_spaces();
                match () {
                    () if r.skip(b',') => (),
                    () if r.skip(b'}') => return Ok(Json::Object(fields)),
                    () => return r.expected("',' or '}'"),
                }
            }
        }
        Some(b'[') => {
            r.at += 1;
            let mut items = Vec::new();
            r.skip_spaces();
            if r.skip(b']') {
                return Ok(Json::List(items));
            }
            loop {
                items.push(value(r, text, depth + 1)?);
                r.skip_spaces();
                match () {
                    () if r.skip(b',') => (),
                    () if r.skip(b']') => return Ok(Json::List(items)),
                    () => return r.expected("',' or ']'"),
                }
            }
        }
        Some(b'"') => r.string().map(Json::Str),
        Some(b't') => r.word("true").map(|()| Json::Bool(true)),
        Some(b'f') => r.word("false").map(|()| Json::Bool(false)),
        Some(b'n') => r.word("null").map(|()| Json::Null),
        Some(b'-' | b'0'..=b'9') => {
            r.number()?;
            Ok(Json::Num(text[start..r.at].to_string()))
        }
        _ => r.expected("a value"),
    }
}

impl Display for Json {
    fn fmt(&self, f: &mut Formatter) -> Written {
        match self {
            Json::Null => f.write_str("null"),
            Json::Bool(b) => write!(f, "{b}"),
            Json::Num(n) => f.write_str(n),
            Json::Str(s) => write_text(f, s),
            Json::List(items) => {
                f.write_char('[')?;
                for (i, item) in items.iter().enumerate() {
                    write!(f, "{}{item}", if i > 0 { "," } else { "" })?;
                }
                f.write_char(']')
            }
            Json::Object(fields) => {
                f.write_char('{')?;
                for (i, (key, value)) in fields.iter().enumerate() {
                    f.write_str(if i > 0 { "," } else { "" })?;
                    write_text(f, key)?;
                    write!(f, ":{value}")?;
                }
                f.write_char('}')
            }
        }
    }
}

fn write_text(f: &mut Formatter, s: &str) -> Written {
    f.write_char('"')?;
    for c in s.chars() {
        match c {
            '"' | '\\' => write!(f, "\\{c}")?,
            '\n' => f.write_str("\\n")?,
            '\r' => f.write_str("\\r")?,
            '\t' => f.write_str("\\t")?,
            c if c < ' ' => write!(f, "\\u{:04x}", c as u32)?,
            c => f.write_char(c)?,
        }
    }
    f.write_char('"')
}

#[cfg(test)]
mod tests {
    use super::Json;

    #[test]
    fn reads_and_writes_values() {
        let same = r#"{"a":[1,-2.5e3,true,false,null],"b":"\"\\\n\u0001é😀","c":{}}"#;
        assert_eq!(Json::parse(same).unwrap().to_string(), same);
        assert_eq!(Json::parse(r#" [ "\u00e9\ud83d\ude00" , "\ud800x" ] "#).unwrap().to_string(), r#"["é😀","�x"]"#);
        for wrong in ["", "[1", "{\"a\" 1}", "[1] 2", "\"\\uZZZZ\"", "nul", &"[".repeat(1_000_000)] {
            assert!(Json::parse(wrong).is_err());
        }
    }
}
