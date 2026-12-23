//! The texts that programs are read from. Offsets count code points; lines and columns start at 1.

use crate::check::types::Name;
use crate::diag::Pos;
use std::cell::OnceCell;

pub struct Source {
    pub name: Name,
    text: String,
    /// the text and the offset of each line, once they are needed
    chars: OnceCell<Vec<char>>,
    lines: OnceCell<Vec<usize>>,
}

impl Source {
    pub fn new(name: &str, text: &str) -> Self {
        Source { name: name.into(), text: text.to_string(), chars: OnceCell::new(), lines: OnceCell::new() }
    }

    pub fn chars(&self) -> &[char] {
        self.chars.get_or_init(|| self.text.chars().collect())
    }

    /// The number of code points.
    pub fn len(&self) -> usize {
        self.chars().len()
    }

    pub fn is_empty(&self) -> bool {
        self.text.is_empty()
    }

    /// The number of the line, and the offset where it starts.
    pub fn line_of(&self, offset: usize) -> (usize, usize) {
        let after_break = |(i, c): (usize, &char)| (*c == '\n').then_some(i + 1);
        let lines = self.lines.get_or_init(|| {
            std::iter::once(0).chain(self.chars().iter().enumerate().filter_map(after_break)).collect()
        });
        let number = lines.partition_point(|start| *start <= offset);
        (number, lines[number - 1])
    }

    /// The line that starts at `start`, without its end.
    pub fn line_at(&self, start: usize) -> String {
        self.chars()[start..].iter().take_while(|c| **c != '\n').collect()
    }

    /// A line by its number, which counts from 1.
    pub fn line(&self, number: usize) -> String {
        let mut lines = self.chars().split(|c| *c == '\n');
        lines.nth(number - 1).unwrap_or_default().iter().collect()
    }

    pub fn slice(&self, start: usize, end: usize) -> String {
        self.chars()[start..end].iter().collect()
    }
}

/// All sources of a program, by the number in `Pos`.
#[derive(Default)]
pub struct Sources {
    list: Vec<Source>,
}

impl Sources {
    /// Adds a source and returns its number.
    pub fn add(&mut self, source: Source) -> usize {
        self.list.push(source);
        self.list.len() - 1
    }

    pub fn get(&self, number: usize) -> &Source {
        &self.list[number]
    }

    pub fn names(&self) -> impl Iterator<Item = Name> + '_ {
        self.list.iter().map(|s| s.name.clone())
    }

    pub fn len(&self) -> usize {
        self.list.len()
    }

    pub fn is_empty(&self) -> bool {
        self.list.is_empty()
    }

    pub fn line_number(&self, pos: Pos) -> usize {
        self.get(pos.source).line_of(pos.offset).0
    }
}
