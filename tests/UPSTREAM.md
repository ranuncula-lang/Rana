# Tests taken from the OCaml rana

These files come from ranuncula-lang/Ranuncula (archived) at commit 6e701c9, the tag v0.11.1 (Ranuncula 0.11,
rana 0.11.1, the last release of the OCaml rana), unchanged, in the same places, so that the harnesses run as they did there:

- `tests/cases`, `tests/fmt`, `tests/cli`, `tests/ext`, `tests/tokenize_cases.txt`
- `tests/cli_test.ml`, `tests/lsp_test.ml`, `tests/adversarial_test.ml` (compiled as they are by
  `tools/test-ocaml-tools.sh`) and `tests/support/json.ml` (the OCaml rana's `bin/json.ml`, used by
  `lsp_test.ml`)
- `browser/test/*.mjs` (without its dune file), `examples/`
- `docs/reference.typ` and `docs/tutorial.md` (read by the fmt and cli tests)
- `rana/shared/src/main/rana/prelude.rana` (the OCaml rana's `src/prelude.rana`)

Not taken: the OCaml ports (`run_tests.ml`, `fmt_test.ml`, `large_test.ml`, `tokenize_test.ml`;
here `rana.CaseRunner`, `rana.FmtTest` and `rana.LibTests`), the OCaml-only tests (`random_test.ml`,
`grapheme_test.ml`; here `tools/grapheme-node.mjs`), and the fixtures that its `run_tests.ml` makes at run time
and that were committed by accident (`bad_utf8_dir`, `bad_utf8_link`, `_v13_io_files.tmp`):
`tools/test-cases.sh` makes them.

The expected results are those of the OCaml rana 0.11.1. They were first taken from 0fae57a (0.11.0); the
differences of 6e701c9 (0.11.1) were then taken in: five new cases (v38_*), f05_spec_effect_decl and v13_io_run,
the version in cli_test.ml and browser/test/diagnostics.mjs, the prelude (Pair derives inspect) and the
reference.

Changed here so that no expected result holds a version (the harnesses fill in `{VERSION}`, rana's version, and
`{LANGUAGE_VERSION}`, Major.Minor, from `Driver.version`): the `--version` check of cli_test.ml and the version
check of browser/test/diagnostics.mjs; in tests/cases, the `spec` of f04_spec_project, f05_spec_project,
s2_project_spec, v21_project_spec_same and v21_project_spec_patch (`{LANGUAGE_VERSION}`, `{LANGUAGE_VERSION}.1`)
and the warning text of b01_project_spec_draft; and the `spec` that must differ from the running Rana is 0.1 in
b01_project_spec_draft (was 0.48), v13_project_spec_warn (was 0.12) and v13_project_single_file (was 0.13).
browser/test/run_tests.mjs fills in the markers (browser/test/version.mjs).

Changed in 0.14 (N153: the characters of names are checked as the reference says, E0129): v16_question_bang_anywhere
(`?a`, `b!c`), v20_d45_minus_names (`-x`), v11_destructure and v11_accessor_qualified (the type `Three-d`) expected
these names to be read; they now expect E0129.

Changed in 0.15 (A78: an entry may leave Fail e and Random; a Fail left there writes `failed: ` and its inspect form
on standard error and ends with exit code 1): f04_eff_entry_unhandled expected E0540 for the Fail it leaves; it now
expects that output and exit code. v30_e0540_at_definition keeps E0540 (it leaves an effect of its own). cli_test.ml and browser/test/exit_codes.mjs check
the exit code 1 of a Fail left at the entry, with what goes to standard error. In 0.15.1, cli_test.ml also checks that the
interactive REPL shows such a failure and goes on (N159).
