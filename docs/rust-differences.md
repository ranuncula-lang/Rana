# Differences of the Rust version

The Rust version in `prototype-rust/` does what the Scala version 0.16.2 (`5a58b73`) does, except for what is listed
here. A test whose result differs is in `prototype-rust/tests/different.txt`.

## Not here yet

`Http`, `rana serve` and `rana bundle`. A program that uses `Http` is checked as usual and ends with R0001 when it sends a
request.

## From another design

- **Memory.** `--max-memory` counts the values that a collection finds alive and the stack of the machine. The Scala
  version counts the heap of the JVM. A program that is near the limit can end with R0001 in one version only. The
  default is half of the memory of the computer or of its container (cgroup), or 4 GiB where Linux does not tell it.
  A run can take about an eighth more than the limit, and built-ins copy the texts and numbers that they work on.
- **The largest text.** A text, a `Bytes`, an array or an integer takes at most 128 MiB, and at most as much as the
  limit of the memory. The collected output of a test or of `Test.run-io` has at most 256 MiB. More gives R0001.
- **Deep recursion.** The machine has its own stack of at most 256 MiB, or a quarter of the limit of the memory if that
  is less. More gives R0016, as in the Scala version, but the depth differs: about 5 million calls of a function like
  `f: \n. + 1 (f (- n 1))` fit by default. With a small limit, R0001 can come before R0016.
- **Deep nesting in a browser.** The stack of a browser is small, so E0601 comes earlier there for a few forms: types
  and `->` from about 2,000 levels (3,000 in the Scala version), `handle` from 600 (1,000), namespaces from 1,000
  (2,000), and definitions that use each other from 2,000 (3,000). The command is not affected.
- **Pages.** `maxMemoryBytes` counts as `--max-memory` does, also in a Worker, where the Scala version estimates. More for
  those who use the files for pages is in [playground.md](playground.md).
- **Size of a regular expression.** The Scala version compiles a pattern in a 32-bit wasm module, the Rust version in a
  64-bit program, where the same pattern needs more bytes. The limit is therefore twice as high, and a few patterns near
  the limit are accepted that the Scala version rejects with R0008. The message names the same number.
- **`Url.decode`.** The message about an invalid `%` shows whole characters. The Scala version cuts the text after three
  UTF-16 units, so half of an emoji becomes `?`.
- **`rana repl`: standard input.** When the inputs come from a file or a pipe, a program that reads standard input gets
  the line after its own input. In the Scala version the REPL has often read that line already.
- **`rana lsp`: after an error.** Hover and completion work with the names that the check found before it stopped. When
  the error has the note about a right side that was read as a type annotation (E0296 and others), the Scala version also
  has the names of the program with the right side in parentheses, and in a program that defines a core type (E0415),
  this version has names after the error.
- **`rana lsp`: messages of the protocol.** The text of the errors -32700 and -32603 differs. The numbers are the same.
- **Messages of the system.** The reason in E0803 (a file cannot be read or written) is that of the operating system. It
  is the same as in the Scala version for the usual reasons.
- **`extern`: messages.** The reason why a module is not valid (E0705) and why a function failed (R0008) are in the words
  of what runs the module: wasmi for the command, the browser itself on a page. The codes are the same.
- **`extern`: the version of the format.** The checker reads `ranuncula_abi_version` from the module without running it.
  A module that computes the number with more than a constant is accepted, and one whose function fails gives no E0703.
- **`extern`: speed.** wasmi interprets the module. A long calculation in a module takes longer than with a compiler,
  but a module is ready at once.
- **`extern`: files.** What a module with WASI sees outside of the current folder, and the numbers of its errors, are
  those of the library `wasi-common`.

## Corrections

These are mistakes of the Scala version. Each has a test in `prototype-rust/tests/corrections/`, or in
`prototype-rust/tests/tools.rs` if it is about a tool.

- **A list with one range.** `[[1 .. 3]]` is a list that contains a list, `[[1 2]]`. The Scala version drops the outer
  list and gives `[1 2]`.
- **Definitions that only a `handle` uses.** A definition without a type annotation can use another one that comes later,
  also inside `handle`. The Scala version stops with R0999.
- **A value of the type `(has ...)` inside many blocks or lambdas.** The Scala version counts them as if each needed an
  implementation, and gives E0462 for more than about 64.
- **A bracket that closes nothing.** The error is about that bracket (such as E0123 or E0294). When a `type` with a strict
  field (`!`) follows, the Scala version gives E0390 for the correct `!` instead.
- **A list where a `(has ...)` is expected.** With `v: (has inspect),` the definition `v: [1],` is accepted like
  `v: w,` with `w: [1],`, and so are `%{ }` and the arguments and results of functions. The Scala version gives E0404 or
  E0403. A list of lists of such values, `List (List (has inspect))`, can hold values of different types too. Some
  errors in such a list have another number, because the items are now checked first.
- **Nested `case`.** An arm that several patterns lead to is one piece of code. The Scala version copies it, so the code
  doubles with each `case` in the last arm of another one, and 24 levels take most of a minute. Results do not change.
- **`rana lsp`: comments of the prelude.** Hover shows the comment of a name in a namespace of the prelude, such as
  `Random.with-seed`. The Scala version looks it up without the namespace, so it shows none.

## Error numbers that no source gives

The tests of both versions have an example for every number that a source can give. The Scala version has code for these
21 numbers too, but no source reaches it, because an earlier step reports the problem or because the case cannot happen:

| Number | Why |
| --- | --- |
| E0401 E0409 E0430 E0442 E0443 | They are about `%n`, which the lexer rejects with E0114 since `%n` is no longer part of the language. |
| E0408 | Retired in 0.2.0. Only a list of the REPL still names it. |
| E0264 E0449 | A lowercase name with a `.` is never one token, so the parser stops at the `.` (E0262, E0123, E0125). For `A.b` it gives E0268 or E0283. |
| E0358 | The parser reports an empty `do { }` with E0272. |
| E0411 | The parser only makes `->` with a type on both sides (else E0262). |
| E0439 | The parser only makes constructors with a name (else E0291 or E0298). |
| E0454 | The same namespace twice is E0611 or E0613 in files, E0363 in a namespace and E0616 for `Main`. |
| E0511 E0514 E0516 E0519 | The parser checks the form of `#record(` and `#copy(` (E0262, E0276, E0277). |
| E0555 | The parser only accepts names after `has` (else E0389 or E0262). |
| E0428 | A hole is a new type variable when it is compared with the type after `@`, and that type has no variables of its own, so they always match. |
| E0467 | Two implementations that match the same type overlap, which E0469 or E0470 reports where they are written. |
| E0498 | One value is compared with the arms of a `case`, so the missing case always has one pattern: E0497 or E0549. |
| E0541 | The effects of an entry end with a type variable or with nothing: E0533 rejects all else. A variable becomes "no more effects". |
