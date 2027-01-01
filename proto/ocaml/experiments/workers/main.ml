(* Rana on Cloudflare Workers: the program is loaded once, when the Worker starts; `run` runs its entry again for each
   request and gives back what it writes. *)
open Js_of_ocaml
open Rana
module U = Js.Unsafe

let text s = U.inject (Js.string s)

let guarded f =
  try f () with
  | Diag.Error e -> failwith (Diag.render_err e)
  | Diag.Runtime (code, msg) -> failwith (Diag.render_runtime code msg)
  | Rt.Entry_failed msg -> failwith ("failed: " ^ msg)

let load source =
  let program = guarded (fun () -> Driver.load [ ("app.rana", Js.to_string source) ] "." Run) in
  let run () =
    let out = Buffer.create 256 in
    Rt.out := Buffer.add_string out;
    Rt.err := Buffer.add_string out;
    (match guarded (fun () -> Driver.run_entry program) with
     | Shown s -> Buffer.add_string out s
     | Ran -> ());
    text (Buffer.contents out)
  in
  U.inject (Js.wrap_callback run)

let () =
  (* a Worker has 128 MB; its host does not tell the size of the heap *)
  Rt.max_memory := 64e6;
  Machine.count_live := true;
  Rana_host.Host.set ();
  (* given by worker.mjs *)
  ignore (U.fun_call (U.get U.global (Js.string "__ranaReady")) [| U.inject (Js.wrap_callback load) |])
