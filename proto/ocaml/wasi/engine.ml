(* `extern` with the reference interpreter of the WebAssembly specification (opam package wasm, in OCaml). *)
open Wasm

let trap m = raise (Rana.Wasm_host.Trap m)
let i32 n = Values.Num (I32 (Int32.of_int n))

let make bytes =
  let m =
    match Decode.decode "module" bytes with
    | m -> (try Valid.check_module m; m with Valid.Invalid (_, e) -> raise (Rana.Wasm_host.Bad e))
    | exception Decode.Code (_, e) -> raise (Rana.Wasm_host.Bad e)
  in
  fun (wasi : Rana.Wasm_host.wasi option) ->
    let mem = ref None in
    let memory () = match !mem with Some x -> x | None -> trap "the module does not export memory" in
    let bound f = try f () with Memory.Bounds -> invalid_arg "memory" in
    let addr p = Int64.logand (Int64.of_int p) 0xffffffffL in
    let read p n = bound (fun () ->
      if Int64.add (addr p) (Int64.of_int n) > Memory.bound (memory ()) then invalid_arg "memory";
      Memory.load_bytes (memory ()) (addr p) n) in
    let write p s = bound (fun () -> Memory.store_bytes (memory ()) (addr p) s) in
    let import (im : Ast.import) =
      let { Ast.module_name; item_name; idesc } = im.it in
      let mn = Utf8.encode module_name and n = Utf8.encode item_name in
      match idesc.it with
      | FuncImport t ->
        let (Types.FuncType (_, rs) as ty) = Ast.(Lib.List32.nth m.it.types t.it).it in
        let f args =
          match wasi with
          | Some w when mn = "wasi_snapshot_preview1" ->
            let a = Array.of_list (List.map (function Values.Num (I32 x) -> Int32.to_int x | Num (I64 x) -> Int64.to_int x | _ -> 0) args) in
            let r = Rana.Wasm_host.wasi_call w n a ~read ~write in
            if rs = [] then [] else [ i32 r ]
          | _ -> trap (Printf.sprintf "the import %s.%s is not provided" mn n)
        in
        Instance.ExternFunc (Func.alloc_host ty f)
      | _ -> trap "only functions can be imported"
    in
    let guard f =
      try f () with
      | Eval.Trap (_, e) | Eval.Exhaustion (_, e) | Eval.Crash (_, e) | Eval.Link (_, e) -> raise (Rana.Wasm_host.trap e)
      | Stack_overflow -> raise (Rana.Wasm_host.trap "stack overflow")
    in
    let inst = guard (fun () -> Eval.init m (List.map import m.it.imports)) in
    (match Instance.export inst (Utf8.decode "memory") with Some (ExternMemory x) -> mem := Some x | _ -> ());
    let call name args =
      match Instance.export inst (Utf8.decode name) with
      | Some (ExternFunc f) -> (
        match guard (fun () -> Eval.invoke f (List.map i32 args)) with
        | [ Num (I32 r) ] -> Int32.to_int r
        | _ -> 0)
      | _ -> trap ("the module does not export the function " ^ name)
    in
    { Rana.Wasm_host.call; read; write; close = ignore }
