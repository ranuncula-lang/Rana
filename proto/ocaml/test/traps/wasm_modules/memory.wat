;; The memory is imported. Made as traps.wasm
(module
  (import "env" "memory" (memory 1))
  (export "memory" (memory 0))
  (func (export "ranuncula_abi_version") (result i32) (i32.const 2))
  (func (export "alloc") (param i32) (result i32) (i32.const 64))
  (func (export "f") (param i32 i32) (result i32) (i32.const 0))
)
