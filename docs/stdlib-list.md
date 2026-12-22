# The standard library of Ranuncula 0.16 (Rana 0.16.2)

The names that a program can use without importing anything, by namespace, with their types. Internal names (starting with `#`) and private names (starting with `_`) are not listed.

Made from `rana doc --prelude` and the implementations in `rana/shared/src/main/rana/prelude.rana`. A name marked *built-in* is implemented in Rana (`rana/shared/src/main/scala/rana/eval/Prims.scala` and `Coll.scala`, with the declared types in `check/PrimSigs.scala`); the others are written in Ranuncula in the prelude. A type variable starting with `_` is a hole: such a name has implementations, listed after its type. The implementations made by `derive` are listed with the types in section 1.

Counts: 12 types, 273 names (120 built-in), 147 implementations.

## 1. Types and constructors

Built in, with no constructors: `Num`, `Float`, `Text`, `Bytes`, `Array a`, `Map k v`, `Set a`, `Regex`, `Seed`, `Eff r a`, and `Io a` (the same as `Eff {Io} a`).

Defined in the prelude (constructors and their types; `derive` lists the implementations made by `derive`):

- `Bool`: `True: Bool`, `False: Bool`
  - derive: `=` `inspect`
- `Maybe`: `None: Maybe a`, `Some: a -> Maybe a`
  - derive: `=` `inspect`
- `Result`: `Ok: b -> Result a b`, `Err: a -> Result a b`
  - derive: `=` `inspect`
- `List`: `Nil: List a`, `Cons: a -> List a -> List a`
  - derive: `=`
- `Order`: `Lt: Order`, `Eq: Order`, `Gt: Order`
  - derive: `=` `inspect` `<`
- `Unit`: `Unit: Unit`
  - derive: `=` `inspect` `<`
- `Error`: `InvalidNumber: Error`, `OutOfRange: Error`, `DivisionByZero: Error`, `FileNotFound: Text -> Error`, `PermissionDenied: Text -> Error`, `IoError: Text -> Error`, `InvalidRegex: Text -> Error`, `InvalidUtf8: Error`, `NetworkError: Text -> Error`, `HttpStatus: Num -> Error`, `InvalidJson: Text -> Error`, `InvalidUrl: Text -> Error`, `InvalidTime: Text -> Error`
  - derive: `inspect` `=`
- `Run`: `Run: Num -> Text -> Text -> Run`
  - derive: `=` `inspect`
- `Pair`: `Pair: a -> b -> Pair a b`
  - derive: `=` `<` `inspect`
- `Test`: `Pass: Test`, `Failure: Text -> Test`
  - derive: `=` `inspect`
- `Request`: `Request: Text -> Text -> List (Pair Text Text) -> Bytes -> Request` (fields `method`, `url`, `headers`, `body`)
  - derive: `=` `inspect`
- `Response`: `Response: Num -> List (Pair Text Text) -> Bytes -> Response` (fields `status`, `headers`, `body`)
  - derive: `=` `inspect`
- `Json.Json` (in the namespace `Json`; the alias `Json` names it): `Json.Null: Json`, `Json.Bool: Bool -> Json`, `Json.Number: Num -> Json`, `Json.String: Text -> Json`, `Json.Array: List Json -> Json`, `Json.Object: Map Text Json -> Json`
  - derive: `=` `inspect`
- `Url.Url` (in the namespace `Url`; the alias `Url` names it): `Url.Url: Text -> Text -> Maybe Num -> Text -> List (Pair Text Text) -> Maybe Text -> Url` (fields `scheme`, `host`, `port`, `path`, `query`, `fragment`)
  - derive: `inspect` `=`
- `Time.DateTime` (in the namespace `Time`): `Time.DateTime: Num -> Num -> Num -> Num -> Num -> Num -> Num -> Time.DateTime` (fields `year`, `month`, `day`, `hour`, `minute`, `second`, `ms`)
  - derive: `inspect` `=` `<`

Effects defined in the prelude (operations and their types):

