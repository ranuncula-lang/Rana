//! The type checker. `tests/check/*.rct` are trees and `tests/check/*.txt` the results of the Scala version for them,
//! both from `rana.DumpCheck`. `tools/check_cases.py` compares all of tests/cases.

use rana_machine::check::{read::read, types::*, Checker};
use std::path::{Path, PathBuf};

/// Trees are walked recursively, so the checker needs a larger stack than a test has.
fn with_stack(f: impl FnOnce() + Send + 'static) {
    std::thread::Builder::new().stack_size(1 << 28).spawn(f).unwrap().join().unwrap();
}

fn folder() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/check")
}

fn file(name: &str) -> Vec<u8> {
    std::fs::read(folder().join(name)).unwrap()
}

fn text(name: &str) -> String {
    String::from_utf8(file(name)).unwrap()
}

/// Compares line by line, to show the first difference.
fn assert_same(name: &str, found: &str) {
    let truth = text(&format!("{name}.txt"));
    for (a, b) in truth.lines().zip(found.lines()) {
        assert_eq!(a, b, "{name}");
    }
    assert_eq!(truth, found, "{name}");
}

#[test]
fn the_prelude_and_programs_give_the_results_of_the_scala_version() {
    with_stack(|| {
        let mut prelude = Checker::new();
        prelude.check_prelude(read(&file("prelude.rct"), 0).unwrap()).unwrap();
        assert_same("prelude", &prelude.result_text(0, None));
        let slots = prelude.slots.order.len();
        let mut names: Vec<_> = std::fs::read_dir(folder())
            .unwrap()
            .map(|f| f.unwrap().path())
            .filter(|p| p.extension().is_some_and(|e| e == "rct") && p.file_stem().is_some_and(|n| n != "prelude"))
            .map(|p| p.file_stem().unwrap().to_str().unwrap().to_string())
            .collect();
        names.sort();
        assert!(names.len() > 40);
        for name in &names {
            let mut c = prelude.clone();
            let tree = read(&file(&format!("{name}.rct")), c.sources.len()).unwrap();
            let found = match c.check_program(tree) {
                Ok(outcome) => c.result_text(slots, Some(&outcome)),
                Err(e) => c.error_text(&e),
            };
            assert_same(name, &found);
        }
    });
}

#[test]
fn damaged_trees_are_refused() {
    with_stack(|| {
        let tree = file("v38_n140_fail_eff.rct");
        assert!(read(&tree, 0).is_ok());
        for n in 0..tree.len() {
            assert!(read(&tree[..n], 0).is_err(), "the first {n} bytes");
        }
    });
}

/// Types with the declarations `Num`, `List a`, `Io`, `Log` and `Fail e`.
struct Sample {
    types: Types,
    num: TypeId,
    list: DeclId,
    io: TypeId,
    log: TypeId,
    fail: DeclId,
}

fn sample() -> Sample {
    let mut types = Types::default();
    let mut decl = |name: &str, arity| types.decls.add(Decl { name: name.into(), arity, is_sum: false, ctors: vec![] });
    let (num, list, io, log, fail) = (decl("Num", 0), decl("List", 1), decl("Io", 0), decl("Log", 0), decl("Fail", 1));
    let [num, io, log] = [num, io, log].map(|d| types.con(d, &[]));
    Sample { types, num, list, io, log, fail }
}

#[test]
fn a_type_cannot_contain_itself() {
    let Sample { mut types, list, .. } = sample();
    let a = types.fresh(Level::DEFINITION);
    let list_of_a = types.con(list, &[a]);
    assert!(types.unify(a, list_of_a).is_err());
    assert!(types.unify(a, a).is_ok());
}

#[test]
fn the_order_of_effects_does_not_matter() {
    let Sample { mut types, num, io, log, fail, .. } = sample();
    let empty = types.add(Type::EmptyRow);
    let error = types.fresh(Level::DEFINITION);
    let [fail_a, fail_num] = [error, num].map(|e| types.con(fail, &[e]));
    let a = types.row(&[io, fail_a], empty);
    let b = types.row(&[fail_num, io], empty);
    assert!(types.unify(a, b).is_ok());
    assert_eq!(types.prune(error), num);
    let c = types.row(&[log], empty);
    assert!(types.unify(a, c).is_err());
}

#[test]
fn an_open_row_takes_the_missing_effects_but_not_endlessly() {
    let Sample { mut types, io, log, .. } = sample();
    let empty = types.add(Type::EmptyRow);
    let rest = types.fresh(Level::DEFINITION);
    let open = types.row(&[io], rest);
    let closed = types.row(&[log, io], empty);
    assert!(types.unify(open, closed).is_ok());
    let only_log = types.row(&[log], empty);
    assert!(types.same(rest, only_log));
    // {Io ..r} and {Log ..r} would need an infinite row
    let rest = types.fresh(Level::DEFINITION);
    let (a, b) = (types.row(&[io], rest), types.row(&[log], rest));
    assert!(types.unify(a, b).is_err());
}

#[test]
fn a_rollback_undoes_bindings_and_forgets_new_types() {
    let Sample { mut types, num, list, .. } = sample();
    let a = types.fresh(Level::DEFINITION);
    let count = types.len();
    let mark = types.mark();
    let nums = types.con(list, &[num]);
    types.unify(a, nums).unwrap();
    assert!(!types.is_var(a));
    types.rollback(mark);
    assert!(types.is_var(a));
    assert_eq!(types.len(), count);
}
