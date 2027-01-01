(* The types of the built-ins, their number of arguments and their tags (see Prims.call). Generated from rana/shared/.../check/PrimSigs.scala of the
   Scala implementation (0.16.3). *)
open Value

let list : (string * string * int * op) list =
  [
    ("#Array.length", "Array a -> Num", 1, Array_length);
    ("#Array.to-list", "Array a -> List a", 1, Array_to_list);
    ("#Bytes.compare", "Bytes -> Bytes -> Order", 2, Bytes_compare);
    ("#Bytes.concat", "Bytes -> Bytes -> Bytes", 2, Bytes_concat);
    ("#Bytes.eq?", "Bytes -> Bytes -> Bool", 2, Bytes_eq_is);
    ("#Bytes.inspect", "Bytes -> Text", 1, Bytes_inspect);
    ("#Bytes.length", "Bytes -> Num", 1, Bytes_length);
    ("#Eff.add-io", "Eff {..r} a -> Eff {Io ..r} a", 1, Eff_add_io);
    ("#Eff.pure", "a -> Eff r a", 1, Eff_pure);
    ("#Eff.then", "Eff r a -> (a -> Eff r b) -> Eff r b", 2, Eff_then);
    ("#Float.abs", "Float -> Float", 1, Float_abs);
    ("#Float.add", "Float -> Float -> Float", 2, Float_add);
    ("#Float.div", "Float -> Float -> Float", 2, Float_div);
    ("#Float.eq?", "Float -> Float -> Bool", 2, Float_eq_is);
    ("#Float.ge?", "Float -> Float -> Bool", 2, Float_ge_is);
    ("#Float.gt?", "Float -> Float -> Bool", 2, Float_gt_is);
    ("#Float.inf", "Float", 0, Float_inf);
    ("#Float.inspect", "Float -> Text", 1, Float_inspect);
    ("#Float.le?", "Float -> Float -> Bool", 2, Float_le_is);
    ("#Float.lt?", "Float -> Float -> Bool", 2, Float_lt_is);
    ("#Float.mod", "Float -> Float -> Float", 2, Float_mod);
    ("#Float.mul", "Float -> Float -> Float", 2, Float_mul);
    ("#Float.nan", "Float", 0, Float_nan);
    ("#Float.neg", "Float -> Float", 1, Float_neg);
    ("#Float.pow", "Float -> Float -> Float", 2, Float_pow);
    ("#Float.sub", "Float -> Float -> Float", 2, Float_sub);
    ("#Float.to-text", "Float -> Text", 1, Float_to_text);
    ("#Io.all", "List (Eff r a) -> Eff r (List a)", 1, All_io);
    ("#Io.fetch", "Text -> Eff {Io (Fail Error)} Text", 1, Missing "#Io.fetch");
    ("#Io.seed", "Io Seed", 0, Io_seed);
    ("#Io.sleep", "Num -> Io Unit", 1, Io_sleep);
    ("#Json.of-float", "Float -> Json.Json", 1, Json_of_float);
    ("#Json.parse", "Text -> Result Error Json.Json", 1, Json_parse);
    ("#Json.write", "Json.Json -> Text", 1, Json_write);
    ("#Json.write-pretty", "Json.Json -> Text", 1, Json_write_pretty);
    ("#List.back-info", "Num -> List a -> Pair Num (List a)", 2, List_back_info);
    ("#List.best", "(a -> a -> Order) -> Num -> List a -> Maybe a", 3, List_best);
    ("#List.concat", "List (List a) -> List a", 1, List_concat);
    ("#List.filter", "(a -> Bool) -> List a -> List a", 2, List_filter);
    ("#List.fold", "(b -> a -> b) -> b -> List a -> b", 3, List_fold);
    ("#List.length", "List a -> Num", 1, List_length);
    ("#List.map", "(a -> b) -> List a -> List b", 2, List_map);
    ("#List.range-until", "Num -> Num -> List Num", 2, List_range_until);
    ("#List.reverse", "List a -> List a", 1, List_reverse);
    ("#List.unique", "(a -> a -> Order) -> Set a -> List a -> List a", 3, List_unique);
    ("#Map.filter", "(v -> Bool) -> Map k v -> Map k v", 2, Map_filter);
    ("#Map.filter-with-key", "(k -> v -> Bool) -> Map k v -> Map k v", 2, Map_filter_with_key);
    ("#Map.from-list", "(k -> k -> Order) -> List (Pair k v) -> Map k v", 2, Map_from_list);
    ("#Map.from-list-with", "(k -> k -> Order) -> (v -> v -> v) -> List (Pair k v) -> Map k v", 3, Map_from_list_with);
    ("#Map.get", "(k -> k -> Order) -> k -> Map k v -> Maybe v", 3, Map_get);
    ("#Map.has?", "(k -> k -> Order) -> k -> Map k v -> Bool", 3, Map_has_is);
    ("#Map.insert", "(k -> k -> Order) -> k -> v -> Map k v -> Map k v", 4, Map_insert);
    ("#Map.insert-with", "(k -> k -> Order) -> (v -> v -> v) -> k -> v -> Map k v -> Map k v", 5, Map_insert_with);
    ("#Map.map", "(v -> w) -> Map k v -> Map k w", 2, Map_map);
    ("#Map.map-with-key", "(k -> v -> w) -> Map k v -> Map k w", 2, Map_map_with_key);
    ("#Map.remove", "(k -> k -> Order) -> k -> Map k v -> Map k v", 3, Map_remove);
    ("#Map.size", "Map k v -> Num", 1, Map_size);
    ("#Map.union-with", "(k -> k -> Order) -> (v -> v -> v) -> Map k v -> Map k v -> Map k v", 4, Map_union_with);
    ("#Map.update", "(k -> k -> Order) -> (Maybe v -> Maybe v) -> k -> Map k v -> Map k v", 4, Map_update);
    ("#Map.values", "Map k v -> List v", 1, Map_values);
    ("#Math.ceil", "Float -> Float", 1, Math_ceil);
    ("#Math.cos", "Float -> Float", 1, Math_cos);
    ("#Math.e", "Float", 0, Math_e);
    ("#Math.exp", "Float -> Float", 1, Math_exp);
    ("#Math.floor", "Float -> Float", 1, Math_floor);
    ("#Math.log", "Float -> Float", 1, Math_log);
    ("#Math.pi", "Float", 0, Math_pi);
    ("#Math.round", "Float -> Float", 1, Math_round);
    ("#Math.round-away", "Float -> Float", 1, Math_round_away);
    ("#Math.sin", "Float -> Float", 1, Math_sin);
    ("#Math.sqrt", "Float -> Float", 1, Math_sqrt);
    ("#Math.tan", "Float -> Float", 1, Math_tan);
    ("#Num.add", "Num -> Num -> Num", 2, Num_add);
    ("#Num.ceil", "Num -> Num", 1, Num_ceil);
    ("#Num.compare", "Num -> Num -> Order", 2, Num_compare);
    ("#Num.divide", "Num -> Num -> Num", 2, Num_divide);
    ("#Num.eq?", "Num -> Num -> Bool", 2, Num_eq_is);
    ("#Num.floor", "Num -> Num", 1, Num_floor);
    ("#Num.ge?", "Num -> Num -> Bool", 2, Num_ge_is);
    ("#Num.gt?", "Num -> Num -> Bool", 2, Num_gt_is);
    ("#Num.le?", "Num -> Num -> Bool", 2, Num_le_is);
    ("#Num.lt?", "Num -> Num -> Bool", 2, Num_lt_is);
    ("#Num.mod", "Num -> Num -> Num", 2, Num_mod);
    ("#Num.mul", "Num -> Num -> Num", 2, Num_mul);
    ("#Num.neg", "Num -> Num", 1, Num_neg);
    ("#Num.pow", "Num -> Num -> Num", 2, Num_pow);
    ("#Num.round", "Num -> Num", 1, Num_round);
    ("#Num.round-away", "Num -> Num", 1, Num_round_away);
    ("#Num.sub", "Num -> Num -> Num", 2, Num_sub);
    ("#Num.to-text", "Num -> Text", 1, Num_to_text);
    ("#Num.trunc", "Num -> Num", 1, Num_trunc);
    ("#Random.float", "Seed -> Pair Float Seed", 1, Random_float);
    ("#Random.int", "Num -> Num -> Seed -> Pair Num Seed", 3, Random_int);
    ("#Regex.checked", "Text -> Regex", 1, Regex_checked);
    ("#Regex.pattern", "Regex -> Text", 1, Regex_pattern);
    ("#Set.difference", "(a -> a -> Order) -> Set a -> Set a -> Set a", 3, Set_difference);
    ("#Set.filter", "(a -> Bool) -> Set a -> Set a", 2, Set_filter);
    ("#Set.fold", "(b -> a -> b) -> b -> Set a -> b", 3, Set_fold);
    ("#Set.from-list", "(a -> a -> Order) -> List a -> Set a", 2, Set_from_list);
    ("#Set.has?", "(a -> a -> Order) -> a -> Set a -> Bool", 3, Set_has_is);
    ("#Set.insert", "(a -> a -> Order) -> a -> Set a -> Set a", 3, Set_insert);
    ("#Set.intersection", "(a -> a -> Order) -> Set a -> Set a -> Set a", 3, Set_intersection);
    ("#Set.remove", "(a -> a -> Order) -> a -> Set a -> Set a", 3, Set_remove);
    ("#Set.size", "Set a -> Num", 1, Set_size);
    ("#Set.subset?", "(a -> a -> Order) -> Set a -> Set a -> Bool", 3, Set_subset_is);
    ("#Set.to-list", "Set a -> List a", 1, Set_to_list);
    ("#Set.union", "(a -> a -> Order) -> Set a -> Set a -> Set a", 3, Set_union);
    ("#Test.eq-reason", "Text -> Text -> Text -> Text", 3, Test_eq_reason);
    ("#Text.compare", "Text -> Text -> Order", 2, Text_compare);
    ("#Text.concat", "Text -> Text -> Text", 2, Text_concat);
    ("#Text.empty?", "Text -> Bool", 1, Text_empty_is);
    ("#Text.eq?", "Text -> Text -> Bool", 2, Text_eq_is);
    ("#Text.ge?", "Text -> Text -> Bool", 2, Text_ge_is);
    ("#Text.gt?", "Text -> Text -> Bool", 2, Text_gt_is);
    ("#Text.le?", "Text -> Text -> Bool", 2, Text_le_is);
    ("#Text.length", "Text -> Num", 1, Text_length);
    ("#Text.lt?", "Text -> Text -> Bool", 2, Text_lt_is);
    ("#Text.quote", "Text -> Text", 1, Text_quote);
    ("#Text.reverse", "Text -> Text", 1, Text_reverse);
    ("#Time.of-ms", "Num -> Num -> Time.DateTime", 2, Time_of_ms);
    ("#Time.parse-iso", "Text -> Result Error Num", 1, Time_parse_iso);
    ("#Time.to-ms", "Num -> Time.DateTime -> Result Error Num", 2, Time_to_ms);
    ("#Time.weekday", "Time.DateTime -> Num", 1, Time_weekday);
    ("#Time.write-iso", "Num -> Num -> Text", 2, Time_write_iso);
    ("#Url.decode", "Text -> Result Error Text", 1, Url_decode);
    ("#Url.encode", "Text -> Text", 1, Url_encode);
    ("#Url.parse", "Text -> Result Error Url.Url", 1, Url_parse);
    ("#Url.segments", "Text -> List Text", 1, Url_segments);
    ("#Url.write", "Url.Url -> Text", 1, Url_write);
    ("#entry-failed", "Text -> Io a", 1, Entry_failed);
    ("#inspect-field", "Text -> Text", 1, Inspect_field);
    ("#strict", "a -> b -> b", 2, Strict);
    ("Array.empty", "Array a", 0, Array_empty);
    ("Array.get", "Num -> Array a -> Maybe a", 2, Array_get);
    ("Array.of", "List a -> Array a", 1, Array_of);
    ("Array.push", "a -> Array a -> Array a", 2, Array_push);
    ("Array.set", "Num -> a -> Array a -> Maybe (Array a)", 3, Array_set);
    ("Bytes.get", "Num -> Bytes -> Maybe Num", 2, Bytes_get);
    ("Bytes.of", "List Num -> Bytes", 1, Bytes_of);
    ("Bytes.of-hex", "Text -> Result Error Bytes", 1, Bytes_of_hex);
    ("Bytes.of-text", "Text -> Bytes", 1, Bytes_of_text);
    ("Bytes.slice", "Num -> Num -> Bytes -> Maybe Bytes", 3, Bytes_slice);
    ("Bytes.to-hex", "Bytes -> Text", 1, Bytes_to_hex);
    ("Bytes.to-nums", "Bytes -> List Num", 1, Bytes_to_nums);
    ("Bytes.to-text", "Bytes -> Result Error Text", 1, Bytes_to_text);
    ("Debug.trace", "Text -> a -> a", 2, Debug_trace);
    ("Eff.run", "Eff {} a -> a", 1, Eff_run);
    ("Float.to-fixed", "Num -> Float -> Text", 2, Float_to_fixed);
    ("Float.to-num", "Float -> Num", 1, Float_to_num);
    ("Float.total-compare", "Float -> Float -> Order", 2, Float_total_compare);
    ("Io.args", "Io (List Text)", 0, Io_args);
    ("Io.current-dir", "Io Text", 0, Io_current_dir);
    ("Io.dir?", "Text -> Io Bool", 1, Io_dir_is);
    ("Io.env", "Text -> Io (Maybe Text)", 1, Io_env);
    ("Io.eprint", "Text -> Io Unit", 1, Io_eprint);
    ("Io.eprintln", "Text -> Io Unit", 1, Io_eprintln);
    ("Io.exists?", "Text -> Io Bool", 1, Io_exists_is);
    ("Io.exit", "Num -> Io a", 1, Io_exit);
    ("Io.file?", "Text -> Io Bool", 1, Io_file_is);
    ("Io.glob", "Text -> Eff {Io (Fail Error)} (List Text)", 1, Io_glob);
    ("Io.list-dir", "Text -> Eff {Io (Fail Error)} (List Text)", 1, Io_list_dir);
    ("Io.make-dir", "Text -> Eff {Io (Fail Error)} Unit", 1, Io_make_dir);
    ("Io.monotonic", "Io Num", 0, Io_monotonic);
    ("Io.now", "Io Num", 0, Io_now);
    ("Io.print", "Text -> Io Unit", 1, Io_print);
    ("Io.println", "Text -> Io Unit", 1, Io_println);
    ("Io.read-all", "Io Text", 0, Io_read_all);
    ("Io.read-all-bytes", "Io Bytes", 0, Io_read_all_bytes);
    ("Io.read-bytes", "Text -> Eff {Io (Fail Error)} Bytes", 1, Io_read_bytes);
    ("Io.read-file", "Text -> Eff {Io (Fail Error)} Text", 1, Io_read_file);
    ("Io.read-line", "Io (Maybe Text)", 0, Io_read_line);
    ("Io.real-path", "Text -> Eff {Io (Fail Error)} Text", 1, Io_real_path);
    ("Io.remove-file", "Text -> Eff {Io (Fail Error)} Unit", 1, Io_remove_file);
    ("Io.run", "Text -> List Text -> Text -> Eff {Io (Fail Error)} Run", 3, Io_run);
    ("Io.utc-offset", "Io Num", 0, Io_utc_offset);
    ("Io.write-bytes", "Text -> Bytes -> Eff {Io (Fail Error)} Unit", 2, Io_write_bytes);
    ("Io.write-file", "Text -> Text -> Eff {Io (Fail Error)} Unit", 2, Io_write_file);
    ("List.range", "Num -> Num -> List Num", 2, List_range);
    ("List.sort-by", "(a -> a -> Order) -> List a -> List a", 2, List_sort_by);
    ("Map.empty", "Map k v", 0, Map_empty);
    ("Map.keys", "Map k v -> List k", 1, Map_keys);
    ("Map.singleton", "k -> v -> Map k v", 2, Map_singleton);
    ("Map.to-pairs", "Map k v -> List (Pair k v)", 1, Map_to_pairs);
    ("Math.pow", "Float -> Float -> Float", 2, Math_pow);
    ("Num.checked-div", "Num -> Num -> Result Error Num", 2, Num_checked_div);
    ("Num.checked-mod", "Num -> Num -> Result Error Num", 2, Num_checked_mod);
    ("Num.denominator", "Num -> Num", 1, Num_denominator);
    ("Num.integer?", "Num -> Bool", 1, Num_integer_is);
    ("Num.numerator", "Num -> Num", 1, Num_numerator);
    ("Num.quot", "Num -> Num -> Num", 2, Num_quot);
    ("Num.to-fixed", "Num -> Num -> Text", 2, Num_to_fixed);
    ("Num.to-float", "Num -> Float", 1, Num_to_float);
    ("Path.absolute?", "Text -> Bool", 1, Path_absolute_is);
    ("Path.extension", "Text -> Maybe Text", 1, Path_extension);
    ("Path.join", "Text -> Text -> Text", 2, Path_join);
    ("Path.join-all", "List Text -> Text", 1, Path_join_all);
    ("Path.name", "Text -> Maybe Text", 1, Path_name);
    ("Path.normalize", "Text -> Text", 1, Path_normalize);
    ("Path.parent", "Text -> Maybe Text", 1, Path_parent);
    ("Path.relative-to", "Text -> Text -> Maybe Text", 2, Path_relative_to);
    ("Path.split", "Text -> List Text", 1, Path_split);
    ("Path.stem", "Text -> Maybe Text", 1, Path_stem);
    ("Path.under?", "Text -> Text -> Bool", 2, Path_under_is);
    ("Path.with-extension", "Text -> Text -> Text", 2, Path_with_extension);
    ("Path.with-name", "Text -> Text -> Text", 2, Path_with_name);
    ("Path.with-stem", "Text -> Text -> Text", 2, Path_with_stem);
    ("Random.seed-of", "Num -> Seed", 1, Random_seed_of);
    ("Regex.compile", "Text -> Result Error Regex", 1, Regex_compile);
    ("Regex.find", "Regex -> Text -> Maybe Text", 2, Regex_find);
    ("Regex.find-all", "Regex -> Text -> List Text", 2, Regex_find_all);
    ("Regex.groups", "Regex -> Text -> Maybe (List (Maybe Text))", 2, Regex_groups);
    ("Regex.matches?", "Regex -> Text -> Bool", 2, Regex_matches_is);
    ("Regex.named-groups", "Regex -> Text -> Maybe (Map Text Text)", 2, Regex_named_groups);
    ("Regex.replace", "Regex -> Text -> Text -> Text", 3, Regex_replace);
    ("Regex.split", "Regex -> Text -> List Text", 2, Regex_split);
    ("Set.empty", "Set a", 0, Set_empty);
    ("Set.singleton", "a -> Set a", 1, Set_singleton);
    ("Test.run-io", "List Text -> Eff {Io} a -> Pair (List Text) a", 2, Test_run_io);
    ("Text.code-points", "Text -> List Num", 1, Text_code_points);
    ("Text.contains?", "Text -> Text -> Bool", 2, Text_contains_is);
    ("Text.ends-with?", "Text -> Text -> Bool", 2, Text_ends_with_is);
    ("Text.from-code-points", "List Num -> Result Error Text", 1, Text_from_code_points);
    ("Text.get", "Num -> Text -> Maybe Text", 2, Text_get);
    ("Text.graphemes", "Text -> List Text", 1, Text_graphemes);
    ("Text.index-of", "Text -> Text -> Maybe Num", 2, Text_index_of);
    ("Text.join", "Text -> List Text -> Text", 2, Text_join);
    ("Text.lines", "Text -> List Text", 1, Text_lines);
    ("Text.lower", "Text -> Text", 1, Text_lower);
    ("Text.pad-end", "Num -> Text -> Text -> Text", 3, Text_pad_end);
    ("Text.pad-start", "Num -> Text -> Text -> Text", 3, Text_pad_start);
    ("Text.repeat", "Num -> Text -> Text", 2, Text_repeat);
    ("Text.replace", "Text -> Text -> Text -> Text", 3, Text_replace);
    ("Text.slice", "Num -> Num -> Text -> Maybe Text", 3, Text_slice);
    ("Text.split", "Text -> Text -> List Text", 2, Text_split);
    ("Text.starts-with?", "Text -> Text -> Bool", 2, Text_starts_with_is);
    ("Text.to-num", "Text -> Result Error Num", 1, Text_to_num);
    ("Text.trim", "Text -> Text", 1, Text_trim);
    ("Text.trim-end", "Text -> Text", 1, Text_trim_end);
    ("Text.trim-start", "Text -> Text", 1, Text_trim_start);
    ("Text.upper", "Text -> Text", 1, Text_upper);
    ("Text.words", "Text -> List Text", 1, Text_words);
    ("strict", "a -> b -> b", 2, Strict);
    ("strict-deep", "a -> a", 1, Strict_deep);
  ]

