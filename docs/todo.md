# Later work

## Regex: reusable compiled patterns (decided after stage 2, answer to P3)

- Standard extensions are exempt from "a fresh state for each call": they may keep state as long
  as the results do not change. (The reference would gain one sentence saying so.)
- A `Regex` value carries the number of its compiled pattern; regex.wasm gets new internal
  functions that compile once and match by number. The user-visible `Regex.*` types do not change.
- `compile` is not declared with `Io`.

## User extensions: cost of a fresh instance

A fresh Chicory instance per call costs about 0.4 ms (the module itself is translated once).
Idea: keep a snapshot of the initial linear memory and globals, and write it back into one
instance before each call instead of instantiating again.

## Limits of stage 2 (to be removed by the type checker, stage 3)

- Per-type implementations are chosen at run time: a group's dispatcher looks at the run-time
  type of the first argument whose declared type has the hole. Derived implementations are left
  to the structural built-ins. `inspect @T` written by the user is refused (E0532), because
  `inspect` has no declaration with a hole yet.
- No type errors (E04xx/E05xx that need types), no exhaustiveness check, no warnings that need
  types (W0002–W0005, W0007, W0008).
- Most of the standard library is missing (about 190 of the OCaml cases stop at E0447).
- Regex literals are not validated (E0323); `#extern` is a stub that fails at run time.
- `inspect` does not yet escape invisible characters in text (`\u{3000}` and the like).
