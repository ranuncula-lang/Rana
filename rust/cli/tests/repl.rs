//! `rana repl`: the inputs of `repl/session.txt` give what the Scala version writes for them.

use rana_machine::project::{language_version, VERSION};
use std::fs::File;
use std::path::Path;
use std::process::Command;

#[test]
fn a_session_is_as_in_the_scala_version() {
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/repl");
    // what is written to standard error is at its place between the answers
    let command = format!("exec '{}' repl 2>&1", env!("CARGO_BIN_EXE_rana"));
    let input = File::open(folder.join("session.txt")).unwrap();
    let output = Command::new("sh").args(["-c", &command]).stdin(input).output().unwrap();
    let expected = std::fs::read_to_string(folder.join("session.expected")).unwrap();
    let expected = expected.replace("{VERSION}", VERSION).replace("{LANGUAGE_VERSION}", language_version());
    assert_eq!(String::from_utf8(output.stdout).unwrap(), expected);
    assert!(output.status.success());
}
