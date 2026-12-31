# How Rana works

A guided tour of the implementation, for people who want to read or change it. It follows one program from source to result and points at the code on the way. Rana is written in Scala 3; one code base builds for the JVM and, through Scala.js, for the browser (WebAssembly). Up to 0.11.1 Rana was written in OCaml: its own tour is `docs/implementation.md` at the tag `v0.11.1` of ranuncula-lang/Ranuncula (archived). Most parts here are ports of the OCaml modules, and the comments name the module a part comes from.

1. [The pipeline](#1-the-pipeline)
2. [The checked prelude](#2-the-checked-prelude)
3. [Reading the source](#3-reading-the-source)
4. [Lowering and checking](#4-lowering-and-checking)
5. [The core and the simplifier](#5-the-core-and-the-simplifier)
6. [The intermediate code](#6-the-intermediate-code)
7. [The machine](#7-the-machine)
8. [Built-in functions and the prelude](#8-built-in-functions-and-the-prelude)
9. [The platform layer](#9-the-platform-layer)
10. [Debugging aids](#10-debugging-aids)
11. [Measuring performance](#11-measuring-performance)
12. [Common changes](#12-common-changes)

The paths below are under `rana/shared/src/main/scala/rana/` unless they say otherwise.

## 1. The pipeline

```
source text
  -> syntax/Lexer.scala     tokens
  -> syntax/Parser.scala    surface syntax tree (syntax/Syntax.scala)
  -> front/Desugar.scala    front core (front/Core.scala: fewer forms, names not yet resolved)
  -> check/Checker.scala    types, implementation selection, case expansion; produces the core (core/Core.scala)
  -> ir/Opt.scala           simplified core
  -> ir/Compile.scala       intermediate code (ir/Code.scala)
  -> eval/Machine.scala     lazy evaluation
  -> eval/Show.scala        inspect of the result, or the machine runs an Io entry
```

`Driver.scala` runs these steps for a set of sources (`Driver.load`, then `Driver.runSources`), with the sources to load, `project { }`, the entry, test execution and the memory limit. The command line is `rana/jvm/src/main/scala/rana/Main.scala`; `tools/Repl.scala`, `tools/Fmt.scala` and `tools/Doc.scala` are `rana repl` (and `-e`), `rana fmt` and `rana doc`; `rana/jvm/src/main/scala/rana/Lsp.scala` is the language server. The browser build enters through `rana/js/src/main/scala/rana/WebMain.scala`, which `web/rana.js` wraps.

## 2. The checked prelude

The prelude (`rana/shared/src/main/rana/prelude.rana`) is checked when Rana is built, not at every start. `rana.GenPrelude` reads, lowers and checks it, and `check/Snapshot.scala` writes the result as bytes: the state of the desugarer and of the checker after the prelude, and the prelude's code already simplified. The format is a graph of objects in which sharing is kept (type variables, holes and groups are compared by identity), so each object is written once and later uses refer to it by number. The JVM build reads the bytes from the resource `/rana/prelude.snap`, and the browser build embeds the same bytes. `RANA_NO_SNAPSHOT=1` checks the prelude from its source instead, to compare.

The code of a global is compiled when it is first evaluated (`ir.Deferred`), so the parts of the prelude a program does not use cost nothing at run time.

## 3. Reading the source

The lexer works on the code points of the source and produces tokens with positions (`Pos`: a source and an offset). It knows the reserved words, the invisible Unicode characters that may not appear in names, and string interpolation `\( )`, whose inside is lexed again as code. A source that is not valid UTF-8 is the error E0104 (`Driver.decode`).

The parser is a hand-written recursive descent parser. Two things make it different from a textbook parser:

1. Every item of a block ends with `,`. When an item does not end where it should, the parser looks for where the next item starts, so the error E0119 points at the missing `,` rather than at the next line.
2. The right side of a binding can be a type or a value (`f: Num -> Num,` and `f: \x. x,`). The parser decides by the rules of the specification, using the type names of all sources, which are collected from the tokens first.

## 4. Lowering and checking

`front/Desugar.scala` turns the many surface forms into a few forms: lists become `Cons`/`Nil` applications, `|>` becomes an application, interpolation becomes `display` and the internal `#Text.concat`, `do` becomes a chain of `then` and `pure`, and type definitions become constructors with their `derive`d implementations. Some forms need types to expand, so the checker expands them: `case`, `#record(`, `#copy(` and destructuring bindings (`check/Expand.scala`, with the exhaustiveness and unreachable-arm checks).

The checker is split into `check/CheckBase.scala` (state, name lookup, type expressions), `check/Infer.scala` (inference of expressions), `check/Solve.scala` (implementation selection and the checking of top-level definitions) and `check/Checker.scala` (the order of the whole program). For each group of mutually recursive definitions it:

1. infers types with unification (Hindley-Milner with levels, plus effect rows in the style of Koka; `check/Types.scala`);
2. records, for every use of a name with implementations per type (`inspect`, `+`, `map`), a placeholder; at the end of the group each placeholder is resolved to one implementation, or becomes a dictionary argument of the definition (`where a has inspect`);
3. produces the core (`core/Core.scala`) for each definition, in which every name is resolved: a local (a unique number), a global (its full name) or a built-in.

Types are graphs, not trees: instantiating a scheme shares the types it is applied to, so a type that doubles at each step costs the size of the graph. Printed types are cut off after 400 nodes (`Types.showBudget`).

Two kinds of decisions wait until the end of a definition, because they depend on types found later: the right side of `x <- e` in a `do` (a `Result` there is the operation `Fail.from-result` in an `Eff` `do`), and the places where a value meets a written `(has ...)` type (A61).

Errors are `Diag.Error` (kind, code, text, position, related positions), raised with the code and its text, as in `err(p, "E0108", s"malformed number literal `$s`")`. The codes and texts are listed in `docs/messages.tsv`; see [12. Common changes](#12-common-changes).

## 5. The core and the simplifier

`core.Core` is a small lambda calculus with lets, constructors, a `Case` with patterns (lowered further by the compiler), `Match` (a sum type value applied to one function per constructor), `Handle`, `Perform` (an operation of an effect) and `Hole` (filled with the implementation the checker chose).

`ir/Opt.scala` simplifies the core of each definition before it is compiled, so that the dictionary passing of implementations costs no more than a direct call. Every step keeps the meaning under call-by-need:

1. holes are replaced by the chosen implementation;
2. a call of a small non-recursive global function is inlined (at most 40 nodes, and 4 levels inside inlined code), its binders renamed;
3. `(\x. b) a` becomes `let x = a in b`, and `(let bs in f) a` becomes `let bs in f a`;
4. a binding to an atom (a global, a literal, a built-in, a constructor) or to another variable is substituted, and a binding used once and not under a lambda is moved to its use;
5. a binding that is never used is dropped (it would never be evaluated);
6. a match on a known constructor becomes the arm applied to the fields; a constructor with strict fields is never taken apart at compile time (building it would evaluate them).

Work is never duplicated: only functions and atoms are copied. `RANA_NO_OPT=1` turns the simplifier off, to compare; `tools/test-ocaml-lib.sh internal` checks that `tests/programs` give the same output with and without it.

## 6. The intermediate code

`ir/Compile.scala` turns the core into the classes of `ir/Code.scala`:

```
Lit(v)                       a constant
Ref(depth, idx)              a variable: (frames outward, slot)
Glob(name, thunk)            a global: its thunk, directly
Lam(arity, body)             a function of n arguments
Let(rhss, body)              bindings that see each other, in a new frame
App(f, args)                 application
MkCon(info, args)            a constructor applied to all its fields (the fields stay lazy)
Switch(scrut, tag, n, m, f)  evaluate scrut; on constructor `tag`, m in a frame of its n fields, else f
IfLit(scrut, lit, m, f)      evaluate scrut; if it equals the literal (Num or Text), m, else f
Select(scrut, arms)          a sum type value applied to its arms
MkHandle(...)                `handle`: builds the Eff value, does not run it
NoMatch(where)               no arm of a case matched
Deferred(make)               the code of a global, compiled when it is first evaluated
```

Variables are de Bruijn pairs: `Ref(1, 0)` is slot 0 of the frame one step out. A frame is the arguments of a `Lam`, the bindings of a `Let`, or the fields of a matched constructor. Patterns become chains of `Switch` and `IfLit`.

A value of a sum type is usually a constructor value (`eval.Con`: the constructor and its fields as thunks), so `Select` and `Switch` look at the tag directly. A sum value can also be a function in the Scott form (the type system unfolds a sum type into its Scott-encoded function type when it meets one); `Select` then applies the value to the arms.

`Code.show` prints code. `rana.DumpIr FILE TEXT` (a class of the JVM build) prints the code of the globals whose names contain `TEXT`, and `rana.DumpCore FILE TEXT` their core.

## 7. The machine

`eval/Machine.scala` evaluates the code lazily (call-by-need). Every argument is a thunk (`eval.Thunk`): code and environment until it is forced, then its value; a thunk being evaluated is marked, so a value that needs itself stops with a runtime failure instead of looping forever.

The machine does not use the host stack for the program's recursion: it pushes frames on an array of its own, which grows by half when it is full, so the depth of non-tail recursion is limited by memory only. Its registers are a mode (evaluate code, return a value, run a computation, force a thunk) and the current code, environment, value, computation and thunk. The frames:

1. `KUpdate`: store the value in a thunk when it is known. When the frame on top is already an update frame, the new thunk becomes a forwarder to that thunk instead of pushing another frame, so loops through `case` arms run in constant space.
2. `KApply` and `KArgs`: apply the value to more arguments (thunks, or code still to be made into thunks).
3. `KPrim`: evaluate the next strict argument of a built-in function, then call it.
4. `KSwitch`, `KIfLit`, `KSelect`: the matches of section 6, waiting for the value of the scrutinee.
5. `KExec`, `KEffThen`, `KHandle`, `KArm`, `KArmWrap`, `KEffBase`: running `Eff` computations (section 8).

An `Eff` value describes a computation: `pure`, `then`, an operation, a handler or a resumption; nothing happens when it is built. The machine runs it on the same stack: an operation looks for the innermost handler of its effect (not past the innermost `KEffBase`), and the arm receives the arguments and a resumption that holds the captured frames and may be used once. `KEffBase` says which `Io` operations may go to the host: none (`Eff.run`), all (the entry) or only standard input and output (`Test.run-io`).

Because computations run on the machine's own stack, the machine can stop at any host operation and be resumed with its result later (`Machine.pending`, `resume`): the browser build uses this to wait for Promises without JSPI (`tools/test-async-node.mjs`).

When evaluation fails, the thunks being evaluated are restored (`Machine.unwind`), so that a failed test does not affect later tests. Every 65536 steps the machine checks the memory limit (`Runtime.checkMemory`): on the JVM the heap in use after a collection, in the browser the JS heap where it can be measured (eight checks over the limit in a row stop the program), and in a Worker an estimate of 512 bytes per frame of the stack.

## 8. Built-in functions and the prelude

Built-in functions are entries of the table in `eval/Prims.scala`: a name, a number of arguments, the arguments that stay lazy (the others are evaluated before the call) and the function. Their declared types are in `check/PrimSigs.scala`. The functions of `Map`, `Set` and lists are in `eval/Coll.scala` (`Map` and `Set` are weight-balanced trees, Adams' method with delta 3 and ratio 2), the functions of texts, paths and globs in `text/TextFns.scala`, grapheme clusters in `text/Grapheme.scala` (UAX #29, Unicode 18.0 tables generated by `tools/gen_unicode.py`), and the generators of `Random` in `text/TextFns.scala` (`Xoshiro`: xoshiro256\*\* and SplitMix64). `Num` (`eval/Num.scala`) is an exact rational: an integer that fits in a `Long` is a `Small`, every other value a `Ratio` of two big integers from the platform layer.

`eval/Extern.scala` writes and reads the passing format of `extern` (with stacks of its own, so long lists do not use the host stack) and implements `Regex.*` with the standard extension `stdext/regex.wasm`. A `Regex` value keeps the number of its compiled pattern in the extension once it has been used, so a pattern is compiled once.

The prelude is Ranuncula code loaded before every program: `Maybe`, `Result`, the `List` functions, `Fail`, the implementations of `inspect` and `=` for the standard types. Names starting with `#` are internal. `rana doc --prelude` lists the prelude and then the built-in functions with their types.

When choosing where to put a new library function: a function that walks a whole list or text is much faster as a built-in; a function that builds a result lazily or takes functions as arguments is simpler in the prelude.

## 9. The platform layer

Shared code reaches the environment only through `rana.platform.Platform`, an object with the same members in each build (`rana/shared/src/main/scala/rana/platform/Api.scala` has the interfaces):

- `rana/jvm/src/main/scala/rana/platform/Platform.scala`: output, files, processes (`Io.run` through `ProcessBuilder`), the clock (`System.nanoTime`), random bytes (`SecureRandom`), big integers (`java.math.BigInteger`), memory (the heap of the JVM; the default limit is half of the physical memory), and wasm extensions with Chicory (`ChicoryInstance.scala`): a module is translated into JVM bytecode when it is loaded (the native version, which cannot define classes while it runs, interprets it), and the standard extension is translated into classes of the jar when Rana is built (`rana.GenRegexClasses`, `rana.stdext.RegexMachine`). WASI 0.1 for extensions is Chicory's implementation, vendored in `rana/jvm/src/main/java/rana/platform/wasi` and changed so that paths are resolved as wasmtime resolves them.
- `rana/js/src/main/scala/rana/platform/Platform.scala`: output to the events of `run`, no files or processes, `performance.now`, `crypto.getRandomValues`, JS BigInt, the JS heap for the memory limit, and wasm extensions with the host's `WebAssembly` (synchronously, so the browser version is meant to run in a Worker).

### Servers and Workers

A server's entry (`Request -> Eff {..} Response`) is recognised by the checker (`Checker.checkSources`): it infers the entry again at that type, which also selects implementations such as `pure` of `Eff`, checks that the effects left are among `Http`, `Io` and `Fail Error`, and stores the code under a new slot; `Program.server` marks it. `Http.send` is an ordinary effect operation of the prelude; when no `handle` takes it, the machine asks `Machine.hostOps`, which `Driver.Session` sets to `eval/HttpHost` (an action over `Platform.httpSend`). `Server.Instance` runs the entry for one request on a machine of its own (`Session.newMachine`); a `Fail` that reaches the entry ends the request through another host operation. `rana serve` (`rana/jvm/.../Serve.scala`) keeps a pool of instances on virtual threads; `rana bundle --target workers` writes the program with `Snapshot.writeProgram` (the code reachable from the entry, the prelude code first) and a Worker reads it with `Server.read`, without the checker. In a Worker the body is a module Cloudflare compiles, so `tools/dist-workers.mjs` gives the js-string builtins as JS functions, and `web/worker-host.mjs` gives what the browser build otherwise makes with `eval` and the compiled modules (`Platform.wasmLoadStd`).

## 10. Debugging aids

1. `rana check file.rana` prints every definition's type and the implementations it needs.
2. `rana.DumpIr FILE TEXT` and `rana.DumpCore FILE TEXT` print the intermediate code and the core of the globals whose names contain `TEXT` (`java -cp "$(cat rana/jvm/target/classpath.txt)" rana.DumpIr file.rana Main`).
3. `RANA_NO_OPT=1` turns off the simplifier (section 5), `RANA_NO_SNAPSHOT=1` the checked prelude (section 2).
4. `Debug.trace "label" value` prints the label when `value` is evaluated.
5. `rana --max-memory 100M ...` makes runaway programs stop early.

## 11. Measuring performance

1. Wall-clock time: run a program a few times and keep the minimum; small differences are noise. `RANA_TIME=1` prints the time to load and run, `RANA_PHASES=1` the time of each phase of loading (to measure startup).
2. The JIT makes the first run of a program in a process slower than the later ones: `RANA_REPEAT=n` runs a program n times in one process, with the output of all but the last run discarded. `tools/bench.py` runs `bench/*.rana` both ways.
3. Profiles: the JDK's own tools work on `rana.Main`, such as JDK Flight Recorder (`java -XX:StartFlightRecording=filename=rana.jfr -cp ... rana.Main file.rana`, then `jfr print`).
4. A large heap usually means that the program keeps unevaluated thunks alive (see section 15 of the [tutorial](tutorial.md)).

## 12. Common changes

1. **A new error message**: add a line `code<TAB>text<TAB>category` to `docs/messages.tsv` with the next free code of its range, report it in the source with that code followed by its text (what the table marks with `%s` or `%d` may be filled in), and run `python3 tools/gen_messages.py`, which checks the sources against the table and regenerates `docs/errors.md`. CI runs it with `--check`. A code is never reused: a message that is no longer used keeps its line with the category `retired`.
2. **A new built-in function**: add an entry to the table in `eval/Prims.scala` (or `eval/Coll.scala` for collections) with its name, number of arguments, lazy arguments and implementation, and its type to `check/PrimSigs.scala`. The checked prelude is made again by the next build.
3. **A new test**: a file in `tests/cases/` (or `tests/scala-cases/` for a test of this implementation alone) whose first line is `;; expect: value`, `;; error: CODE` or `;; out: line`; `tools/test-cases.sh` runs them. The other suites are listed in [development.md](development.md#tests-and-measurements).
4. **A change to the syntax**: the lexer, the parser, `tools/Fmt.scala` (the formatter must print what the parser reads), `tools/Highlight.scala` (the browser version's `tokenize`), and the tree-sitter grammar in the separate repository.
