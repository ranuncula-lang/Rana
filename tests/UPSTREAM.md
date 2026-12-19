# Tests taken from the OCaml rana

These files come from ranuncula-lang/Ranuncula at commit 6e701c9 (Ranuncula 0.11, rana 0.11.1, the last
release of the OCaml rana), unchanged, in the same places, so that the harnesses run as they did there:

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

The expected results are those of the OCaml rana 0.11.1. They were first taken from 0fae57a (0.11.0); the
differences of 6e701c9 (0.11.1) were then taken in: five new cases (v38_*), f05_spec_effect_decl and v13_io_run,
the version in cli_test.ml and browser/test/diagnostics.mjs, the prelude (Pair derives inspect) and the
reference. Tests that expect a running 0.11 are listed in `tests/known-failures.txt`.
