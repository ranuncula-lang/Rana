# Tests taken from the OCaml rana

These files come from ranuncula-lang/Ranuncula at commit 0fae57a (Ranuncula 0.11, rana 0.11.0), unchanged,
in the same places, so that the harnesses run as they did there:

- `tests/cases`, `tests/fmt`, `tests/cli`, `tests/ext`, `tests/tokenize_cases.txt`
- `tests/cli_test.ml`, `tests/lsp_test.ml`, `tests/adversarial_test.ml` (compiled as they are by
  `tools/test-ocaml-tools.sh`) and `tests/support/json.ml` (the OCaml rana's `bin/json.ml`, used by
  `lsp_test.ml`)
- `browser/test/*.mjs` (without its dune file), `examples/`
- `docs/reference.typ` and `docs/tutorial.md` (read by the fmt and cli tests)
- `rana/shared/src/main/rncl/prelude.rncl` (the OCaml rana's `src/prelude.rncl`)

Not taken: the OCaml ports (`run_tests.ml`, `fmt_test.ml`, `large_test.ml`, `tokenize_test.ml`;
here `rana.CaseRunner`, `rana.FmtTest` and `rana.LibTests`), the OCaml-only tests (`random_test.ml`,
`grapheme_test.ml`; here `tools/grapheme-node.mjs`), and the fixtures that its `run_tests.ml` makes at run time
and that were committed by accident (`bad_utf8_dir`, `bad_utf8_link`, `_v13_io_files.tmp`):
`tools/test-cases.sh` makes them.

The expected results are those of the OCaml rana 0.11.0. When 0.11.1 is released, only its differences are
taken in (for example f05_spec_effect_decl, which then leaves `tests/known-failures.txt`):

    git diff 0fae57a v0.11.1 -- tests/cases tests/fmt tests/cli tests/ext tests/tokenize_cases.txt \
      tests/cli_test.ml tests/lsp_test.ml tests/adversarial_test.ml browser/test examples \
      docs/reference.typ docs/tutorial.md src/prelude.rncl

(run in a clone of ranuncula-lang/Ranuncula; `src/prelude.rncl` is `rana/shared/src/main/rncl/prelude.rncl` here).