- `effect Fail e`: `fail: e -> a`
- `effect Random`: `int: Num -> Num -> Num`, `float: Unit -> Float`
- `effect Http`: `send: Request -> Result Error Response` (done by the host when no `handle` takes it; a request that gets no response is `Err (NetworkError ...)`)

## 2. Without a namespace

- `*: _a -> _a -> _a`
  - implementations: `@Num` `@Float`
- `+: _a -> _a -> _a`
  - implementations: `@Num` `@Float`
- `-: _a -> _a -> _a`
  - implementations: `@Num` `@Float`
- `/: _a -> _a -> _a`
  - implementations: `@Num` `@Float`
- `<: a -> a -> Bool`
  - needs: `partial-compare: a -> a -> Maybe Order`
- `<=: a -> a -> Bool`
  - needs: `partial-compare: a -> a -> Maybe Order`
- `=: _a -> _a -> Bool`
  - implementations: `@Num` `@Float` `@Text` `@Bytes` `@(Array a)` `@(Map k v)` `@(Set a)` `@Regex`
- `>: a -> a -> Bool`
  - needs: `partial-compare: a -> a -> Maybe Order`
- `>=: a -> a -> Bool`
  - needs: `partial-compare: a -> a -> Maybe Order`
- `^: _a -> _a -> _a`
  - implementations: `@Num` `@Float`
- `and: Bool -> Bool -> Bool`
- `cat: _a -> _a -> _a`
  - implementations: `@(List a)` `@Text` `@(Array a)` `@Bytes`
- `collect: List (_m a) -> _m (List a)`
  - implementations: `@Maybe` `@(Result e)` `@(Eff r)`
- `compare: _a -> _a -> Order`
  - implementations: `@Num` `@Text` `@Bytes` `@Bool`
- `display: _a -> Text`
  - implementations: `@Text` `@Num` `@Float` `@Bytes` `@Bool` `@Unit` `@Order` `@Error` `@Run` `@Regex` `@(Pair a b)` `@(Maybe a)` `@(Result e a)` `@(List a)` `@(Array a)` `@(Map k v)` `@(Set a)` `@Test`
- `empty?: _a -> Bool`
  - implementations: `@(List a)` `@(Maybe a)` `@Text` `@(Array a)` `@(Set a)` `@(Map k v)` `@Bytes`
- `filter: (a -> Bool) -> _m a -> _m a`
  - implementations: `@List` `@Maybe` `@Array` `@Set` `@(Map k)`
- `flatten: _m (_m a) -> _m a`
  - implementations: `@List` `@Maybe` `@(Result e)` `@(Eff r)` `@Array`
- `fold: (b -> a -> b) -> b -> _m a -> b`
  - implementations: `@List` `@Maybe` `@Array` `@(Map k)` `@Set`
- `get-or: a -> _m a -> a`
  - implementations: `@Maybe` `@(Result e)`
- `inspect: _a -> Text`
  - implementations: `@Num` `@Float` `@Text` `@Bytes` `@(List a)` `@(Array a)` `@(Map k v)` `@(Set a)` `@Regex`
- `length: _a -> Num`
  - implementations: `@(List a)` `@Text` `@(Array a)` `@(Set a)` `@(Map k v)` `@Bytes`
- `map: (a -> b) -> _m a -> _m b`
  - implementations: `@List` `@Maybe` `@(Result e)` `@(Eff r)` `@Array` `@(Map k)`
- `max: a -> a -> a`
  - needs: `compare: a -> a -> Order`
- `min: a -> a -> a`
  - needs: `compare: a -> a -> Order`
- `mod: _a -> _a -> _a`
  - implementations: `@Num` `@Float`
- `not: Bool -> Bool`
- `or: Bool -> Bool -> Bool`
- `partial-compare: _a -> _a -> Maybe Order`
  - implementations: `@Num` `@Float` `@Text` `@Bytes` `@Bool`
- `pure: a -> _m a`
  - implementations: `@Maybe` `@(Result e)` `@(Eff r)` `@List`
