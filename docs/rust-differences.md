# Differences of the Rust version

The Rust version in `prototype-rust/` does what the Scala version 0.16.2 (`5a58b73`) does, except for what is listed
here. A test whose result differs is in `prototype-rust/tests/different.txt`.

## From another design

- **Memory.** `--max-memory` counts the values that a collection finds alive and the stack of the machine. The Scala
  version counts the heap of the JVM. A program that is near the limit can end with R0001 in one version only. The
  default is half of the memory of the computer, or 4 GiB where Linux does not tell it.
- **Deep recursion.** The machine has its own stack, so a recursion without an end uses up the memory and gives R0001
  (`out of memory`) instead of R0016.
- **Size of a regular expression.** The Scala version compiles a pattern in a 32-bit wasm module, the Rust version in a
  64-bit program, where the same pattern needs more bytes. The limit is therefore twice as high, and a few patterns near
  the limit are accepted that the Scala version rejects with R0008. The message names the same number.
- **`Url.decode`.** The message about an invalid `%` shows whole characters. The Scala version cuts the text after three
  UTF-16 units, so half of an emoji becomes `?`.
- **Messages of the system.** The reason in E0803 (a file cannot be read) is that of the operating system, not of Java.
- **`extern`: messages.** The reason why a module is not valid (E0705) and why a function failed (R0008) are in the words
  of what runs the module: wasmi for the command, the browser itself on a page. The codes are the same.
- **`extern`: the version of the format.** The checker reads `ranuncula_abi_version` from the module without running it.
  A module that computes the number with more than a constant is accepted, and one whose function fails gives no E0703.
- **`extern`: speed.** wasmi interprets the module. A long calculation in a module takes longer than with a compiler,
  but a module is ready at once.
- **`extern`: files.** What a module with WASI sees outside of the current folder, and the numbers of its errors, are
  those of the library `wasi-common`.

## Corrections

(None yet.)