let table : (string, string * int * op) Hashtbl.t Lazy.t =
  lazy
    (let t = Hashtbl.create 512 in
     List.iter (fun (k, s, n, op) -> Hashtbl.replace t k (s, n, op)) list;
     t)

let entry name = Hashtbl.find_opt (Lazy.force table) name
let find name = match entry name with Some (s, n, _) -> Some (s, n) | None -> None

(* the operations of Io that a handler can handle *)
let io_actions =
  [ "#entry-failed"; "#Io.fetch"; "#Io.sleep"; "#Io.seed"; "Io.args"; "Io.current-dir"; "Io.dir?"; "Io.env";
    "Io.eprint"; "Io.eprintln"; "Io.exists?"; "Io.exit"; "Io.file?"; "Io.glob"; "Io.list-dir";
    "Io.make-dir"; "Io.monotonic"; "Io.now"; "Io.utc-offset"; "Io.print"; "Io.println"; "Io.read-all";
    "Io.read-all-bytes"; "Io.read-bytes"; "Io.read-file"; "Io.read-line"; "Io.real-path"; "Io.remove-file";
    "Io.run"; "Io.write-bytes"; "Io.write-file" ]

let is_io_action k = List.mem k io_actions

(* arguments that are not evaluated before the call *)
let lazy_args = function
  | "Array.push" -> [ 0 ]
  | "Array.set" | "strict" | "#strict" | "Debug.trace" -> [ 1 ]
  | _ -> []

(* the arguments that the built-in itself leaves unevaluated, or evaluates when it needs them *)
let unevaluated = function
  | "Array.push" | "#List.map" | "#Map.map" | "#Map.map-with-key" | "#Eff.pure" | "#Eff.add-io" | "#Io.all"
  | "Eff.run" -> [ 0 ]
  | "Array.set" | "strict" | "#strict" | "Debug.trace" | "Map.singleton" | "#Map.update" | "#Map.from-list-with"
  | "#Map.union-with" -> [ 1 ]
  | "#Map.insert" -> [ 2 ]
  | "#Map.insert-with" -> [ 1; 3 ]
  | "#List.fold" | "#Set.fold" | "#Eff.then" | "Test.run-io" -> [ 0; 1 ]
  | _ -> []

let strict_bits name arity =
  List.fold_left (fun m i -> m land lnot (1 lsl i)) ((1 lsl arity) - 1) (unevaluated name)
