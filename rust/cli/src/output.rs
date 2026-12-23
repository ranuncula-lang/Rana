//! Standard output and standard error of the command itself.

use rana_machine::console::{write, WriteError};
use rana_machine::machine;
use std::process::exit;

/// Ends the process if the text cannot be written: with a message, but not when the reader of a pipe is gone.
fn check(result: Result<(), WriteError>) {
    if let Err(e) = result {
        if e != WriteError::BrokenPipe {
            let _ = write(std::io::stderr(), "standard error", format!("{}\n", machine::Error::Write(e)).as_bytes());
        }
        exit(3);
    }
}

pub fn print(text: &str) {
    check(write(std::io::stdout(), "standard output", text.as_bytes()));
}

pub fn println(text: &str) {
    print(&format!("{text}\n"));
}

pub fn eprintln(text: &str) {
    check(write(std::io::stderr(), "standard error", format!("{text}\n").as_bytes()));
}
