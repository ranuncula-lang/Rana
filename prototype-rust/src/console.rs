//! Standard input and output of a program: the real ones, or texts in memory (tests, `Test.run-io`, wasm).

use std::io::{BufRead, Read, Write};

#[derive(Default)]
pub struct Console {
    /// `None`: standard input. Else the input that is left.
    pub input: Option<Vec<u8>>,
    /// `None`: standard output and standard error.
    pub captured: Option<String>,
    /// Drop what is written to standard error.
    pub quiet: bool,
    /// Standard output that is not written yet.
    waiting: Vec<u8>,
}

impl Console {
    pub fn captured(input: Vec<u8>, quiet: bool) -> Self {
        Console { input: Some(input), captured: Some(String::new()), quiet, waiting: Vec::new() }
    }

    pub fn out(&mut self, s: &str) {
        match &mut self.captured {
            Some(t) => t.push_str(s),
            None => {
                self.waiting.extend_from_slice(s.as_bytes());
                if self.waiting.len() >= 8192 {
                    self.flush();
                }
            }
        }
    }

    pub fn err(&mut self, s: &str) {
        if self.quiet {
            return;
        }
        match &mut self.captured {
            Some(t) => {
                t.push_str("[stderr] ");
                t.push_str(s);
            }
            None => {
                self.flush();
                eprint!("{s}");
            }
        }
    }

    pub fn flush(&mut self) {
        let mut out = std::io::stdout();
        let _ = out.write_all(&self.waiting).and_then(|()| out.flush());
        self.waiting.clear();
    }

    /// A line with its line break, or `None` at the end.
    pub fn read_line(&mut self) -> Option<Vec<u8>> {
        let mut line = Vec::new();
        match &mut self.input {
            Some(input) => {
                let n = input.iter().position(|&c| c == b'\n').map_or(input.len(), |i| i + 1);
                line.extend(input.drain(..n));
            }
            None => {
                self.flush();
                let _ = std::io::stdin().lock().read_until(b'\n', &mut line);
            }
        }
        if line.is_empty() { None } else { Some(line) }
    }

    pub fn read_all(&mut self) -> Vec<u8> {
        match &mut self.input {
            Some(input) => std::mem::take(input),
            None => {
                self.flush();
                let mut all = Vec::new();
                let _ = std::io::stdin().lock().read_to_end(&mut all);
                all
            }
        }
    }
}