- `reverse: _a -> _a`
  - implementations: `@(List a)` `@Text` `@(Array a)`
- `strict: a -> b -> b` *built-in*
- `strict-deep: a -> a` *built-in*
- `then: (a -> _m b) -> _m a -> _m b`
  - implementations: `@Maybe` `@(Result e)` `@(Eff r)` `@List`
- `to-list: _m a -> List a`
  - implementations: `@List` `@Maybe` `@Array` `@Set` `@(Map k)`
- `|>: a -> (a -> b) -> b`
- `~: _a -> _a`
  - implementations: `@Num` `@Float`
- `of-json: Json -> Result Error _a` (implementations: `Num`, `Float`, `Text`, `Bool`, `List a`, `Maybe a`, `Map Text v`, `Json`, and `derive json`)
- `to-json: _a -> Json` (the same implementations)

## 3. Namespace `Array`

- `Array.all?: (a -> Bool) -> Array a -> Bool`
- `Array.any?: (a -> Bool) -> Array a -> Bool`
- `Array.chunk: Num -> Array a -> Array (Array a)`
- `Array.contains?: a -> Array a -> Bool`
  - needs: `=: a -> a -> Bool`
- `Array.count: (a -> Bool) -> Array a -> Num`
- `Array.drop: Num -> Array a -> Array a`
- `Array.drop-while: (a -> Bool) -> Array a -> Array a`
- `Array.empty: Array a` *built-in*
- `Array.filter-map: (a -> Maybe b) -> Array a -> Array b`
- `Array.find: (a -> Bool) -> Array a -> Maybe a`
- `Array.fold-right: (a -> b -> b) -> b -> Array a -> b`
- `Array.get: Num -> Array a -> Maybe a` *built-in*
- `Array.head: Array a -> Maybe a`
- `Array.indices: Array a -> Array Num`
- `Array.intersperse: a -> Array a -> Array a`
- `Array.last: Array a -> Maybe a`
- `Array.map-with-index: (Num -> a -> b) -> Array a -> Array b`
- `Array.maximum: Array a -> Maybe a`
  - needs: `compare: a -> a -> Order`
- `Array.minimum: Array a -> Maybe a`
  - needs: `compare: a -> a -> Order`
- `Array.of: List a -> Array a` *built-in*
- `Array.partition: (a -> Bool) -> Array a -> Pair (Array a) (Array a)`
- `Array.product: Array _a -> _a`
  - implementations: `@Num` `@Float`
- `Array.push: a -> Array a -> Array a` *built-in*
- `Array.range: Num -> Num -> Array Num`
- `Array.range-by: Num -> Num -> Num -> Array Num`
- `Array.range-until: Num -> Num -> Array Num`
- `Array.repeat: Num -> a -> Array a`
- `Array.set: Num -> a -> Array a -> Maybe (Array a)` *built-in*
- `Array.sort: Array a -> Array a`
  - needs: `compare: a -> a -> Order`
- `Array.sort-by: (a -> a -> Order) -> Array a -> Array a`
- `Array.sort-on: (a -> b) -> Array a -> Array a`
  - needs: `compare: b -> b -> Order`
- `Array.split-at: Num -> Array a -> Pair (Array a) (Array a)`
- `Array.sum: Array _a -> _a`
  - implementations: `@Num` `@Float`
- `Array.take: Num -> Array a -> Array a`
- `Array.take-while: (a -> Bool) -> Array a -> Array a`
- `Array.unique: Array a -> Array a`
  - needs: `compare: a -> a -> Order`
- `Array.unzip: Array (Pair a b) -> Pair (Array a) (Array b)`
- `Array.zip: Array a -> Array b -> Array (Pair a b)`
- `Array.zip-with: (a -> b -> c) -> Array a -> Array b -> Array c`

## 4. Namespace `Bytes`

