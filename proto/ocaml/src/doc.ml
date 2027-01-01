(* `rana doc`: the `;;;` comments on the lines right before a definition, with its name and type, as Markdown. A port of
   rana.tools.Doc of the Scala implementation. ~prelude documents the prelude (without internal `#` names) and the
   built-in functions instead. Private names, which start with `_`, are left out unless ~with_private. *)
open Syntax

(* the `;;;` lines right before the line of an offset; none if something else than `type` or `alias` is before it on its
   line *)
let doc_above cps off =
  let rec line_start k = if k > 0 && cps.(k - 1) <> 10 then line_start (k - 1) else k in
  let rec above stop docs =
    (* stop: the start of a line *)
    if stop = 0 then docs
    else
      let a = line_start (stop - 1) in
      let l = String.trim (Cp.slice cps a (stop - 1)) in
      if String.starts_with ~prefix:";;;" l then
        let k = if String.length l > 3 && l.[3] = ' ' then 4 else 3 in
        above a (String.sub l k (String.length l - k) :: docs)
      else docs
  in
  let start = line_start off in
  match String.trim (Cp.slice cps start off) with "" | "type" | "alias" -> above start [] | _ -> []

type def = { path : string list; name : string; off : int; ctors : string list option (* of a type *) }

(* the definitions, with the namespaces they are in; those outside a namespace are in `loose` *)
let definitions loose items =
  let rec go path = function
    | IValue (n, p, _, _) | IAnn (n, p, _, _, _) | IImpl (n, p, _, _) -> [ { path; name = n; off = p.off; ctors = None } ]
    | IType d -> [ { path; name = d.tname; off = d.tpos.off; ctors = Some (List.map (fun k -> k.cn) d.ctors) } ]
    | IAlias (n, p, _, _, _) -> [ { path; name = n; off = p.off; ctors = Some [] } ]
    | INs (n, _, items) -> List.concat_map (go (path @ String.split_on_char '.' n)) items
    | _ -> []
  in
  List.concat_map (fun it -> go (match it with INs _ -> [] | _ -> loose) it) items

let hidden n = n = "" || String.contains n '#'

let built_ins seen =
  let ns n = match String.rindex_opt n '.' with None -> "" | Some k -> String.sub n 0 k in
  let all =
    List.filter_map (fun (n, t, _, _) -> if hidden n || Hashtbl.mem seen n then None else Some (n, t)) Prim_sigs.list
    |> List.sort_uniq compare
    |> List.stable_sort (fun (a, _) (b, _) -> compare (ns a) (ns b))
  in
  let last = ref None in
  "\n# Built-in functions\n\nImplemented inside Rana. Their types are shown as declared.\n"
  ^ String.concat ""
      (List.map
         (fun (n, t) ->
           let space = ns n in
           let head =
             if !last = Some space then ""
             else Printf.sprintf "\n## %s\n\n" (if space = "" then "Without a namespace" else "Namespace `" ^ space ^ "`")
           in
           last := Some space;
           Printf.sprintf "%s- `%s: %s`\n" head n t)
         all)

(* one source. types: the lines `rana check` shows for a full name *)
let source ~title ~loose ~internal ~with_private types (name, text) =
  let src = Source.make name text in
  let defs = definitions loose (Driver.parse ~internal src) in
  (* the text before either the annotation or the definition is used *)
  let docs = Hashtbl.create 64 in
  let first =
    List.filter
      (fun d ->
        let full = String.concat "." (d.path @ [ d.name ]) in
        let above = doc_above src.cps d.off in
        match Hashtbl.find_opt docs full with
        | Some [] -> Hashtbl.replace docs full above; false
        | Some _ -> false
        | None when d.name.[0] = '#' || ((not with_private) && d.name.[0] = '_') -> false
        | None -> Hashtbl.add docs full above; true)
      defs
  in
  let b = Buffer.create 4096 in
  let add fmt = Printf.bprintf b fmt in
  add "# %s\n" title;
  let show full ts = if ts = [] then add "%s\n" full else List.iter (add "%s: %s\n" full) ts in
  ignore
    (List.fold_left
       (fun space d ->
         if d.path <> [] && d.path <> space then add "\n## Namespace `%s`\n" (String.concat "." d.path);
         let full n = String.concat "." (d.path @ [ n ]) in
         let name = full d.name in
         add "\n### `%s`\n\n```\n" d.name;
         (match d.ctors with
          | None -> show name (types name)
          | Some ctors ->
            add "%s: Type\n" name;
            (* a constructor may have the name of its type, whose line is there already *)
            List.iter (fun c -> show (full c) (List.filter (( <> ) "Type") (types (full c)))) ctors);
         add "```\n";
         (match Hashtbl.find docs name with
          | [] -> ()
          | ls -> add "\n%s\n" (String.concat "\n" (List.map Diag.safe ls)));
         if d.path <> [] then d.path else space)
       [] first);
  (Buffer.contents b, docs)

let prelude ~with_private =
  let _, c = Driver.fresh_checker () in
  let types n = Option.to_list (Checker.prelude_type c n) in
  let text, seen =
    source ~title:"Prelude" ~loose:[] ~internal:true ~with_private types ("prelude.rana", Prelude_source.text)
  in
  text ^ built_ins seen

let sources ~with_private srcs base_dir =
  let l = Driver.load srcs base_dir Check in
  let types n = List.filter_map (fun (m, t) -> if m = n then Some t else None) l.report in
  let libs = List.map (fun f -> (f, Platform.read_bytes f)) l.lib_files in
  let loose = if List.length srcs = 1 then [ "Main" ] else [] in
  String.concat ""
    (List.map
       (fun (name, text) ->
         fst (source ~title:(Diag.escape name) ~loose ~internal:false ~with_private types (name, text)))
       (srcs @ libs))
