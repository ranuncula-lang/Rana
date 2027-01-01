;; the OCaml function rana_fetch of main.ml, by rana_fetch_js of wait.js; only wasm may be between the two for JSPI
(module
   (import "env" "wrap" (func $wrap (param anyref) (result (ref eq))))
   (import "env" "unwrap" (func $unwrap (param (ref eq)) (result anyref)))
   (import "js" "rana_fetch_js" (func $fetch (param anyref anyref anyref anyref) (result anyref)))
   (func (export "rana_fetch") (param $m (ref eq)) (param $u (ref eq)) (param $h (ref eq)) (param $b (ref eq)) (result (ref eq))
      (call $wrap
         (call $fetch (call $unwrap (local.get $m)) (call $unwrap (local.get $u)) (call $unwrap (local.get $h))
            (call $unwrap (local.get $b))))))
