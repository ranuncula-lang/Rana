//! Places in texts as `rana lsp` sends and gets them, and the URIs of files.

use rana_machine::message::Json;
use rana_machine::object;
use rana_machine::path;
use rana_machine::source::Source;
use rana_machine::syntax::lexer::ends_word;

/// What the columns of a client count.
#[derive(Clone, Copy, PartialEq)]
pub enum Encoding {
    Utf8,
    Utf16,
}

impl Encoding {
    fn width(self, c: char) -> usize {
        match self {
            Encoding::Utf8 => c.len_utf8(),
            Encoding::Utf16 => c.len_utf16(),
        }
    }

    /// The place of an offset, which counts code points.
    pub fn position(self, text: &Source, offset: usize) -> Json {
        let offset = offset.min(text.len());
        let (line, start) = text.line_of(offset);
        let column: usize = text.chars()[start..offset].iter().map(|c| self.width(*c)).sum();
        object! { "line": line - 1, "character": column }
    }

    pub fn range(self, text: &Source, start: usize, end: usize) -> Json {
        object! { "start": self.position(text, start), "end": self.position(text, end) }
    }

    /// The range from an offset to the end of the word there, or of one character.
    pub fn word_range(self, text: &Source, offset: usize) -> Json {
        let end = word_at(text, offset).map(|(_, end)| end).filter(|end| *end > offset);
        self.range(text, offset, end.unwrap_or(offset + 1))
    }

    /// The offset of a place. A place after the end of a line is the end of the line.
    pub fn offset(self, text: &Source, position: &Json) -> usize {
        let number = |key| position.get(key).number().unwrap_or(0);
        let (line, column) = (number("line"), number("character"));
        let mut lines = text.chars().split_inclusive(|c| *c == '\n');
        let start: usize = lines.by_ref().take(line).map(<[char]>::len).sum();
        let mut passed = 0;
        let is_before = |c: &&char| {
            let is_before = **c != '\n' && passed < column;
            passed += self.width(**c);
            is_before
        };
        start + lines.next().unwrap_or_default().iter().take_while(is_before).count()
    }
}

/// The start and the end of the word that an offset is in, or next to.
pub fn word_at(text: &Source, offset: usize) -> Option<(usize, usize)> {
    let start = word_start(text, offset);
    let chars = text.chars();
    let end = start + chars[start..].iter().take_while(|c| !ends_word(**c)).count();
    (start < end).then_some((start, end))
}

/// The start of the word that ends at an offset, or goes on there.
pub fn word_start(text: &Source, offset: usize) -> usize {
    let before = &text.chars()[..offset.min(text.len())];
    before.len() - before.iter().rev().take_while(|c| !ends_word(**c)).count()
}

/// The normal absolute path of a `file:` URI.
pub fn path_of(uri: &str) -> String {
    let escaped = uri.strip_prefix("file://").unwrap_or(uri).as_bytes();
    let mut bytes = Vec::new();
    let mut i = 0;
    while i < escaped.len() {
        let digits = escaped.get(i + 1..i + 3).filter(|_| escaped[i] == b'%').and_then(|d| std::str::from_utf8(d).ok());
        match digits.and_then(|d| u8::from_str_radix(d, 16).ok()) {
            Some(byte) => {
                bytes.push(byte);
                i += 3;
            }
            None => {
                bytes.push(escaped[i]);
                i += 1;
            }
        }
    }
    absolute(&String::from_utf8_lossy(&bytes))
}

pub fn absolute(file: &str) -> String {
    let folder = std::env::current_dir().ok().and_then(|p| p.into_os_string().into_string().ok());
    path::normalize(&path::join(&folder.unwrap_or_default(), file))
}

pub fn uri_of(path: &str) -> String {
    let escape = |b: u8| match b {
        b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' | b'~' => char::from(b).to_string(),
        _ => format!("%{b:02X}"),
    };
    format!("file://{}", path.bytes().map(escape).collect::<String>())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn places_count_code_units() {
        let text = Source::new("a", "x\n😀é b\n");
        for (encoding, column) in [(Encoding::Utf8, 7), (Encoding::Utf16, 4)] {
            let place = object! { "line": 1, "character": column };
            assert_eq!(encoding.position(&text, 5), place);
            assert_eq!(encoding.offset(&text, &place), 5);
            assert_eq!(encoding.offset(&text, &object! { "line": 1, "character": 99 }), 6);
            assert_eq!(encoding.offset(&text, &object! { "line": 9, "character": 0 }), 7);
        }
        assert_eq!(word_at(&text, 3), Some((2, 4)));
        assert_eq!(word_at(&text, 1), Some((0, 1)));
        assert_eq!(word_at(&text, 7), None);
    }

    #[test]
    fn uris_name_files() {
        assert_eq!(path_of("file:///a%20b/./c/../%E3%81%82.rana"), "/a b/あ.rana");
        assert_eq!(uri_of("/a b/あ.rana"), "file:///a%20b/%E3%81%82.rana");
        assert_eq!(path_of("file:///100%"), "/100%");
    }
}
