;; The start function traps. Made as traps.wasm
(module
  (memory (export "memory") 1)
  (func $start (unreachable))
  (start $start)
  (func (export "ranuncula_abi_version") (result i32) (i32.const 2))
  (func (export "alloc") (param i32) (result i32) (i32.const 64))
  (func (export "f") (param i32 i32) (result i32) (i32.const 0))
)
