# Rana in Rust

This is Rana as a native command and as WebAssembly for pages. It reads the same sources and gives the same results as the
Scala version (`../rana`), except for what is in [docs/rust-differences.md](../docs/rust-differences.md). How to use Rana
is in the [README of the repository](../README.md).

Not here yet: `Http`, `rana serve`, and `rana bundle` with the Worker runtime. A program that uses `Http` is checked as usual
and ends with R0001 when it sends a request.

## Building

Rust 1.97 or later, by [rustup](https://rustup.rs). All commands are for this folder.

```bash
cargo build --release
```

This makes `target/release/rana`. It needs no other file. `cargo build --release` optimizes the whole program, which takes one
to two minutes. For a quick build while you work:

```bash
CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 cargo build --release --workspace --exclude rana-machine-wasm
```

The files for pages:

```bash
rustup target add wasm32-unknown-unknown
cargo build --release -p rana-web --target wasm32-unknown-unknown
tools/dist-browser.sh ../dist/browser
```

## Layout

| Folder | Content |
|---|---|
| `src` | the library `rana-machine`: everything that does not depend on where Rana runs |
| `prelude` | checks and compiles the prelude while Rana is built, and holds the result |
| `cli` | the command `rana`: files, `extern` modules (wasmi), the REPL, the language server |
| `web` | the WebAssembly for pages and its JavaScript. [docs/playground.md](../docs/playground.md) is for those who use it |
| `wasm` | a small WebAssembly with exports for tests in Wasmtime and Chromium |
| `programs` | programs for tests and measurements |
| `tests` | tests in Rust, and cases that only this version has |
| `tools` | tests, measurements and distribution |

The prelude is `../rana/shared/src/main/rana/prelude.rana`. Both versions use this one file.

A source goes through these parts of `src`, in this order:

1. `load`, `project`: which files belong to the program
2. `syntax`: the lexer and the parser, which make the syntax tree
3. `lower`: the forms of the language that stand for simpler ones
4. `check`: names, types and effects. Its result is the core language (`check/core.rs`)
5. `opt`, `compile`: a simpler core, then the code of the machine (`code.rs`)
6. `machine`, `gc`, `heap`, `prims`, `effects`: the machine that runs the code, its memory and the built-in functions
7. `run`: what `rana run` and `rana test` do with the results

`driver` puts them together. `fmt`, `doc`, `repl` and `highlight` are tools that use some of them.

Rules that the code keeps:

- No `unsafe` in the library, and no `Rc<RefCell<_>>`. Values, types and syntax are in vectors and are named by their index, with
  a type of its own for each kind.
- What follows the data of a program (the machine, the collector, printing, comparing) uses no recursion of Rust, so a deep
  value cannot overflow the stack. The parser and the checker count the levels (`nest.rs`) and give E0601.
- The WebAssembly has no imports. A page answers questions of the program, such as the time, between two calls (`page.rs`).

## Memory

- `--max-memory` (or `RANA_MAX_MEMORY`) limits the living values and the stack of the machine. More gives R0001. The default is
  half of the memory of the computer or of its container.
- The stack has a quarter of that, and at most 256 MiB. More gives R0016.
- One text, array or integer has at most 128 MiB.
- An area grows by at most what the limit has left. If the system does not give the memory, the program ends with R0001.

These rules are in `src/room.rs` and `src/machine.rs` (`MAX_STACK`), and the default in `cli/src/memory.rs`. `tools/test-memory.py` runs programs that use up the memory with many limits.

## Tests

```bash
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
python3 tools/run_cases.py target/release/rana-case
RANA_JVM=$PWD/target/release/rana RANA_TARGETS=jvm ../tools/test-programs.sh
```

`run_cases.py` needs `cargo build --release --workspace --exclude rana-machine-wasm` first. The other tests are the steps of
[.github/workflows/rust.yml](../.github/workflows/rust.yml): the command line, the REPL and the language server
(`../tools/test-ocaml-tools.sh`, needs OCaml), WASI, the platform, JSONTestSuite, and the WebAssembly in Wasmtime, Node.js
and Chromium.

## Distribution

```bash
tools/dist-native.sh ../dist
tools/dist-browser.sh ../dist/browser
```

- `dist-native.sh` builds `rana` for the computer it runs on and packs it as `rana-<version>-<os>-<arch>.tar.gz`, with the names
  of the bundles of the Scala version. `bin/rana` is at the same place in it.
- `dist-browser.sh` puts the files for pages into a folder, with the names that the playground fetches.
- `notices.py` makes `THIRD-PARTY-NOTICES.txt` for each of them from the crates that are in it.
- On Linux the command is linked statically with glibc, so it runs on every distribution. This needs `libc.a` (in `libc6-dev` on
  Debian and Ubuntu). `cargo build` alone makes a command that needs the glibc of the computer.
- `test-container.sh ARCHIVE` runs an archive in containers of Alpine and Debian 10.
- The version is `VERSION` in `src/project.rs`. The versions in the `Cargo.toml` files are not used.

### Making a release

1. Set `VERSION` in `src/project.rs`, and write a section `### <version>` in `../CHANGELOG.md`. It becomes the text of the release.
2. Start the workflow `rust` by hand on the branch. It does all that a release does, macOS too, but publishes nothing.
3. Push the tag `v<version>`. [rust.yml](../.github/workflows/rust.yml) tests everything again from that commit and publishes the
   archives for Linux and the files for pages. The archive for macOS is added later, if its tests pass.

A version with a `-`, such as `0.17.0-rc.1`, becomes a pre-release and leaves the latest release as it is.

## Taking the place of the Scala version

Releases from 0.17.0-rc.1 on are made from this version. What is left:

1. Decide about `Http`, `rana serve` and `rana bundle`: wait for them, or keep releasing 0.16 for those who need them. The
   releases of 0.16 are made by the workflows of its own branch.
2. Merge into `main`, change `../README.md` (the version, what an archive contains, how to build), and update the playground
   ([docs/playground.md](../docs/playground.md)).
3. The tests of the repository read the version of the Scala version from `Driver.scala`, and that of this one from the
   command or from `RANA_VERSION` (`browser/test/version.mjs`).
4. When no release needs the Scala version any more, move the prelude here and remove `rana/`, `web/` and the build with sbt.
   Before that, change what reads or writes files of the Scala version today: `../tools/gen_messages.py` (`docs/errors.md`) and
   `../tools/gen_unicode.py`, whose result `tools/gen_unicode.py` turns into `src/unicode.rs`.
