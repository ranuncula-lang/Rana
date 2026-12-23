//! The errors of the command `rana` that depend on files, or that need a long source.

use std::path::PathBuf;
use std::process::Command;

/// Runs a program in a new folder with these files, and gives what it writes to standard error.
fn error_of(test: &str, files: &[(&str, &str)], args: &[&str]) -> String {
    let folder = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(test);
    std::fs::create_dir_all(&folder).unwrap();
    for (name, text) in files {
        std::fs::write(folder.join(name), text).unwrap();
    }
    let output = Command::new(env!("CARGO_BIN_EXE_rana")).args(args).current_dir(folder).output().unwrap();
    assert_eq!(output.status.code(), Some(2));
    String::from_utf8(output.stderr).unwrap()
}

#[test]
fn a_file_that_cannot_be_read_is_e0803() {
    let error = error_of("e0803", &[], &["run", "missing.rana"]);
    assert_eq!(error, "error [E0803]: cannot read the file: missing.rana: No such file or directory\n");
}

#[test]
fn a_file_that_is_no_wasm_module_is_e0705() {
    let program = "project { entry: Main.main, },\nf: Num -> Num,\nf: extern \"bad.wasm\" \"f\",\nmain: f 1,\n";
    let error = error_of("e0705", &[("main.rana", program), ("bad.wasm", "hello")], &["run", "main.rana"]);
    assert!(error.starts_with("main.rana:3:4: type error [E0705]: `extern`: cannot load the module file `bad.wasm` as wasm: "), "{error}");
}

#[test]
fn an_expression_that_is_nested_too_deeply_is_e0601() {
    let program = format!("project {{ entry: Main.main, }},\nmain: {}1{},\n", "(".repeat(200_000), ")".repeat(200_000));
    let error = error_of("e0601", &[("main.rana", &program)], &["check", "main.rana"]);
    assert!(error.starts_with("syntax error [E0601]: "), "{error}");
}