- `Bytes.get: Num -> Bytes -> Maybe Num` *built-in*
- `Bytes.of: List Num -> Bytes` *built-in*
- `Bytes.of-hex: Text -> Result Error Bytes` *built-in*
- `Bytes.of-text: Text -> Bytes` *built-in*
- `Bytes.slice: Num -> Num -> Bytes -> Maybe Bytes` *built-in*
- `Bytes.to-hex: Bytes -> Text` *built-in*
- `Bytes.to-nums: Bytes -> List Num` *built-in*
- `Bytes.to-text: Bytes -> Result Error Text` *built-in*

## 5. Namespace `Debug`

- `Debug.trace: Text -> a -> a` *built-in*

## 6. Namespace `Eff`

- `Eff.run: Eff {} a -> a` *built-in*

## 7. Namespace `Fail`

- `Fail.catch: (e -> a) -> Eff {(Fail e) ..r} a -> Eff {..r} a`
- `Fail.from-maybe: e -> Maybe a -> Eff {(Fail e)} a`
- `Fail.from-result: Result e a -> Eff {(Fail e)} a`
- `Fail.to-result: Eff {(Fail e) ..r} a -> Eff {..r} (Result e a)`

## 8. Namespace `Float`

- `Float.inf: Float`
- `Float.nan: Float`
- `Float.to-fixed: Num -> Float -> Text` *built-in*
- `Float.to-num: Float -> Num` *built-in*
- `Float.total-compare: Float -> Float -> Order` *built-in*

## 9. Namespace `Http`

- `Http.get: Text -> Eff {(Fail Error) Http} Response`
- `Http.get-text: Text -> Eff {(Fail Error) Http} Text`
- `Http.header: Text -> List (Pair Text Text) -> Maybe Text`
- `Http.post: Text -> Bytes -> Eff {(Fail Error) Http} Response`

## 10. Namespace `Io`

- `Io.args: Io (List Text)` *built-in*
- `Io.current-dir: Io Text` *built-in*
- `Io.dir?: Text -> Io Bool` *built-in*
- `Io.env: Text -> Io (Maybe Text)` *built-in*
- `Io.eprint: Text -> Io Unit` *built-in*
- `Io.eprintln: Text -> Io Unit` *built-in*
- `Io.exists?: Text -> Io Bool` *built-in*
- `Io.exit: Num -> Io a` *built-in*
- `Io.file?: Text -> Io Bool` *built-in*
- `Io.glob: Text -> Eff {Io (Fail Error)} (List Text)` *built-in*
- `Io.list-dir: Text -> Eff {Io (Fail Error)} (List Text)` *built-in*
- `Io.make-dir: Text -> Eff {Io (Fail Error)} Unit` *built-in*
- `Io.monotonic: Io Num` *built-in*
- `Io.now: Io Num` *built-in*
- `Io.print: Text -> Io Unit` *built-in*
- `Io.println: Text -> Io Unit` *built-in*
- `Io.read-all: Io Text` *built-in*
- `Io.read-all-bytes: Io Bytes` *built-in*
- `Io.read-bytes: Text -> Eff {Io (Fail Error)} Bytes` *built-in*
- `Io.read-file: Text -> Eff {Io (Fail Error)} Text` *built-in*
- `Io.read-line: Io (Maybe Text)` *built-in*
- `Io.read-lines: Eff {Io} (List Text)`
- `Io.real-path: Text -> Eff {Io (Fail Error)} Text` *built-in*
- `Io.remove-file: Text -> Eff {Io (Fail Error)} Unit` *built-in*
- `Io.run: Text -> List Text -> Text -> Eff {Io (Fail Error)} Run` *built-in*
- `Io.utc-offset: Io Num` *built-in*
- `Io.write-bytes: Text -> Bytes -> Eff {Io (Fail Error)} Unit` *built-in*
- `Io.write-file: Text -> Text -> Eff {Io (Fail Error)} Unit` *built-in*

## 11. Namespace `Json`

