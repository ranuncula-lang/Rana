(* `extern` on a JavaScript host: its WebAssembly objects run the module. *)
open Js_of_ocaml
module U = Js.Unsafe

let global n = U.get U.global (Js.string n)
let wasm = global "WebAssembly"
(* the instances of m, a WebAssembly.Module *)
let instances m =
  let import_list = Array.to_list (Js.to_array (U.meth_call (U.get wasm (Js.string "Module")) "imports" [| m |])) in
  fun (wasi : Rana.Wasm_host.wasi option) ->
    let inst = ref U.(inject Js.null) and left = ref None in
    let export n = U.get (U.get !inst (Js.string "exports")) (Js.string n) in
    (* wasm code cannot catch the trap of another module: JavaScript does *)
    let guarded f args =
      let r = U.fun_call
          (U.js_expr "(function (f, a) { try { return [true, f(...a)] } catch (e) { return [false, String(e.message)] } })")
          [| U.inject f; U.inject (Js.array args) |] in
      if Js.to_bool (U.get r 0) then U.get r 1
      else match !left with
        | Some x -> left := None; raise x
        | None -> raise (Rana.Wasm_host.trap (Js.to_string (U.get r 1)))
    in
    let view p n =
      let buf = U.get (export "memory") (Js.string "buffer") in
      try U.new_obj (global "Uint8Array") [| buf; U.inject (Js.number_of_float (Int32.to_float (Int32.of_int p))); U.inject n |]
      with Js_error.Exn _ -> invalid_arg "memory"
    in
    let read p n = Bytes.to_string (Typed_array.Bytes.of_uint8Array (view p n)) in
    let write p s =
      ignore (U.meth_call (view p (String.length s)) "set" [| U.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string s)) |]) in
    let imports = U.obj [||] in
    List.iter
      (fun im ->
        let s k = Js.to_string (U.get im (Js.string k)) in
        let mn = s "module" and n = s "name" in
        let f args =
          let a = Array.map (fun x -> int_of_float (Js.float_of_number (U.fun_call (U.js_expr "Number") [| U.inject x |]))) (Js.to_array args) in
          match
            match wasi with
            | Some w when mn = "wasi_snapshot_preview1" -> Rana.Wasm_host.wasi_call w n a ~read ~write
            | _ -> raise (Rana.Wasm_host.Trap ("the import " ^ mn ^ "." ^ n ^ " is not provided"))
          with
          | r -> U.inject r
          | exception x ->
            left := Some x;
            U.fun_call (U.js_expr "(function () { throw new Error('host') })") [||]
        in
        let g = U.fun_call (U.js_expr "(function (f) { return function (...a) { return f(a) } })") [| U.inject (Js.wrap_callback f) |] in
        let o = match Js.Optdef.to_option (U.get imports (Js.string mn)) with
          | Some o -> o | None -> let o = U.obj [||] in U.set imports (Js.string mn) o; o in
        U.set o (Js.string n) g)
      import_list;
    inst := guarded (U.js_expr "(function (m, i) { return new WebAssembly.Instance(m, i) })") [| m; imports |];
    { Rana.Wasm_host.read; write; close = ignore;
      call =
        (fun f a ->
          let r = guarded (export f) (Array.of_list (List.map (fun n -> U.inject n) a)) in
          if Js.Optdef.test r then Int32.to_int (Int32.of_float (Js.float_of_number r)) else 0) }

let engine bytes =
  let data = U.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string bytes)) in
  match U.new_obj (U.get wasm (Js.string "Module")) [| data |] with
  | m -> instances m
  | exception Js_error.Exn e -> raise (Rana.Wasm_host.Bad (Js_error.message e))
