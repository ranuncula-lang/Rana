(* rana bundle --target workers: writes the files of a Cloudflare Worker. Those that do not depend on the program are in
   lib/workers (../build-wasm.sh makes them). *)
open Rana
open Cli

let usage = "usage: rana bundle --target workers [--out DIR] [--name NAME] [FILE | DIR]"
let sf = Printf.sprintf

(* beside the folder of `rana`, as in a release, or in it, as build-wasm.sh leaves it *)
let runtime () =
  let program = try Unix.realpath Sys.executable_name with Unix.Unix_error _ -> Sys.executable_name in
  let folder = Filename.dirname program in
  let there d = Platform.is_dir d in
  match List.find_opt there (List.map (fun d -> Filename.concat d "lib/workers") [ Filename.dirname folder; folder ]) with
  | None ->
    cli_error "E0812" "the files of the Worker runtime are not found (a release bundle has them in lib/workers)"
  | Some d ->
    if (try Platform.read_bytes (Filename.concat d "version") with Sys_error _ -> "") <> Bundle_id.text then
      cli_error "E0812" (sf "the files of the Worker runtime in %s are of another version of Rana" d);
    d

let rec make_dirs d =
  if not (Platform.is_dir d) then begin
    make_dirs (Filename.dirname d);
    Sys.mkdir d 0o777
  end

let worker files modules =
  let imports = String.concat "" (List.mapi (fun i (m, _) -> sf "import m%d from \"./%s\";\nmodules[\"%s\"] = m%d;\n" i m m i) modules) in
  sf
    {|// Made by rana bundle --target workers (Rana %s) from %s.
// The checked program (program.bin) is read once, when the Worker starts; each request runs its entry.
import { start } from "./host.mjs";
import "./rana_worker.js";
import program from "./program.bin";
const modules = {};
%s
const handle = await start(new Uint8Array(program), modules, (s) => console.log(s), (s) => console.error(s));

// statuses whose responses have no body
const noBody = new Set([204, 205, 304]);

export default {
  async fetch(request) {
    const u = new URL(request.url);
    const body = new Uint8Array(await request.arrayBuffer());
    try {
      const r = await handle(request.method, u.pathname + u.search, [...request.headers], body);
      return new Response(noBody.has(r.status) || request.method === "HEAD" ? null : r.body, { status: r.status, headers: r.headers });
    } catch (e) {
      console.error(String(e));
      return new Response("Internal Server Error\n", { status: 500, headers: { "content-type": "text/plain; charset=utf-8" } });
    }
  },
};
|}
    Driver.version
    (String.concat ", " (List.map Filename.basename files))
    imports

let config name =
  sf
    {|name = "%s"
main = "worker.mjs"
compatibility_date = "2026-12-01"
# program.bin is read as bytes; the .wasm files are modules that Cloudflare compiles (CompiledWasm)
rules = [{ type = "Data", globs = ["**/*.bin"], fallthrough = true }]
|}
    name

(* each character that ok refuses becomes c *)
let cleaned ok c s =
  let b = Buffer.create (String.length s) in
  Cp.iter (fun x -> Buffer.add_char b (if x < 128 && ok (Char.chr x) then Char.chr x else c)) s;
  Buffer.contents b

let main args =
  let target = ref None and out = ref "worker" and name = ref None in
  let rec options = function
    | ("-h" | "--help") :: _ -> errln usage; exit 0
    | "--target" :: t :: r -> target := Some t; options r
    | "--out" :: d :: r -> out := d; options r
    | "--name" :: n :: r -> name := Some n; options r
    | r -> r
  in
  let rest = options args in
  (match !target with
  | Some "workers" -> ()
  | Some t -> cli_error ~usage "E0813" (sf "unknown target: %s (the target is `workers`)" t)
  | None -> cli_error ~usage "E0816" "write the target: `--target workers`");
  let file =
    match rest with
    | [] -> None
    | a :: _ when String.starts_with ~prefix:"-" a -> cli_error ~usage "E0801" ("unknown option: " ^ a)
    | [ f ] -> Some f
    | _ -> cli_error ~usage "E0815" "rana bundle takes one FILE or DIR"
  in
  let runtime = runtime () in
  let sources, base = sources_of ~usage file in
  let warn l = List.iter (fun w -> errln (Diag.render_warn w)) l in
  (* the files of `extern`, in the order of their use in the program: the name in the Worker and the path *)
  let modules = ref [] in
  let program =
    try
      let l = Driver.load sources base Serve in
      warn l.warnings;
      let externs = Hashtbl.fold (fun k (x : Extern.spec) l -> (Scanf.sscanf k "#extern:%d" Fun.id, x) :: l) Extern.specs [] in
      let externs = List.map snd (List.sort (fun (a, _) (b, _) -> compare a b) externs) in
      List.iter
        (fun (x : Extern.spec) ->
          match x.m.info.imports with
          | (m, n) :: _ ->
            cli_error "E0814"
              (sf "the module `%s` of `%s` imports `%s.%s`; a Worker cannot provide imports such as WASI" x.shown x.what m n)
          | [] -> ())
        externs;
      let path (x : Extern.spec) = Platform.join base x.shown in
      let file_of x =
        let p = path x in
        match List.find_opt (fun (_, q) -> q = p) !modules with
        | Some (m, _) -> m
        | None ->
          let ok = function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '.' | '_' | '-' -> true | _ -> false in
          let m = sf "ext/%d-%s" (List.length !modules) (cleaned ok '_' (Filename.basename p)) in
          modules := !modules @ [ (m, p) ];
          m
      in
      List.iter (fun x -> ignore (file_of x)) externs;
      Bundle.write l file_of
    with Diag.Error e ->
      warn e.warnings;
      errln (Diag.render_err e);
      exit 2
  in
  let modules = !modules and out = !out in
  let write name s = Out_channel.with_open_bin (Filename.concat out name) (fun c -> output_string c s) in
  (try
     make_dirs (if modules = [] then out else Filename.concat out "ext");
     List.iter
       (fun f -> write f (Platform.read_bytes (Filename.concat runtime f)))
       [ "rana.wasm"; "rana_worker.js"; "host.mjs" ];
     write "program.bin" program;
     List.iter (fun (m, p) -> write m (Platform.read_bytes p)) modules;
     write "worker.mjs" (worker (List.map fst sources) modules);
     if not (Platform.exists (Filename.concat out "wrangler.toml")) then begin
       let name =
         match !name with
         | Some n -> n
         | None -> (
           match Filename.basename (Path_fns.normalize (Platform.join (Sys.getcwd ()) out)) with
           | "/" -> "rana-worker"
           | n -> n)
       in
       let ok = function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false in
       write "wrangler.toml" (config (cleaned ok '-' (String.lowercase_ascii name)))
     end
   with Sys_error m -> raise (Rt.Output_failed (out, m)));
  errln
    (sf "rana bundle: wrote %s (program.bin %d bytes%s); deploy it with `npx wrangler deploy` in that folder" out
       (String.length program)
       (if modules = [] then "" else sf ", %d extern modules" (List.length modules)))
