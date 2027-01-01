(* The types of the built-ins and their number of arguments. Generated from rana/shared/.../check/PrimSigs.scala of the
   Scala implementation (0.16.3). *)
let list : (string * string * int) list =
  [
    ("#Array.length", "Array a -> Num", 1);
    ("#Array.to-list", "Array a -> List a", 1);
    ("#Bytes.compare", "Bytes -> Bytes -> Order", 2);
    ("#Bytes.concat", "Bytes -> Bytes -> Bytes", 2);
    ("#Bytes.eq?", "Bytes -> Bytes -> Bool", 2);
    ("#Bytes.inspect", "Bytes -> Text", 1);
    ("#Bytes.length", "Bytes -> Num", 1);
    ("#Eff.add-io", "Eff {..r} a -> Eff {Io ..r} a", 1);
    ("#Eff.pure", "a -> Eff r a", 1);
    ("#Eff.then", "Eff r a -> (a -> Eff r b) -> Eff r b", 2);
    ("#Float.abs", "Float -> Float", 1);
    ("#Float.add", "Float -> Float -> Float", 2);
    ("#Float.div", "Float -> Float -> Float", 2);
    ("#Float.eq?", "Float -> Float -> Bool", 2);
    ("#Float.ge?", "Float -> Float -> Bool", 2);
    ("#Float.gt?", "Float -> Float -> Bool", 2);
    ("#Float.inf", "Float", 0);
    ("#Float.inspect", "Float -> Text", 1);
    ("#Float.le?", "Float -> Float -> Bool", 2);
    ("#Float.lt?", "Float -> Float -> Bool", 2);
    ("#Float.mod", "Float -> Float -> Float", 2);
    ("#Float.mul", "Float -> Float -> Float", 2);
    ("#Float.nan", "Float", 0);
    ("#Float.neg", "Float -> Float", 1);
    ("#Float.pow", "Float -> Float -> Float", 2);
    ("#Float.sub", "Float -> Float -> Float", 2);
    ("#Float.to-text", "Float -> Text", 1);
    ("#Io.all", "List (Eff r a) -> Eff r (List a)", 1);
    ("#Io.fetch", "Text -> Eff {Io (Fail Error)} Text", 1);
    ("#Io.seed", "Io Seed", 0);
    ("#Io.sleep", "Num -> Io Unit", 1);
    ("#Json.of-float", "Float -> Json.Json", 1);
    ("#Json.parse", "Text -> Result Error Json.Json", 1);
    ("#Json.write", "Json.Json -> Text", 1);
    ("#Json.write-pretty", "Json.Json -> Text", 1);
    ("#List.back-info", "Num -> List a -> Pair Num (List a)", 2);
    ("#List.best", "(a -> a -> Order) -> Num -> List a -> Maybe a", 3);
    ("#List.concat", "List (List a) -> List a", 1);
    ("#List.filter", "(a -> Bool) -> List a -> List a", 2);
    ("#List.fold", "(b -> a -> b) -> b -> List a -> b", 3);
    ("#List.length", "List a -> Num", 1);
    ("#List.map", "(a -> b) -> List a -> List b", 2);
    ("#List.range-until", "Num -> Num -> List Num", 2);
    ("#List.reverse", "List a -> List a", 1);
    ("#List.unique", "(a -> a -> Order) -> Set a -> List a -> List a", 3);
    ("#Map.filter", "(v -> Bool) -> Map k v -> Map k v", 2);
    ("#Map.filter-with-key", "(k -> v -> Bool) -> Map k v -> Map k v", 2);
    ("#Map.from-list", "(k -> k -> Order) -> List (Pair k v) -> Map k v", 2);
    ("#Map.from-list-with", "(k -> k -> Order) -> (v -> v -> v) -> List (Pair k v) -> Map k v", 3);
    ("#Map.get", "(k -> k -> Order) -> k -> Map k v -> Maybe v", 3);
    ("#Map.has?", "(k -> k -> Order) -> k -> Map k v -> Bool", 3);
    ("#Map.insert", "(k -> k -> Order) -> k -> v -> Map k v -> Map k v", 4);
    ("#Map.insert-with", "(k -> k -> Order) -> (v -> v -> v) -> k -> v -> Map k v -> Map k v", 5);
    ("#Map.map", "(v -> w) -> Map k v -> Map k w", 2);
    ("#Map.map-with-key", "(k -> v -> w) -> Map k v -> Map k w", 2);
    ("#Map.remove", "(k -> k -> Order) -> k -> Map k v -> Map k v", 3);
    ("#Map.size", "Map k v -> Num", 1);
    ("#Map.union-with", "(k -> k -> Order) -> (v -> v -> v) -> Map k v -> Map k v -> Map k v", 4);
    ("#Map.update", "(k -> k -> Order) -> (Maybe v -> Maybe v) -> k -> Map k v -> Map k v", 4);
    ("#Map.values", "Map k v -> List v", 1);
    ("#Math.ceil", "Float -> Float", 1);
    ("#Math.cos", "Float -> Float", 1);
    ("#Math.e", "Float", 0);
    ("#Math.exp", "Float -> Float", 1);
    ("#Math.floor", "Float -> Float", 1);
    ("#Math.log", "Float -> Float", 1);
    ("#Math.pi", "Float", 0);
    ("#Math.round", "Float -> Float", 1);
    ("#Math.round-away", "Float -> Float", 1);
    ("#Math.sin", "Float -> Float", 1);
    ("#Math.sqrt", "Float -> Float", 1);
    ("#Math.tan", "Float -> Float", 1);
    ("#Num.add", "Num -> Num -> Num", 2);
    ("#Num.ceil", "Num -> Num", 1);
    ("#Num.compare", "Num -> Num -> Order", 2);
    ("#Num.divide", "Num -> Num -> Num", 2);
    ("#Num.eq?", "Num -> Num -> Bool", 2);
    ("#Num.floor", "Num -> Num", 1);
    ("#Num.ge?", "Num -> Num -> Bool", 2);
    ("#Num.gt?", "Num -> Num -> Bool", 2);
    ("#Num.le?", "Num -> Num -> Bool", 2);
    ("#Num.lt?", "Num -> Num -> Bool", 2);
    ("#Num.mod", "Num -> Num -> Num", 2);
    ("#Num.mul", "Num -> Num -> Num", 2);
    ("#Num.neg", "Num -> Num", 1);
    ("#Num.pow", "Num -> Num -> Num", 2);
    ("#Num.round", "Num -> Num", 1);
    ("#Num.round-away", "Num -> Num", 1);
    ("#Num.sub", "Num -> Num -> Num", 2);
    ("#Num.to-text", "Num -> Text", 1);
    ("#Num.trunc", "Num -> Num", 1);
    ("#Random.float", "Seed -> Pair Float Seed", 1);
    ("#Random.int", "Num -> Num -> Seed -> Pair Num Seed", 3);
    ("#Regex.checked", "Text -> Regex", 1);
    ("#Regex.pattern", "Regex -> Text", 1);
    ("#Set.difference", "(a -> a -> Order) -> Set a -> Set a -> Set a", 3);
    ("#Set.filter", "(a -> Bool) -> Set a -> Set a", 2);
    ("#Set.fold", "(b -> a -> b) -> b -> Set a -> b", 3);
    ("#Set.from-list", "(a -> a -> Order) -> List a -> Set a", 2);
    ("#Set.has?", "(a -> a -> Order) -> a -> Set a -> Bool", 3);
    ("#Set.insert", "(a -> a -> Order) -> a -> Set a -> Set a", 3);
    ("#Set.intersection", "(a -> a -> Order) -> Set a -> Set a -> Set a", 3);
    ("#Set.remove", "(a -> a -> Order) -> a -> Set a -> Set a", 3);
    ("#Set.size", "Set a -> Num", 1);
    ("#Set.subset?", "(a -> a -> Order) -> Set a -> Set a -> Bool", 3);
    ("#Set.to-list", "Set a -> List a", 1);
    ("#Set.union", "(a -> a -> Order) -> Set a -> Set a -> Set a", 3);
    ("#Test.eq-reason", "Text -> Text -> Text -> Text", 3);
    ("#Text.compare", "Text -> Text -> Order", 2);
    ("#Text.concat", "Text -> Text -> Text", 2);
    ("#Text.empty?", "Text -> Bool", 1);
    ("#Text.eq?", "Text -> Text -> Bool", 2);
    ("#Text.ge?", "Text -> Text -> Bool", 2);
    ("#Text.gt?", "Text -> Text -> Bool", 2);
    ("#Text.le?", "Text -> Text -> Bool", 2);
    ("#Text.length", "Text -> Num", 1);
    ("#Text.lt?", "Text -> Text -> Bool", 2);
    ("#Text.quote", "Text -> Text", 1);
    ("#Text.reverse", "Text -> Text", 1);
    ("#Time.of-ms", "Num -> Num -> Time.DateTime", 2);
    ("#Time.parse-iso", "Text -> Result Error Num", 1);
    ("#Time.to-ms", "Num -> Time.DateTime -> Result Error Num", 2);
    ("#Time.weekday", "Time.DateTime -> Num", 1);
    ("#Time.write-iso", "Num -> Num -> Text", 2);
    ("#Url.decode", "Text -> Result Error Text", 1);
    ("#Url.encode", "Text -> Text", 1);
    ("#Url.parse", "Text -> Result Error Url.Url", 1);
    ("#Url.segments", "Text -> List Text", 1);
    ("#Url.write", "Url.Url -> Text", 1);
    ("#entry-failed", "Text -> Io a", 1);
    ("#inspect-field", "Text -> Text", 1);
    ("#strict", "a -> b -> b", 2);
    ("Array.empty", "Array a", 0);
    ("Array.get", "Num -> Array a -> Maybe a", 2);
    ("Array.of", "List a -> Array a", 1);
    ("Array.push", "a -> Array a -> Array a", 2);
    ("Array.set", "Num -> a -> Array a -> Maybe (Array a)", 3);
    ("Bytes.get", "Num -> Bytes -> Maybe Num", 2);
    ("Bytes.of", "List Num -> Bytes", 1);
    ("Bytes.of-hex", "Text -> Result Error Bytes", 1);
    ("Bytes.of-text", "Text -> Bytes", 1);
    ("Bytes.slice", "Num -> Num -> Bytes -> Maybe Bytes", 3);
    ("Bytes.to-hex", "Bytes -> Text", 1);
    ("Bytes.to-nums", "Bytes -> List Num", 1);
    ("Bytes.to-text", "Bytes -> Result Error Text", 1);
    ("Debug.trace", "Text -> a -> a", 2);
    ("Eff.run", "Eff {} a -> a", 1);
    ("Float.to-fixed", "Num -> Float -> Text", 2);
    ("Float.to-num", "Float -> Num", 1);
    ("Float.total-compare", "Float -> Float -> Order", 2);
    ("Io.args", "Io (List Text)", 0);
    ("Io.current-dir", "Io Text", 0);
    ("Io.dir?", "Text -> Io Bool", 1);
    ("Io.env", "Text -> Io (Maybe Text)", 1);
    ("Io.eprint", "Text -> Io Unit", 1);
    ("Io.eprintln", "Text -> Io Unit", 1);
    ("Io.exists?", "Text -> Io Bool", 1);
    ("Io.exit", "Num -> Io a", 1);
    ("Io.file?", "Text -> Io Bool", 1);
    ("Io.glob", "Text -> Eff {Io (Fail Error)} (List Text)", 1);
    ("Io.list-dir", "Text -> Eff {Io (Fail Error)} (List Text)", 1);
    ("Io.make-dir", "Text -> Eff {Io (Fail Error)} Unit", 1);
    ("Io.monotonic", "Io Num", 0);
    ("Io.now", "Io Num", 0);
    ("Io.print", "Text -> Io Unit", 1);
    ("Io.println", "Text -> Io Unit", 1);
    ("Io.read-all", "Io Text", 0);
    ("Io.read-all-bytes", "Io Bytes", 0);
    ("Io.read-bytes", "Text -> Eff {Io (Fail Error)} Bytes", 1);
    ("Io.read-file", "Text -> Eff {Io (Fail Error)} Text", 1);
    ("Io.read-line", "Io (Maybe Text)", 0);
    ("Io.real-path", "Text -> Eff {Io (Fail Error)} Text", 1);
    ("Io.remove-file", "Text -> Eff {Io (Fail Error)} Unit", 1);
    ("Io.run", "Text -> List Text -> Text -> Eff {Io (Fail Error)} Run", 3);
    ("Io.utc-offset", "Io Num", 0);
    ("Io.write-bytes", "Text -> Bytes -> Eff {Io (Fail Error)} Unit", 2);
    ("Io.write-file", "Text -> Text -> Eff {Io (Fail Error)} Unit", 2);
    ("List.range", "Num -> Num -> List Num", 2);
    ("List.sort-by", "(a -> a -> Order) -> List a -> List a", 2);
    ("Map.empty", "Map k v", 0);
    ("Map.keys", "Map k v -> List k", 1);
    ("Map.singleton", "k -> v -> Map k v", 2);
    ("Map.to-pairs", "Map k v -> List (Pair k v)", 1);
    ("Math.pow", "Float -> Float -> Float", 2);
    ("Num.checked-div", "Num -> Num -> Result Error Num", 2);
    ("Num.checked-mod", "Num -> Num -> Result Error Num", 2);
    ("Num.denominator", "Num -> Num", 1);
    ("Num.integer?", "Num -> Bool", 1);
    ("Num.numerator", "Num -> Num", 1);
    ("Num.quot", "Num -> Num -> Num", 2);
    ("Num.to-fixed", "Num -> Num -> Text", 2);
    ("Num.to-float", "Num -> Float", 1);
    ("Path.absolute?", "Text -> Bool", 1);
    ("Path.extension", "Text -> Maybe Text", 1);
    ("Path.join", "Text -> Text -> Text", 2);
    ("Path.join-all", "List Text -> Text", 1);
    ("Path.name", "Text -> Maybe Text", 1);
    ("Path.normalize", "Text -> Text", 1);
    ("Path.parent", "Text -> Maybe Text", 1);
    ("Path.relative-to", "Text -> Text -> Maybe Text", 2);
    ("Path.split", "Text -> List Text", 1);
    ("Path.stem", "Text -> Maybe Text", 1);
    ("Path.under?", "Text -> Text -> Bool", 2);
    ("Path.with-extension", "Text -> Text -> Text", 2);
    ("Path.with-name", "Text -> Text -> Text", 2);
    ("Path.with-stem", "Text -> Text -> Text", 2);
    ("Random.seed-of", "Num -> Seed", 1);
    ("Regex.compile", "Text -> Result Error Regex", 1);
    ("Regex.find", "Regex -> Text -> Maybe Text", 2);
    ("Regex.find-all", "Regex -> Text -> List Text", 2);
    ("Regex.groups", "Regex -> Text -> Maybe (List (Maybe Text))", 2);
    ("Regex.matches?", "Regex -> Text -> Bool", 2);
    ("Regex.named-groups", "Regex -> Text -> Maybe (Map Text Text)", 2);
    ("Regex.replace", "Regex -> Text -> Text -> Text", 3);
    ("Regex.split", "Regex -> Text -> List Text", 2);
    ("Set.empty", "Set a", 0);
    ("Set.singleton", "a -> Set a", 1);
    ("Test.run-io", "List Text -> Eff {Io} a -> Pair (List Text) a", 2);
    ("Text.code-points", "Text -> List Num", 1);
    ("Text.contains?", "Text -> Text -> Bool", 2);
    ("Text.ends-with?", "Text -> Text -> Bool", 2);
    ("Text.from-code-points", "List Num -> Result Error Text", 1);
    ("Text.get", "Num -> Text -> Maybe Text", 2);
    ("Text.graphemes", "Text -> List Text", 1);
    ("Text.index-of", "Text -> Text -> Maybe Num", 2);
    ("Text.join", "Text -> List Text -> Text", 2);
    ("Text.lines", "Text -> List Text", 1);
    ("Text.lower", "Text -> Text", 1);
    ("Text.pad-end", "Num -> Text -> Text -> Text", 3);
    ("Text.pad-start", "Num -> Text -> Text -> Text", 3);
    ("Text.repeat", "Num -> Text -> Text", 2);
    ("Text.replace", "Text -> Text -> Text -> Text", 3);
    ("Text.slice", "Num -> Num -> Text -> Maybe Text", 3);
    ("Text.split", "Text -> Text -> List Text", 2);
    ("Text.starts-with?", "Text -> Text -> Bool", 2);
    ("Text.to-num", "Text -> Result Error Num", 1);
    ("Text.trim", "Text -> Text", 1);
    ("Text.trim-end", "Text -> Text", 1);
    ("Text.trim-start", "Text -> Text", 1);
    ("Text.upper", "Text -> Text", 1);
    ("Text.words", "Text -> List Text", 1);
    ("strict", "a -> b -> b", 2);
    ("strict-deep", "a -> a", 1);
  ]

let table : (string, string * int) Hashtbl.t Lazy.t =
  lazy
    (let t = Hashtbl.create 512 in
     List.iter (fun (k, s, n) -> Hashtbl.replace t k (s, n)) list;
     t)

let find name = Hashtbl.find_opt (Lazy.force table) name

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

(* the operations on two numbers that Machine.num_op does: a call through a closure is slow on some WASM hosts *)
let op = function
  | "#Num.add" -> 1 | "#Num.sub" -> 2 | "#Num.mul" -> 3 | "#Num.eq?" -> 4 | "#Num.lt?" -> 5 | "#Num.gt?" -> 6
  | "#Num.le?" -> 7 | "#Num.ge?" -> 8 | _ -> 0
