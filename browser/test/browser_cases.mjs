// How tests that have no meaning in the browser version are handled (tests/cases name -> handling)
//   skip: excluded (reason)
//   out / expect / error: the result expected in the browser version (the agreed values: files etc. give Err (IoError ...),
//         Io.exists? gives False, Io.env gives None. An extension with WASI or other imports fails at load time)
//   errorAt: [line, column] also check the position (from) of the diagnostic
//   warnings: the expected warnings
//   args: the arguments passed to Io.args, stdin: the standard input
//   source: a function that rewrites the source, maxMemoryBytes: the memory limit (default 256MB)

const importErr = "the browser version cannot use modules with imports such as WASI";
const wasi = { error: importErr + " (import: wasi_snapshot_preview1." };
// Turn U+FFFD (what Node reads invalid bytes as) into the unpaired surrogate U+D800
const lone = (t) => t.replaceAll("\uFFFD", "\uD800");
const na = (p) => `Err (IoError "${p}: not available in the browser version")`;

export const overrides = {
  // The position is returned in the diagnostic's from and to, not in the message
  "err_sugar_pos.rncl": { error: "E0548", errorAt: [8, 14] },
  "v30_e0540_at_definition.rncl": { error: "E0540", errorAt: [9, 1] },
  "v31_n113_e0616_related.rncl": { error: "E0616", errorAt: [5, 1] },
  "v32_s3_core_type_namespace.rncl": { error: "E0508", errorAt: [5, 1] },
  "v32_s3_core_type_namespace_nested.rncl": { error: "E0508", errorAt: [6, 3] },
  "v33_n117_core_alias.rncl": { error: "E0508", errorAt: [8, 3] },
  "v33_n117_core_alias_eff.rncl": { error: "E0508", errorAt: [6, 3] },
  "v32_s4_no_hint.rncl": { error: "E0296", errorAt: [6, 11] },
  "v32_s4_rect_hint.rncl": { error: "E0296", errorAt: [7, 9] },
  "v32_s4_unit_hint.rncl": { error: "E0451", errorAt: [5, 1] },
  "s2_rhs_ctor_annotation.rncl": { error: "E0296", errorAt: [9, 10] },

  // Extensions with WASI or other imports
  "n32_extern_shared_instance.rncl": wasi,
  "n35_extern_io_constant.rncl": wasi,
  "n36_proc_exit.rncl": wasi,
  "v14_extern_import_needs_io.rncl": wasi,
  "v14_extern_io_not_run.rncl": wasi,
  "v14_extern_io_state.rncl": wasi,
  "v32_a1_run_io_extern.rncl": wasi,
  "v14_extern_unknown_import.rncl": { error: importErr + " (import: env.host_thing)" },
  "v15_extern_io_constant_args.rncl": wasi,
  "v15_extern_io_constant_not_run.rncl": wasi,
  "v15_proc_exit_range.rncl": wasi,
  "v17_n41_wasi_argv.rncl": wasi,
  "v17_n41_wasi_env.rncl": wasi,

  // Files, folders, other programs, environment variables
  "v13_io_files.rncl": { out: [na("_v13_io_files.tmp"), na("_v13_io_files.tmp"), na("_no_such_dir/x.txt")] },
  "v13_io_run.rncl": { out: [na("sh"), "[exit 1]"] },
  "v26_d2_run_signal.rncl": { out: ["err", "err"] },
  "v26_d1_write_file_errors.rncl": { out: [na("_no_such_v26/x.txt"), "True"] },
  "v15_io_env.rncl": { out: ["False", "None"] },
  "v15_io_exists.rncl": { out: ["[False False False]"] },
  "v16_io_exists.rncl": { out: ["[False False]"] },
  "v15_io_list_dir.rncl": { out: [na("cases/wasm_modules"), na("no_such_dir_15")] },
  "v15_io_list_dir_file.rncl": { out: [na("cases/v15_io_list_dir_file.rncl")] },
  "v17_n40_list_dir_invalid_utf8.rncl": { out: ["True"] },
  "v17_n40_env_invalid_utf8.rncl": { out: ["None"] },
  "v21_d51_file_dir.rncl": { out: ["[False False False False False False]"] },
  "v21_d51_real_path.rncl": { out: ['["False" "False" "Err (IoError \\"_no_such_v21/x: not available in the browser version\\")"]'] },
  // 0.22: in the browser version Io.glob gives Err (IoError ...), Io.current-dir gives "/", and all file information is false
  "v22_d51_glob.rncl": { out: ["cases/glob_fixture/*.txt", "cases/glob_fixture/**/*.txt", "cases/glob_fixture/sub/*", "cases/glob_fixture/b.rncl", "cases/glob_fixture/none.txt", "cases/no_such_v22/*"].map(na) },
  "v23_n63_glob_dot.rncl": { out: ["cases/glob_fixture/*.txt", "cases/glob_fixture/.*.txt", "cases/glob_fixture/.hidden.txt", "cases/glob_fixture/.hdir/**/*.txt", "cases/glob_fixture/**/x.txt"].map(na) },
  "v23_n64_glob_trailing.rncl": { out: ["cases/glob_fixture/sub/**", "**/glob_fixture/**/*.txt"].map(na) },
  "v23_n65_glob_symlink.rncl": { out: ["cases/glob_fixture/**/*.txt", "cases/glob_fixture/loop/a.*"].map(na) },
  "v24_n71_glob_dot_prefix.rncl": { out: ["./cases/glob_fixture/*.txt", "./cases/./glob_fixture/a.txt"].map(na) },
  // 0.9: Fail (has display) from Io.read-text; the browser version has no files
  "v34_a61_has_fail_io.rncl": { out: ['Err "IoError \\"v34-missing.txt: not available in the browser version\\""', 'Pair [] (Err "bad")'] },
  "v26_a3_dir_needs_ns/main.rncl": { skip: "reads several sources from a folder; the browser version receives only one source" },
  "v26_c9_read_line_crlf.rncl": { stdin: "a\r\nb\nc" },
  "v27_n80_read_line_lone_cr.rncl": { stdin: "a\nb\r" },
  "v23_n66_glob_no_star.rncl": { out: ["cases/glob_fixture/a.txt", "cases/glob_fixture/none.txt", "cases/no_such_v23/x.txt"].map(na) },
  "v22_d51_current_dir.rncl": { out: ['[True False]'] },
  "v22_n57_device.rncl": { out: ["[False False False]"] },
  "v22_n60_real_path_invalid_utf8.rncl": { out: [na("bad_utf8_link")] },
  "v20_d43_make_remove.rncl": { out: [na("_v20_dir.tmp"), na("_v20_dir.tmp"), na("_v20_no_such/x"), na("_v20_file.tmp"), na("_v20_file.tmp"), na("_v20_file.tmp"), na("_v20_file.tmp"), na("_v20_dir.tmp")] },

  // A JS string cannot hold an argument that is invalid UTF-8. Check that an unpaired surrogate becomes U+FFFD
  "v17_n41_args_replacement.rncl": { args: ["a\uD800b", "x\uDC00", "ok"], out: ['["a�b" "x�" "ok"]'] },

  // A source that is invalid UTF-8 (N43): Node reads it as U+FFFD, so turn that back into an unpaired surrogate.
  // The browser version receives the source as UTF-16, so an unpaired surrogate is an error in the same way
  "v18_n43_invalid_in_string.rncl": { source: lone, error: "syntax error [E0607]: the source contains an unpaired surrogate (U+D800)", errorAt: [6, 11] },
  "v18_n43_invalid_in_comment.rncl": { source: lone, error: "syntax error [E0607]: the source contains an unpaired surrogate (U+D800)", errorAt: [6, 15] },
  "v18_n43_invalid_surrogate.rncl": { source: lone, error: "syntax error [E0607]: the source contains an unpaired surrogate (U+D800)", errorAt: [3, 9] },
  "v18_n43_first_invalid.rncl": { source: lone, error: "syntax error [E0607]: the source contains an unpaired surrogate (U+D800)", errorAt: [6, 3] },
  // Standard input (N44): it is received as a JS string, so one unpaired surrogate becomes one U+FFFD
  "v18_n44_stdin_invalid.rncl": {
    stdin: "a\uD800b\nx\uDC00(y\n\uDC00\uD800z\n",
    out: ['Some "a\uFFFDb"', 'Some "x\uFFFD(y"', '"\uFFFD\uFFFDz\\n"'],
  },
  // D64: Io.read-all-bytes gives the bytes of the standard input (received as a JS string) encoded as UTF-8 (an unpaired surrogate is U+FFFD, EF BF BD)
  "v23_d64_read_all_bytes.rncl": { stdin: "a\uD800b\nx\n", out: ["Bytes.of [97 239 191 189 98 10 120 10]"] },
  // D64: in the browser version Io.read-bytes and Io.write-bytes give Err (IoError ...), as Io.read-file does
  "v23_d64_bytes_io.rncl": { out: ["_v23_bytes.tmp", "_v23_bytes.tmp", "_v23_bytes.tmp", "_no_such_dir/x.bin", "_no_such_dir/x.bin", "_v23_bytes.tmp"].map(na) },

  // A test that pushes a 200,000-element list onto the evaluation stack. It uses about 130MB in the native version and 120-200MB
  // in the browser version (wasm GC objects); with uncollected garbage on top this can exceed the default 256MB limit and fail with an out-of-memory error. Check it with a 1GB limit
  "v14_extern_long_list.rncl": { maxMemoryBytes: 1024 * 1024 * 1024 },
};