- `Json.get: Text -> Json -> Result Error a where a has of-json`
- `Json.get-in: List Text -> Json -> Result Error a where a has of-json`
- `Json.of-float: Float -> Json` *built-in*
- `Json.parse: Text -> Result Error Json` *built-in*
- `Json.write: Json -> Text` *built-in*
- `Json.write-pretty: Json -> Text` *built-in*

## 12. Namespace `List`

- `List.all?: (a -> Bool) -> List a -> Bool`
- `List.any?: (a -> Bool) -> List a -> Bool`
- `List.chunk: Num -> List a -> List (List a)`
- `List.contains?: a -> List a -> Bool`
  - needs: `=: a -> a -> Bool`
- `List.count: (a -> Bool) -> List a -> Num`
- `List.drop: Num -> List a -> List a`
- `List.drop-while: (a -> Bool) -> List a -> List a`
- `List.filter-map: (a -> Maybe b) -> List a -> List b`
- `List.find: (a -> Bool) -> List a -> Maybe a`
- `List.fold-right: (a -> b -> b) -> b -> List a -> b`
- `List.get: Num -> List a -> Maybe a`
- `List.head: List a -> Maybe a`
- `List.indices: List a -> List Num`
- `List.intersperse: a -> List a -> List a`
- `List.iterate: (a -> a) -> a -> List a`
- `List.last: List a -> Maybe a`
- `List.map-with-index: (Num -> a -> b) -> List a -> List b`
- `List.maximum: List a -> Maybe a`
  - needs: `compare: a -> a -> Order`
- `List.minimum: List a -> Maybe a`
  - needs: `compare: a -> a -> Order`
- `List.partition: (a -> Bool) -> List a -> Pair (List a) (List a)`
- `List.product: List _a -> _a`
  - implementations: `@Num` `@Float`
- `List.range: Num -> Num -> List Num` *built-in*
- `List.range-by: Num -> Num -> Num -> List Num`
- `List.range-until: Num -> Num -> List Num`
- `List.repeat: Num -> a -> List a`
- `List.sort: List a -> List a`
  - needs: `compare: a -> a -> Order`
- `List.sort-by: (a -> a -> Order) -> List a -> List a` *built-in*
- `List.sort-on: (a -> b) -> List a -> List a`
  - needs: `compare: b -> b -> Order`
- `List.split-at: Num -> List a -> Pair (List a) (List a)`
- `List.sum: List _a -> _a`
  - implementations: `@Num` `@Float`
- `List.take: Num -> List a -> List a`
- `List.take-while: (a -> Bool) -> List a -> List a`
- `List.unique: List a -> List a`
  - needs: `compare: a -> a -> Order`
- `List.unzip: List (Pair a b) -> Pair (List a) (List b)`
- `List.zip: List a -> List b -> List (Pair a b)`
- `List.zip-with: (a -> b -> c) -> List a -> List b -> List c`

## 13. Namespace `Map`

- `Map.contains-key?: k -> Map k v -> Bool`
  - needs: `compare: k -> k -> Order`
- `Map.empty: Map k v` *built-in*
- `Map.filter-with-key: (k -> v -> Bool) -> Map k v -> Map k v`
- `Map.fold-with-key: (b -> k -> v -> b) -> b -> Map k v -> b`
- `Map.get: k -> Map k v -> Maybe v`
  - needs: `compare: k -> k -> Order`
- `Map.insert: k -> v -> Map k v -> Map k v`
  - needs: `compare: k -> k -> Order`
- `Map.insert-with: (v -> v -> v) -> k -> v -> Map k v -> Map k v`
  - needs: `compare: k -> k -> Order`
- `Map.keys: Map k v -> List k` *built-in*
- `Map.map-with-key: (k -> v -> w) -> Map k v -> Map k w`
- `Map.of: List (Pair k v) -> Map k v`
  - needs: `compare: k -> k -> Order`
- `Map.of-with: (v -> v -> v) -> List (Pair k v) -> Map k v`
  - needs: `compare: k -> k -> Order`
- `Map.remove: k -> Map k v -> Map k v`
  - needs: `compare: k -> k -> Order`
