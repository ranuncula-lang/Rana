//! Sources: the parser, the desugaring and the checks of projects. `tests/source/expected.txt` has the errors and the
//! warnings of the Scala version, from `rana.DumpCheck`. `tools/source_cases.py` also compares the types that are found.

use rana_machine::external::NoModules;
use rana_machine::project::language_version;
use rana_machine::driver::{self, Prelude};
use rana_machine::{cases, nest, run};
use std::path::{Path, PathBuf};

fn with_stack(f: impl FnOnce() + Send + 'static) {
    std::thread::Builder::new().stack_size(nest::STACK).spawn(f).unwrap().join().unwrap();
}

fn folder(path: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join(path)
}

/// The warnings and the error of a test, as `rana` shows them, or `ok` at the end.
fn check(prelude: &Prelude, path: &Path) -> String {
    let path = path.to_str().unwrap();
    let mut sources = driver::sources();
    let (warnings, end) = match cases::read(path, &mut sources) {
        Err(e) => (Vec::new(), e.render(&sources)),
        Ok(case) => match prelude.load(&case, &mut sources) {
            Err(failed) => (failed.warnings, failed.error.render(&sources)),
            Ok(loaded) => (loaded.warnings, "ok".into()),
        },
    };
    warnings.iter().map(|w| w.render(&sources)).chain([end]).map(|line| line + "\n").collect()
}

#[test]
fn the_errors_and_warnings_are_those_of_the_scala_version() {
    with_stack(|| {
        let folder = folder("tests/source");
        let expected = std::fs::read_to_string(folder.join("expected.txt")).unwrap();
        let expected = expected.replace("{LANGUAGE_VERSION}", language_version());
        let prelude = Prelude::new().unwrap();
        let tests: Vec<_> = expected.split("== ").skip(1).map(|t| t.split_once('\n').unwrap()).collect();
        assert!(tests.len() > 150);
        for (name, expected) in tests {
            let path = if folder.join(name).is_dir() { folder.join(name) } else { folder.join(format!("{name}.rana")) };
            // a file that is not UTF-8 is named with its path
            let found = check(&prelude, &path).replace(&format!("{}/", folder.display()), "");
            assert_eq!(found, expected, "{name}");
        }
    });
}

/// Folders with the files that tests use.
const LEFT_OUT: [&str; 2] = ["glob_fixture", "wasm_modules"];

#[test]
fn the_tests_of_the_scala_version_have_the_error_that_they_name() {
    with_stack(|| {
        let prelude = Prelude::new().unwrap();
        let mut count = 0;
        for entry in std::fs::read_dir(folder("../tests/cases")).unwrap() {
            let path = entry.unwrap().path();
            let name = path.file_name().unwrap().to_str().unwrap();
            if LEFT_OUT.contains(&name) {
                continue;
            }
            let file = if path.is_dir() { path.join("main.rana") } else { path.clone() };
            let text = String::from_utf8_lossy(&std::fs::read(file).unwrap_or_default()).into_owned();
            let expected = text.lines().find_map(|l| l.strip_prefix(";; error: ")).map(str::trim);
            let found = check(&prelude, &path);
            match expected.filter(|code| code.starts_with('E')) {
                Some(code) => assert!(found.contains(&format!("[{code}]")), "{name}: {code}, but found {found}"),
                None if text.contains(";; error:") => (),
                None => assert!(found.ends_with("ok\n"), "{name}: {found}"),
            }
            count += 1;
        }
        assert!(count > 900);
    });
}

/// Marks of the tests that need files, modules or standard input. `tools/run_cases.py` runs them all.
const NEEDS_MORE: [&str; 7] = ["extern", "cases/", "-file", "list-dir", "real-path", ";; stdin", ";; args"];

#[test]
fn the_tests_of_the_scala_version_give_the_same_results_from_their_sources() {
    with_stack(|| {
        let prelude = Prelude::new().unwrap();
        let mut count = 0;
        for entry in std::fs::read_dir(folder("../tests/cases")).unwrap() {
            let path = entry.unwrap().path();
            let Ok(text) = std::fs::read_to_string(&path) else { continue };
            if NEEDS_MORE.iter().any(|mark| text.contains(mark)) {
                continue;
            }
            let lines = |start: &str| text.lines().filter_map(|l| l.strip_prefix(start)).collect::<Vec<_>>();
            let (expected, written) = (lines(";; expect: "), lines(";; out: "));
            let want = if written.is_empty() { expected.first().map(|e| e.to_string()) } else { Some(written.join("\n")) };
            let Some(want) = want.filter(|w| !w.contains("{VERSION}") && !w.contains("{LANGUAGE_VERSION}")) else { continue };
            let case = cases::read(path.to_str().unwrap(), &mut driver::sources()).unwrap();
            let found = run::capture_sources(&prelude, &case, Vec::new(), Vec::new(), 0, &mut NoModules);
            assert_eq!(found.text, format!("output {want}"), "{}", path.display());
            count += 1;
        }
        assert!(count > 400, "{count}");
    });
}

/// Where the Scala version has a mistake: see "Corrections" in docs/rust-differences.md.
#[test]
fn the_corrections_give_what_the_first_line_says() {
    with_stack(|| {
        let prelude = Prelude::new().unwrap();
        for entry in std::fs::read_dir(folder("tests/corrections")).unwrap() {
            let path = entry.unwrap().path();
            let text = std::fs::read_to_string(&path).unwrap();
            let first = text.lines().next().unwrap();
            let case = cases::read(path.to_str().unwrap(), &mut driver::sources()).unwrap();
            let found = run::capture_sources(&prelude, &case, Vec::new(), Vec::new(), 0, &mut NoModules).text;
            match first.strip_prefix(";; error: ") {
                Some(want) => assert!(found.starts_with("error ") && found.contains(want), "{}: {found}", path.display()),
                None => assert_eq!(found.replacen("output ", ";; expect: ", 1), first, "{}", path.display()),
            }
        }
    });
}

#[test]
fn the_stored_prelude_is_always_the_same() {
    with_stack(|| assert!(Prelude::build().unwrap() == Prelude::build().unwrap()));
}
