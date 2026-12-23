# Changelog

Ranuncula and Rana share one version, `0.n.x` until 1.0. `n` goes up with a release that changes the language, and `x` goes back to 0. `x` goes up with a release that fixes only Rana and leaves the language unchanged.

In this changelog, `Dnn`, `Nnn` and `A-n` are the numbers of design decisions and questions counted through all periods; `Ann` (such as A14-5) refers to the decisions cited in the specifications.

## 0.17

### 0.17.0-rc.1

A release candidate to try. The latest stable version is still 0.16.

**Rana is now written in Rust.** The command is one file that needs nothing else: no Java, and on Linux no particular distribution. The language has not changed. Programs for 0.16 run as they are, except for those that use what is missing below.

#### Not in this version

These are planned. **If you need one of them, stay with 0.16.**

- `Http`: a program that uses it is checked as usual, but ends with `R0001` when it sends a request.
- `rana serve`.
- `rana bundle` (Cloudflare Workers).

#### What has changed

- The command starts in about 4 ms instead of 180 ms, and the download is 3 MB instead of 40 MB.
- On Linux the command is linked statically. It was tested on Ubuntu 24.04, Debian 10 and Alpine, for x86_64 and aarch64.
- The REPL checks only what an input adds, and the language server checks a file of 1,000 lines again in about 10 ms.
- The files for pages have the same names and the same functions. They need no garbage collection for WebAssembly, no tail calls and no exceptions from the browser. `regex.wasm` is still not needed. See [the page for the playground](https://github.com/ranuncula-lang/Rana/blob/v0.17.0-rc.1/docs/playground.md).
- `nix run github:ranuncula-lang/Rana/v0.17.0-rc.1` runs this version. The Scala version is the package `rana-scala` there.

#### What is different on purpose

The full list is in [Differences of the Rust version](https://github.com/ranuncula-lang/Rana/blob/v0.17.0-rc.1/docs/rust-differences.md). What you are most likely to see:

- `spec: 0.16` in `project { }` gives the warning `W0010`, as with every new number. It does no harm.
- `--max-memory` counts the values of the program and its stack, not the heap of Java. A program near the limit can end with `R0001` in one version only.
- A text, a `Bytes`, an array or an integer takes at most 128 MiB.
- Recursion ends with `R0016` when the stack has 256 MiB, or a quarter of `--max-memory` if that is less. That is about 5 million calls of a small function.
- Modules of `extern` are interpreted. They are ready at once, but long calculations in them take longer.
- Some mistakes of 0.16 are corrected, such as `[[1 .. 3]]`, which lost its outer list.

#### Trying it

```bash
curl -LO https://github.com/ranuncula-lang/Rana/releases/download/v0.17.0-rc.1/rana-0.17.0-rc.1-linux-x86_64.tar.gz
tar -xzf rana-0.17.0-rc.1-linux-x86_64.tar.gz
rana-0.17.0-rc.1-linux-x86_64/bin/rana --version
```

It can stay beside 0.16, because each version has a folder of its own. Please report what differs from 0.16 and is not in the list above as an [issue](https://github.com/ranuncula-lang/Rana/issues). The archive for macOS is added only if its tests pass; it is not signed.

## 0.16

### 0.16.2
- Fixed `<-` in an `Eff` `do` block when the right side is a variable whose type is `Result` (such as from an earlier `<-`, an annotated parameter, or a `case` pattern).
- Fixed `^` truncating exponents above 2^31-1 to 32 bits on the JVM; both builds now fail with `R0001`.
- Hardened `rana serve`: added `--timeout` (default 60s), `--max-body` (default 10M, returning 413), `--max-memory` (and `RANA_MAX_MEMORY`, discarding failed instances), a 30-second request header timeout, bounded platform-thread evaluation so heavy requests do not starve virtual threads, status 205 without a body, and response header validation (`R0014`, also in Workers).
- `Http.send` now drops `authorization`, `cookie` and `proxy-authorization` when a redirect changes the origin (scheme, host or port).
- Fixed `extern` path handling for NUL bytes, non-regular files and files over 64MB (`E0704`), and `rana fmt` reporting `E0104` on invalid UTF-8.
- Added an implementation limit (`E0624`) for exponential `case` exhaustiveness checks, lowered the decimal exponent limit to 10000 and deferred number expansion in `Json.parse`, switched large decimal parsing to subquadratic divide-and-conquer, sped up negative powers of 2 display, nested `inspect` and `strict-deep` on shared values, and documented `Regex.find-all` quadratic cases.
- Fixed `Json.parse` rejecting non-ASCII digits in `\uXXXX`, `Json.of-float` shortest decimal on the JVM, deep recursion across built-ins reporting `R0016` (exit code 3) on both builds, stdout/stderr write failures exiting with code 3 (silent on broken pipe; `rana serve` continues), `--max-memory` checks across `Text`/`Bytes` built-ins, `Url.write` escaping invalid host/scheme characters, and S5 control-character escaping in `rana doc`.

### 0.16.1
- A host with characters outside ASCII is `InvalidUrl` (N165).

### 0.16.0
- Added URLs (A76) and dates and times (A77) to the standard library; see [URLs and dates and times](README.md#urls-and-dates-and-times).

## 0.15

### 0.15.1
- The interactive REPL shows a `Fail` left in an input and goes on (N159).

### 0.15.0
- Source files end with `.rana` (they ended with `.rncl` before; see [Sources to load](README.md#sources-to-load)).
- An entry may leave `Fail e` and `Random` to Rana, as `Io` and `Http` (A78; see [The entry](README.md#the-entry)).

## 0.14

### 0.14.0
- Added JSON (A74; see [JSON](README.md#json)).
- Added `Text.from-code-points`.
- Allowed `_` inside lower-case names (`tag_name`, A74-d).

## 0.13

### 0.13.0
- Added the network, the effect `Http` (A72), and servers: a program whose entry takes a `Request` and gives a `Response` runs with `rana serve`, or on Cloudflare Workers after `rana bundle --target workers` (A70); see [Network and servers](README.md#network-and-servers).

## 0.12

### 0.12.0
- Changed the implementation and not the language: Rana is written in Scala 3 (A73), running on the JVM and in the browser as WebAssembly through Scala.js.
- Updated [docs/reference.typ](docs/reference.typ) with how Rana is built and distributed and what the browser version needs. It also states that a program and its extensions share one standard input (P10), and that a standard extension may have internal functions and keep state that does not change results (P3, P7).
- Development and releases moved to [ranuncula-lang/Rana](https://github.com/ranuncula-lang/Rana) (named Rana-Scala until the release of 0.12.0; `v0.12.0-rc.1` was made under that name).

## 0.11

### 0.11.1
- Added to [docs/draft/ranuncula-0.11-reference.typ](docs/draft/ranuncula-0.11-reference.typ) what 0.11.0 left unsaid: constructors of the prelude are written by `inspect` in the positional form even with named fields (`Pair 1 "a"`, `Run 0 "" ""`; N138), the implementations of `Error`, `Run` and `Test` (N139), the section "Fail and Eff" (N140), and that `rana check` lists names in the order of their declarations.
- Last OCaml release, kept at the tag `v0.11.1` of [ranuncula-lang/Ranuncula](https://github.com/ranuncula-lang/Ranuncula) (archived).

### 0.11.0
- Reference kept in [docs/draft/ranuncula-0.11-reference.typ](docs/draft/ranuncula-0.11-reference.typ) (replaces the 0.1 reference and 0.2–0.10 specifications).
- Allowed the left side of an implementation to be a full name, `Geo.area @Hex: ...`, so a type can implement a name declared in another namespace (A71; aliases are expanded, a private name or a value that is not declared with holes is an error, and the orphan rule is the same as for short names).
- Reviewed the standard library (A68):
  - Added six common names (`flatten`, `collect`, `get-or`, `empty?`, `reverse`, `cat`) and removed the namespace functions that did the same.
  - Renamed `has?` to `contains?`, `Map.has?` to `Map.contains-key?`, `map-index` to `map-with-index`, `Map.to-list` to `Map.to-pairs`, `Bytes.to-list` to `Bytes.to-nums`, and `Pair.fst` / `Pair.snd` to the fields `Pair.first` / `Pair.second`.
  - `+` adds only numbers (texts are joined with `cat`).
  - `inf` and `nan` moved to `Float.inf` and `Float.nan`.
  - Random numbers became the effect `Random` (`Random.with-seed`, `Random.with-io`).
  - A removed or renamed name is the error E0562, which names what to write instead.
- `inspect` writes constructors with their full names from the root (`Geo.Rect 2 3`), except those of the prelude.

## 0.10

### 0.10.0
- Specification kept in [docs/draft/ranuncula-0.10-spec.typ](docs/draft/ranuncula-0.10-spec.typ).
- Removed `>>` (write `|>` or a lambda; E0127).
- Added the common names `filter`, `length` and `to-list` in place of the namespace functions that did the same (A59).
- Added strict fields marked with `!` (A62) and declarations with two or more kinds of holes (A58).

## 0.9

### 0.9.1
- Answered specification questions N126–N132.

### 0.9.0
- Specification kept in [docs/draft/ranuncula-0.9-spec.typ](docs/draft/ranuncula-0.9-spec.typ).
- Added types that gather what values can do, `(has name...)` (A61): a value of `List (has inspect)` can be of any type that has `inspect`, and different failure types can be gathered as `Result (has display) a` or `Fail (has display)`.
- `project { }` gained the item `libs`, a list of folders whose files are read as libraries (A60).

## 0.8

### 0.8.1
- Implementation fixes.

### 0.8.0
- Specification kept in [docs/draft/ranuncula-0.8-spec.typ](docs/draft/ranuncula-0.8-spec.typ).
- Kept the syntax of 0.7 and answered questions N117–N122:
  - An alias named after a core type (`Io: List,`) is the error E0508 like a namespace (N117).
  - `--max-memory none` lifts the limit, and an invalid `RANA_MAX_MEMORY` is the error E0802 (N118).
  - `inspect` writes the control characters C0 and C1 as `\u{...}` (N119).
  - The hint of S4 is a note of the original error, which keeps its code, and E0509 is retired (N121).
  - A lone CR in a string is an error (N122).

## 0.7

### 0.7.0
- Specification kept in [docs/draft/ranuncula-0.7-spec.typ](docs/draft/ranuncula-0.7-spec.typ).
- Kept the syntax of 0.6.
- A CRLF line break inside a string literal is a line feed in the value (S1).
- The REPL continues an input only while a bracket, a string or `\(` is open, and `-e` and REPL inputs are parsed on their own (S2).
- A core type name (such as `Num`, `Text`, `Io`) cannot name a namespace (S3, E0508).
- A binding read as a type annotation because its right side starts with a type name gets a hint to add parentheses when that reading would succeed (S4).
- Control characters in diagnostics and test reports are escaped (S5).
- `--max-memory` has a strict format and the limit also covers large single allocations (S6).
- `Test.run-io` decides by the operation itself; E0615 shows the other file as a related position (N115).

## 0.6

### 0.6.1
- Implementation fixes.

### 0.6.0
- Specification kept in [docs/draft/ranuncula-0.6-spec.typ](docs/draft/ranuncula-0.6-spec.typ).
- Kept the syntax of 0.5 and added `strict-deep` (N108).
- A namespace bound directly in a file is a top-level namespace and only value bindings go into `Main` (N105).
- `rana test -e` runs the tests of its input (N106).

## 0.5

### 0.5.0
- Specification kept in [docs/draft/ranuncula-0.5-spec.typ](docs/draft/ranuncula-0.5-spec.typ).
- Introduced the current syntax: every item of a block ends with `,` and line breaks and indentation have no meaning, namespaces bound with `Name: { }`, `|` before every constructor, effect rows separated by spaces, interpolation `\(expr)`, `inspect`, lambdas `\x. body`, effects with `effect`, `handle` and `resume`, `project { }`, and the standard library names.
- 0.5 through 0.16 do not read the 0.4 syntax (items separated by layout, `ns`, `show`, interpolation with `{ }`), and there is no conversion tool.

## 0.1–0.4 and Draft

- **0.4.0**: specification kept in [docs/draft/ranuncula-0.4-spec.typ](docs/draft/ranuncula-0.4-spec.typ).
- **0.2.0**: specification kept in [docs/draft/ranuncula-0.2-syntax.typ](docs/draft/ranuncula-0.2-syntax.typ) (there is no 0.3).
- **0.1.0**: reference kept in [docs/draft/ranuncula-0.1-reference.typ](docs/draft/ranuncula-0.1-reference.typ), which the specifications up to 0.10 were read together with.
- **Draft**: before 0.1 (Beta), the language specification and Rana had separate documents and versions. The Draft-period specifications are kept in [docs/draft/](docs/draft/), and the Draft-period Rana tags are renamed with the prefix `draft/`.