- `Map.singleton: k -> v -> Map k v` *built-in*
- `Map.to-pairs: Map k v -> List (Pair k v)` *built-in*
- `Map.union-with: (v -> v -> v) -> Map k v -> Map k v -> Map k v`
  - needs: `compare: k -> k -> Order`
- `Map.update: (Maybe v -> Maybe v) -> k -> Map k v -> Map k v`
  - needs: `compare: k -> k -> Order`

## 14. Namespace `Math`

- `Math.abs: _a -> _a`
  - implementations: `@Num` `@Float`
- `Math.ceil: _a -> _a`
  - implementations: `@Num` `@Float`
- `Math.cos: _a -> Float`
  - implementations: `@Num` `@Float`
- `Math.e: Float`
- `Math.exp: _a -> Float`
  - implementations: `@Num` `@Float`
- `Math.floor: _a -> _a`
  - implementations: `@Num` `@Float`
- `Math.log: _a -> Float`
  - implementations: `@Num` `@Float`
- `Math.pi: Float`
- `Math.pow: Float -> Float -> Float` *built-in*
- `Math.round: _a -> _a`
  - implementations: `@Num` `@Float`
- `Math.round-away: _a -> _a`
  - implementations: `@Num` `@Float`
- `Math.sin: _a -> Float`
  - implementations: `@Num` `@Float`
- `Math.sqrt: _a -> Float`
  - implementations: `@Num` `@Float`
- `Math.tan: _a -> Float`
  - implementations: `@Num` `@Float`

## 15. Namespace `Maybe`

- `Maybe.or-else: Maybe a -> Maybe a -> Maybe a`
- `Maybe.to-result: e -> Maybe a -> Result e a`

## 16. Namespace `Num`

- `Num.checked-div: Num -> Num -> Result Error Num` *built-in*
- `Num.checked-mod: Num -> Num -> Result Error Num` *built-in*
- `Num.denominator: Num -> Num` *built-in*
- `Num.integer?: Num -> Bool` *built-in*
- `Num.numerator: Num -> Num` *built-in*
- `Num.quot: Num -> Num -> Num` *built-in*
- `Num.to-fixed: Num -> Num -> Text` *built-in*
- `Num.to-float: Num -> Float` *built-in*

## 17. Namespace `Path`

- `Path.absolute?: Text -> Bool` *built-in*
- `Path.extension: Text -> Maybe Text` *built-in*
- `Path.join: Text -> Text -> Text` *built-in*
- `Path.join-all: List Text -> Text` *built-in*
- `Path.name: Text -> Maybe Text` *built-in*
- `Path.normalize: Text -> Text` *built-in*
- `Path.parent: Text -> Maybe Text` *built-in*
- `Path.relative-to: Text -> Text -> Maybe Text` *built-in*
- `Path.split: Text -> List Text` *built-in*
- `Path.stem: Text -> Maybe Text` *built-in*
- `Path.under?: Text -> Text -> Bool` *built-in*
- `Path.with-extension: Text -> Text -> Text` *built-in*
- `Path.with-name: Text -> Text -> Text` *built-in*
- `Path.with-stem: Text -> Text -> Text` *built-in*

## 18. Namespace `Random`

- `Random.seed-of: Num -> Seed` *built-in*
- `Random.with-io: Eff {Random ..r} a -> Eff {Io ..r} a`
- `Random.with-seed: Seed -> Eff {Random ..r} a -> Eff {..r} a`

## 19. Namespace `Regex`

- `Regex.compile: Text -> Result Error Regex` *built-in*
- `Regex.find: Regex -> Text -> Maybe Text` *built-in*
- `Regex.find-all: Regex -> Text -> List Text` *built-in*
- `Regex.groups: Regex -> Text -> Maybe (List (Maybe Text))` *built-in*
- `Regex.matches?: Regex -> Text -> Bool` *built-in*
- `Regex.named-groups: Regex -> Text -> Maybe (Map Text Text)` *built-in*
- `Regex.replace: Regex -> Text -> Text -> Text` *built-in*
- `Regex.split: Regex -> Text -> List Text` *built-in*

