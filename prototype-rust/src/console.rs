//! Standard input and output of a program: the real ones, or texts in memory (tests, `Test.run-io`, wasm).

use crate::room::MAX_BYTES;
use std::io::{BufRead, ErrorKind, Read, Write};

/// Why standard output or standard error could not be written.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WriteError {
    /// The reader is gone, which ends the program without a message.
    BrokenPipe,
    Other { stream: &'static str, msg: String },
    /// There is no memory for more output that is collected.
    NoRoom,
}

type Written = Result<(), WriteError>;

/// Write to one of the real streams.
pub fn write(mut to: impl Write, stream: &'static str, bytes: &[u8]) -> Written {
    to.write_all(bytes).and_then(|()| to.flush()).map_err(|e| match e.kind() {
        ErrorKind::BrokenPipe => WriteError::BrokenPipe,
        _ => WriteError::Other { stream, msg: reason(&e) },
    })
}

/// Why the system did not do something, without the number that Rust adds.
pub fn reason(e: &std::io::Error) -> String {
    let text = e.to_string();
    text.split(" (os error").next().unwrap_or(&text).to_string()
}

/// The most bytes of output that are collected.
const MAX_COLLECTED: usize = 1 << 28;

fn make_room(text: &mut String, more: usize) -> Written {
    let is_too_long = text.len() + more > MAX_COLLECTED;
    if is_too_long || text.try_reserve(more).is_err() { Err(WriteError::NoRoom) } else { Ok(()) }
}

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

    pub fn out(&mut self, s: &str) -> Written {
        match &mut self.captured {
            Some(t) => {
                make_room(t, s.len())?;
                t.push_str(s);
            }
            None => {
                self.waiting.extend_from_slice(s.as_bytes());
                if self.waiting.len() >= 8192 {
                    self.flush()?;
                }
            }
        }
        Ok(())
    }

    pub fn err(&mut self, s: &str) -> Written {
        if self.quiet {
            return Ok(());
        }
        match &mut self.captured {
            Some(t) => {
                make_room(t, s.len() + 16)?;
                t.push_str("[stderr] ");
                t.push_str(s);
            }
            None => {
                self.flush()?;
                write(std::io::stderr(), "standard error", s.as_bytes())?;
            }
        }
        Ok(())
    }

    /// Writes bytes of a wasm module.
    pub fn write(&mut self, to_error: bool, bytes: &[u8]) -> Written {
        let is_captured = self.captured.is_some();
        match to_error {
            _ if is_captured && !to_error => self.out(&String::from_utf8_lossy(bytes)),
            _ if is_captured || self.quiet => self.err(&String::from_utf8_lossy(bytes)),
            false => {
                self.waiting.extend_from_slice(bytes);
                if self.waiting.len() >= 8192 { self.flush() } else { Ok(()) }
            }
            true => {
                self.flush()?;
                write(std::io::stderr(), "standard error", bytes)
            }
        }
    }

    /// Reads some bytes for a wasm module; none at the end of the input.
    pub fn read(&mut self, to: &mut [u8]) -> std::io::Result<usize> {
        match &mut self.input {
            Some(input) => {
                let n = to.len().min(input.len());
                to[..n].copy_from_slice(&input[..n]);
                input.drain(..n);
                Ok(n)
            }
            None => {
                let _ = self.flush();
                std::io::stdin().lock().read(to)
            }
        }
    }

    pub fn flush(&mut self) -> Written {
        write(std::io::stdout(), "standard output", &std::mem::take(&mut self.waiting))
    }

    /// A line with its line break, or `None` at the end.
    pub fn read_line(&mut self) -> Result<Option<Vec<u8>>, WriteError> {
        let mut line = Vec::new();
        match &mut self.input {
            Some(input) => {
                let n = input.iter().position(|&c| c == b'\n').map_or(input.len(), |i| i + 1);
                line.extend(input.drain(..n));
            }
            None => {
                self.flush()?;
                let mut stdin = std::io::stdin().lock();
                while !line.ends_with(b"\n") {
                    let Ok(bytes) = stdin.fill_buf() else { break };
                    if bytes.is_empty() {
                        break;
                    }
                    let n = bytes.iter().position(|&c| c == b'\n').map_or(bytes.len(), |i| i + 1);
                    if line.len() + n > MAX_BYTES || line.try_reserve(n).is_err() {
                        return Err(WriteError::NoRoom);
                    }
                    line.extend_from_slice(&bytes[..n]);
                    stdin.consume(n);
                }
            }
        }
        Ok(if line.is_empty() { None } else { Some(line) })
    }

    pub fn read_all(&mut self) -> Result<Vec<u8>, WriteError> {
        Ok(match &mut self.input {
            Some(input) => std::mem::take(input),
            None => {
                self.flush()?;
                let mut all = Vec::new();
                let end = std::io::stdin().lock().take(MAX_BYTES as u64 + 1).read_to_end(&mut all);
                let is_full = end.is_err_and(|e| e.kind() == ErrorKind::OutOfMemory);
                if is_full || all.len() > MAX_BYTES {
                    return Err(WriteError::NoRoom);
                }
                all
            }
        })
    }
}
