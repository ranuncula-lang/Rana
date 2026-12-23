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
- **On Linux, build on the oldest system that has to work.** The command needs the glibc that it was built with, or a later one:
  built on Ubuntu 24.04, it does not start on Ubuntu 22.04.
- The version is `VERSION` in `src/project.rs`. The versions in the `Cargo.toml` files are not used.

## Taking the place of the Scala version

Nothing of this is done yet. Each step leaves the repository in a state that works.

1. Decide about `Http`, `rana serve` and `rana bundle`: wait for them, or keep releasing the Scala version beside this one for
   those who need them.
2. In `.github/workflows/bundle.yml`, build with `rust/tools/dist-native.sh dist` instead of `tools/dist-jvm.sh --release`. Use
   `ubuntu-22.04` and `ubuntu-22.04-arm` in `ci.yml`, for the glibc. Leave out the steps for Java, sbt, the AOT cache and the
   Worker runtime. In "Check the bundle", keep `test-programs.sh` and `test-wasi.sh`, add `test-platform.sh`, and leave out
   `test-http.sh`, `test-serve.sh` and `bundle` until those exist.
3. Compare the tag with `VERSION` of `rust/src/project.rs` instead of `Driver.scala`. The tests of the repository take the version from
   `Driver.scala` too (`tools/test-ocaml-tools.sh`, `browser/test/version.mjs`): change both files together as long as both exist.
4. In `ci.yml`, make the browser files with `rust/tools/dist-browser.sh` and test them with `rust/tools/test-browser.sh`. Each archive
   has its own `THIRD-PARTY-NOTICES.txt`; attach that of the browser files to the release.
5. Let the release wait for the jobs of `rust.yml`.
6. Make a release candidate, `v<version>-rc.1`. It is a pre-release, so no one gets it by accident. Try the archives on the systems
   that have to work, macOS too, and the playground with the browser files.
7. Release. To go back, set the workflows back and release the next version: the archives have the same names and places.
8. Change `flake.nix` to build with `rustPlatform.buildRustPackage` and `rust/Cargo.lock`. It has to read the whole repository, because
   the prelude and the licenses are outside of this folder.
9. When no release needs the Scala version any more, move the prelude here and remove `rana/`, `web/` and the build with sbt.
   Before that, change what reads or writes files of the Scala version today: `../tools/gen_messages.py` (`docs/errors.md`) and
   `../tools/gen_unicode.py`, whose result `tools/gen_unicode.py` turns into `src/unicode.rs`.
