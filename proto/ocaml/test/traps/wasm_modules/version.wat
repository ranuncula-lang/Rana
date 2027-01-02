;; ranuncula_abi_version traps. Made as traps.wasm
(module
  (memory (export "memory") 1)
  (func (export "ranuncula_abi_version") (result i32) (unreachable))
  (func (export "alloc") (param i32) (result i32) (i32.const 64))
  (func (export "f") (param i32 i32) (result i32) (i32.const 0))
)