## 20. Namespace `Result`

- `Result.map-err: (e -> f) -> Result e a -> Result f a`
- `Result.to-maybe: Result e a -> Maybe a`

## 21. Namespace `Set`

- `Set.contains?: a -> Set a -> Bool`
  - needs: `compare: a -> a -> Order`
- `Set.difference: Set a -> Set a -> Set a`
  - needs: `compare: a -> a -> Order`
- `Set.empty: Set a` *built-in*
- `Set.insert: a -> Set a -> Set a`
  - needs: `compare: a -> a -> Order`
- `Set.intersection: Set a -> Set a -> Set a`
  - needs: `compare: a -> a -> Order`
- `Set.map: (a -> b) -> Set a -> Set b`
  - needs: `compare: b -> b -> Order`
- `Set.of: List a -> Set a`
  - needs: `compare: a -> a -> Order`
- `Set.remove: a -> Set a -> Set a`
  - needs: `compare: a -> a -> Order`
- `Set.singleton: a -> Set a` *built-in*
- `Set.subset?: Set a -> Set a -> Bool`
  - needs: `compare: a -> a -> Order`
- `Set.union: Set a -> Set a -> Set a`
  - needs: `compare: a -> a -> Order`

## 22. Namespace `Test`

- `Test.check: Text -> Bool -> Test`
- `Test.eq: Text -> a -> a -> Test`
  - needs: `=: a -> a -> Bool` `inspect: a -> Text`
- `Test.run-io: List Text -> Eff {Io} a -> Pair (List Text) a` *built-in*

## 23. Namespace `Text`

- `Text.code-points: Text -> List Num` *built-in*
- `Text.from-code-points: List Num -> Result Error Text` *built-in*
- `Text.contains?: Text -> Text -> Bool` *built-in*
- `Text.ends-with?: Text -> Text -> Bool` *built-in*
- `Text.get: Num -> Text -> Maybe Text` *built-in*
- `Text.graphemes: Text -> List Text` *built-in*
- `Text.index-of: Text -> Text -> Maybe Num` *built-in*
- `Text.join: Text -> List Text -> Text` *built-in*
- `Text.lines: Text -> List Text` *built-in*
- `Text.lower: Text -> Text` *built-in*
- `Text.pad-end: Num -> Text -> Text -> Text` *built-in*
- `Text.pad-start: Num -> Text -> Text -> Text` *built-in*
- `Text.repeat: Num -> Text -> Text` *built-in*
- `Text.replace: Text -> Text -> Text -> Text` *built-in*
- `Text.slice: Num -> Num -> Text -> Maybe Text` *built-in*
- `Text.split: Text -> Text -> List Text` *built-in*
- `Text.starts-with?: Text -> Text -> Bool` *built-in*
- `Text.to-num: Text -> Result Error Num` *built-in*
- `Text.trim: Text -> Text` *built-in*
- `Text.trim-end: Text -> Text` *built-in*
- `Text.trim-start: Text -> Text` *built-in*
- `Text.upper: Text -> Text` *built-in*
- `Text.words: Text -> List Text` *built-in*

## 24. Namespace `Time`

- `Time.of-ms: Num -> Num -> Time.DateTime` *built-in*
- `Time.parse-iso: Text -> Result Error Num` *built-in*
- `Time.to-ms: Num -> Time.DateTime -> Result Error Num` *built-in*
- `Time.weekday: Time.DateTime -> Num` *built-in*
- `Time.write-iso: Num -> Num -> Text` *built-in*

## 25. Namespace `Url`

- `Url.decode: Text -> Result Error Text` *built-in*
- `Url.encode: Text -> Text` *built-in*
- `Url.parse: Text -> Result Error Url` *built-in*
- `Url.query-get: Text -> Url -> Maybe Text`
- `Url.segments: Text -> List Text` *built-in*
- `Url.write: Url -> Text` *built-in*
