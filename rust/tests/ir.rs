//! The intermediate code: `tests/ir/*.rir` is what the Scala version makes (`rana.DumpCode --used`) of the trees of
//! the same names in `tests/check`. The file in `tests/ir/all` has every global of the prelude (no `--used`).

use std::path::{Path, PathBuf};
use std::process::Command;

fn compare(options: &[&str], codes: &str) {
    let tests = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let names = std::fs::read_dir(tests.join(codes)).unwrap().map(|f| f.unwrap().path());
    let codes_of: Vec<PathBuf> = names.filter(|p| p.is_file()).collect();
    assert!(!codes_of.is_empty());
    let trees = codes_of.iter().map(|p| tests.join("check").join(p.with_extension("rct").file_name().unwrap()));
    let out = Command::new(env!("CARGO_BIN_EXE_rana-ir"))
        .args(options)
        .args([tests.join("check/prelude.rct"), tests.join(codes)])
        .args(trees)
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    assert_eq!(text.trim(), format!("{} the same, 0 different, 0 without code", codes_of.len()));
}

#[test]
fn programs_give_the_code_of_the_scala_version() {
    compare(&[], "ir");
}

#[test]
fn the_prelude_gives_the_code_of_the_scala_version() {
    compare(&["--all"], "ir/all");
}
