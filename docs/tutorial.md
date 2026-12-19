# Learning Ranuncula 0.10

This tutorial walks through Ranuncula 0.10 with small complete programs. Every program here runs as shown with this version of Rana; the output is under each program. The full definition of the language is [the 0.10 specification](ranuncula-0.10-spec.typ) and [the reference](reference.typ); this text only shows how the pieces are used.

1. [Running a program](#1-running-a-program)
2. [Values and names](#2-values-and-names)
3. [Functions](#3-functions)
4. [Lists and pipelines](#4-lists-and-pipelines)
5. [case and patterns](#5-case-and-patterns)
6. [Your own types](#6-your-own-types)
7. [Maybe, Result and do](#7-maybe-result-and-do)
8. [Input and output](#8-input-and-output)
9. [Failure as an effect](#9-failure-as-an-effect)
10. [Your own effects](#10-your-own-effects)
11. [Namespaces and implementations per type](#11-namespaces-and-implementations-per-type)
12. [Values chosen by what they can do](#12-values-chosen-by-what-they-can-do)
13. [Tests](#13-tests)
14. [Reading error messages](#14-reading-error-messages)
15. [Writing fast programs](#15-writing-fast-programs)

## 1. Running a program

A program is a set of `.rncl` files. The smallest program names its entry in `project { }` and defines it:

```
project { entry: Main.main, },

main: "hello",
```

Save it as `hello.rncl` and run it:

```bash
rana hello.rncl
```

```
"hello"
```

The entry's value is printed in its `inspect` form, which is why the text has quotes. Programs that print, read input or touch files have an entry of type `Io`; see [8. Input and output](#8-input-and-output).

Other ways to run code:

1. `rana -e EXPRESSION` evaluates one expression and prints its value:

   ```bash
   rana -e 'map (\x. * x x) [1 2 3]'
   ```

   ```
   [1 4 9]
   ```

2. `rana repl` starts an interactive session. A line with `:` defines a name; any other line is evaluated. `:type` shows the type of an expression, `:help` lists the commands and `:quit` ends the session:

   ```
   rana> sq: \x. * x x
   ;; sq
   rana> sq 7
   49
   rana> :type sq
   a -> a   ;; required implementations: *: a -> a -> a
   ```

3. `rana check hello.rncl` checks the program and prints the type of every definition without running it (see [3. Functions](#3-functions)). When the program has an error, it prints the error and exits with 2:

   ```
   bad.rncl:1:5: syntax error [E0119]: expected `,` here (every item of a block, including the last one, ends with `,`)
     x: 1
         ^
   ```

4. `rana fmt hello.rncl` rewrites the file in the standard layout; `rana fmt --check hello.rncl` only reports whether it is formatted. Without a file, `rana fmt` formats standard input to standard output:

   ```bash
   printf 'main:   \\x .  + x 1,\nanswer:+ 40 2,\n' | rana fmt
   ```

   ```
   main: \x. + x 1,
   answer: + 40 2,
   ```

Two rules of the syntax come up in every program:

1. Every item of a block ends with `,`, also the last one. Line breaks and indentation have no meaning.
2. A comment starts with `;` and runs to the end of the line.

## 2. Values and names

```
project { entry: Main.main, },

greeting: "hello",
answer: + 40 2,
main: [answer (* answer 2)],
```

```
[42 84]
```

1. `name: expression,` binds a name. The bindings of a file can be in any order, and a name can be used before its binding.
2. A function goes before its arguments: `+ 40 2`, not `40 + 2`. There are no infix operators except `|>` (section 4).
3. Numbers (`Num`) are exact: `/ 1 3` is one third, not 0.333…, and integers have no size limit. `Float` numbers are written with `f` (`1.5f`).
4. Text is written in double quotes. `"\(expression)"` puts the `display` form of a value into the text: `"x is \(+ 1 2)"` is `"x is 3"`.

Names may contain `-` and end with `?` or `!`: `read-line`, `empty?`.

The next program shows these points. It prints each value on its own line with `Io.println` (section 8 explains how printing works; for now, `inspect` turns a value into text):

```
project { entry: Main.main, },

third: / 1 3,
big: ^ 2 100,
empty?: \xs. = 0 (length xs),

main: do {
  Io.println (inspect third),
  Io.println (inspect (* third 3)),
  Io.println (inspect big),
  Io.println (inspect (+ 0.5f 0.25f)),
  Io.println "x is \(+ 1 2), a third is \(third)",
  Io.println (inspect (empty? [])),
},
```

```
1/3
1
1267650600228229401496703205376
0.75f
x is 3, a third is 1/3
True
```

1. `/ 1 3` stays exactly one third, and three thirds are exactly `1`.
2. `^ 2 100` is computed exactly, however many digits it has.
3. `Float` values are printed with their `f`. `Num` and `Float` do not mix: `+ 1 0.5f` is a type error.
4. `\(third)` inside text uses `display`, so the text has `1/3`, not `"1/3"`.

## 3. Functions

```
project { entry: Main.main, },

square: \x. * x x,
add: \x y. + x y,
inc: add 1,
area: \(w Num) (h Num). * w h,
main: [(square 7) (inc 41) (area 3 4) (square (inc 2))],
```

```
[49 42 12 9]
```

1. `\x. body` is a function of one argument; `\x y. body` takes two.
2. Giving fewer arguments makes a new function: `add 1` waits for the second number.
3. `(w Num)` gives the type of a parameter. Types are usually inferred, so this is optional.
4. Arguments that are themselves applications need parentheses: `square (inc 2)`.

`rana check` shows the inferred types:

```
Main.square: a -> a   ;; required implementations: *: a -> a -> a
Main.add: a -> a -> a   ;; required implementations: +: a -> a -> a
Main.inc: Num -> Num
Main.area: Num -> Num -> Num
Main.main: List Num
```

`square` works for any type that has `*` (both `Num` and `Float` do). A type annotation is a binding whose right side is a type, written before the definition. Functions are values, so a function can also take another function as an argument:

```
project { entry: Main.main, },

fact: Num -> Num,
fact: \n. case n
  | 0 -> 1
  | n -> * n (fact (- n 1)),

twice: \f x. f (f x),
main: [(fact 5) (twice (\x. * x 3) 2) (twice (+ 10) 0)],
```

```
[120 18 20]
```

1. `fact: Num -> Num,` says that `fact` takes a `Num` and gives a `Num`. The definition follows with the same name.
2. `fact` calls itself; recursion is the way to repeat (section 5 explains `case`).
3. `twice f x` applies `f` two times. `(+ 10)` is `+` with one argument given, so it is a function that adds 10.

## 4. Lists and pipelines

```
project { entry: Main.main, },

xs: [3 1 4 1 5 9 2 6],
main: [
  (List.sort xs)
  (map (\x. * x 10) xs)
  (filter (\x. > x 3) xs)
  [1 ..= 5]
  [1 .. 5]
],
```

```
[[1 1 2 3 4 5 6 9] [30 10 40 10 50 90 20 60] [4 5 9 6] [1 2 3 4 5] [1 2 3 4]]
```

1. Elements are separated by spaces, not commas. All elements have the same type.
2. `[a ..= b]` counts from `a` to `b`; `[a .. b]` stops before `b`.
3. `map`, `fold`, `filter`, `length` and `to-list` work on lists and other collections (`Array`, `Maybe`, `Set`, `Map`...), and `length` also on `Text`. `empty?`, `reverse`, `cat` (join two lists or texts), `flatten`, `collect` and `get-or` are common names too. Other functions for lists are in the namespace `List` (`List.sort`, `List.zip`); `rana doc --prelude` lists them with their types.

`x |> f` is `f x`, so a chain of steps reads from left to right:

```
project { entry: Main.main, },

total: xs |> filter (\x. = 0 (mod x 2)) |> map (\x. * x x) |> fold + 0,
xs: [1 ..= 10],
main: total,
```

```
220
```

A function that does one step and then another can be written as a lambda with `|>` inside. The next program uses one together with `fold` and a few more list functions:

```
project { entry: Main.main, },

words: ["pear" "fig" "apple" "kiwi"],
shout: \t. t |> Text.upper |> \u. "\(u)!",

main: do {
  Io.println (inspect (fold + 0 [1 2 3 4])),
  Io.println (inspect (length words)),
  Io.println (inspect (map length words)),
  Io.println (inspect (map shout words)),
  Io.println (inspect (map (\x. * x 2) (Some 21))),
  Io.println (inspect (List.zip [1 2 3] words)),
},
```

```
10
4
[4 3 5 4]
["PEAR!" "FIG!" "APPLE!" "KIWI!"]
Some 42
[(Pair 1 "pear") (Pair 2 "fig") (Pair 3 "apple")]
```

1. `fold f start xs` combines the elements with `f`, beginning with `start`: `+ (+ (+ (+ 0 1) 2) 3) 4`.
2. `shout` is `Text.upper` followed by adding `!`. There is no operator that joins two functions; write a lambda.
3. `map` on `Some 21` changes the value inside; on `None` it gives `None`.
4. `List.zip` pairs the elements of two lists and stops at the end of the shorter one.

Besides lists, the prelude has maps from keys to values (`Map`, written `%{key value ...}`), sets (`Set`) and arrays with fast access by position (`Array`):

```
project { entry: Main.main, },

prices: %{"apple" 120 "pear" 90},
tags: Set.of ["b" "a" "b"],
arr: Array.of [10 20 30],

main: do {
  Io.println (inspect (Map.get "pear" prices)),
  Io.println (inspect (Map.get "plum" prices)),
  Io.println (inspect (Map.insert "plum" 200 prices)),
  Io.println (inspect tags),
  Io.println (inspect (Array.get 1 arr)),
  Io.println (inspect (Array.get 5 arr)),
  Io.println (inspect [(length prices) (length tags) (length arr)]),
  Io.println (inspect (to-list (filter (\p. < p 100) prices))),
},
```

```
Some 90
None
%{"apple" 120 "pear" 90 "plum" 200}
Set.of ["a" "b"]
Some 20
None
[2 2 3]
[90]
```

1. A lookup that can miss gives a `Maybe` (section 7): `Map.get` of a missing key and `Array.get` past the end give `None`.
2. Values never change. `Map.insert` gives a new map, and `prices` stays as it was.
3. A set keeps each element once, in sorted order. Positions in an `Array` start at 0.
4. `length`, `filter` and `to-list` are the same names for every collection. On a `Map`, `filter` looks at the values and keeps their keys, and `to-list` gives the values in the order of the keys.

## 5. case and patterns

```
project { entry: Main.main, },

describe: \n. case n
  | 0 -> "zero"
  | 1 | 2 -> "small"
  | n if (< n 0) -> "negative"
  | _ -> "large",

length: \xs. case xs
  | [] -> 0
  | [_ ..rest] -> + 1 (length rest),

main: [(describe 0) (describe 2) (describe -5) (describe 10) (inspect (length [7 8 9]))],
```

```
["zero" "small" "negative" "large" "3"]
```

1. The arms are tried from top to bottom; the first that matches is used.
2. `| 1 | 2 ->` matches either pattern. `| n if condition ->` adds a guard.
3. `_` matches anything and binds nothing; a lower-case name matches anything and binds it.
4. List patterns: `[]`, `[x]`, `[x y]`, `[x ..rest]`, and from the back `[..init last]`.
5. Rana checks that every possible value is handled. A `case` over numbers needs a last arm like `| _ ->`.
6. There is no `if` expression. To choose between two values, use `case` on a `Bool`: `case (< x 0) | True -> a | False -> b`.
7. A `case` inside an arm of another `case` is written in parentheses.

The next program shows a pattern from the back of a list, `case` on a `Bool`, and a nested `case`:

```
project { entry: Main.main, },

last: List Num -> Maybe Num,
last: \xs. case xs
  | [] -> None
  | [..init x] -> Some x,

sign: \n. case (< n 0)
  | True -> "minus"
  | False -> "plus",

pairs: \xs. case xs
  | [a b ..rest] -> (case (< a b)
      | True -> "rising"
      | False -> "not rising")
  | _ -> "too short",

main: do {
  Io.println (inspect (last [1 2 3])),
  Io.println (inspect (last [])),
  Io.println (sign -4),
  Io.println (pairs [1 5 2]),
  Io.println (pairs [7]),
},
```

```
Some 3
None
minus
rising
too short
```

Without the parentheses around the inner `case`, the arm `| _ ->` would belong to the inner `case`. The annotation of `last` gives `last []` a type: without it, Rana cannot tell what kind of empty list `[]` is, and reports E0468.

## 6. Your own types

```
project { entry: Main.main, },

type Shape:
  | Circle Num
  | Rect Num Num
  derive = inspect,

area: Shape -> Num,
area: \s. case s
  | Circle r -> * 3 (* r r)
  | Rect w h -> * w h,

type User: | User (name Text) (age Num) derive = inspect,

rei: #record(User (name "rei") (age 20)),
older: #copy(User rei (age 21)),

main: [(inspect (area (Circle 1))) (inspect (area (Rect 2 5))) (User.name older) (inspect (User.age older)) (inspect (Rect 1 2))],
```

```
["3" "10" "rei" "21" "Main.Rect 1 2"]
```

1. `type Name: | Ctor fields | Ctor fields,` defines a sum type. Every constructor has `|` in front, also the first one.
2. `derive = inspect` creates `=` (equality) and `inspect` (printing) for the type. `derive` can also create `display` and `<`. `inspect` writes a constructor with its full name from the root, `Main.Rect 1 2`, so the text can be read back in any namespace; constructors of the prelude, such as `Some` and `Pair`, keep their short names.
3. Fields can have names: `(name Text)`. A named field that every constructor has gets an accessor, `User.name`.
4. `#record(User (name "rei") (age 20))` builds a value with named fields; `#copy(User rei (age 21))` copies one and changes some fields.
5. The only tuple type is `Pair a b`.

`derive <` orders the constructors in the order they are written. A hand-written `display @Type` decides how a value looks inside text:

```
project { entry: Main.main, },

type Size:
  | Small
  | Medium
  | Large
  derive = < inspect,

type Money: | Money Num,
display @Money: \(Money n). "\(n) yen",

main: do {
  Io.println (inspect (< Small Large)),
  Io.println (inspect (List.sort [Large Small Medium])),
  Io.println "price: \(Money 120)",
  Io.println (inspect (Pair "rei" 20)),
  Io.println (Pair.first (Pair "rei" 20)),
},
```

```
True
[Main.Small Main.Medium Main.Large]
price: 120 yen
Pair "rei" 20
rei
```

1. Because `Size` has `<`, `List.sort` can sort a list of sizes.
2. `"\(Money 120)"` uses `display @Money`. Section 11 explains the `@Type` form.
3. `Pair.first` and `Pair.second` take the two parts of a `Pair`.

Fields are evaluated only when they are needed. A `!` before the type of a field makes it strict: the field is evaluated as soon as the value is. This keeps a running total from piling up unevaluated sums:

```
project { entry: Main.main, },

type Stats: | Stats (count !Num) (total !Num) derive inspect,

add: \(Stats c t) x. Stats (+ c 1) (+ t x),
stats: fold add (Stats 0 0) [1 ..= 100000],

main: stats,
```

```
#record(Main.Stats (count 100000) (total 5000050000))
```

1. Without `!`, each `Stats` would hold `+ c 1` and `+ t x` unevaluated, and the final value would keep 100,000 pending additions.
2. `!` changes only when a field is evaluated: `=`, `inspect` and patterns are the same. Write `!(List Num)` for a type with arguments.

## 7. Maybe, Result and do

A function that can have no answer returns `Maybe`; one that can fail with a reason returns `Result`:

```
project { entry: Main.main, },

safe-div: Num -> Num -> Maybe Num,
safe-div: \a b. case b
  | 0 -> None
  | _ -> Some (/ a b),

parse-sum: Text -> Text -> Result Error Num,
parse-sum: \a b. do {
  x <- Text.to-num a,
  y <- Text.to-num b,
  pure (+ x y),
},

main: [
  (inspect (safe-div 10 4))
  (inspect (safe-div 1 0))
  (inspect (parse-sum "1" "2"))
  (inspect (parse-sum "1" "two"))
],
```

```
["Some 2.5" "None" "Ok 3" "Err InvalidNumber"]
```

1. `do { }` runs its lines in order. `x <- e,` takes the result of `e`; if `e` is `Err` (or `None` for `Maybe`), the whole `do` stops with it.
2. `x: e,` inside `do` is an ordinary binding. The last line is the value of the `do`.
3. `pure v` is a successful result.
4. `do` also works for lists and for effects (next sections). The type annotation of `parse-sum` tells Rana that this `do` is a `Result`; without it, a `do` is taken to be an effect computation.

The same `do` works for `Maybe` and for lists. A `do` for a list tries every element of every `<-`, and the functions in `Result` handle results without `do`:

```
project { entry: Main.main, },

first-even: List Num -> Maybe Num,
first-even: \xs. List.find (\x. = 0 (mod x 2)) xs,

sum-firsts: List Num -> List Num -> Maybe Num,
sum-firsts: \a b. do {
  x <- first-even a,
  y <- first-even b,
  pure (+ x y),
},

grid: List (Pair Num Text),
grid: do {
  n <- [1 2],
  c <- ["a" "b"],
  pure (Pair n c),
},

main: do {
  Io.println (inspect (sum-firsts [1 4] [3 6 8])),
  Io.println (inspect (sum-firsts [1 4] [3 5])),
  Io.println (inspect grid),
  Io.println (inspect (get-or 0 (Text.to-num "x"))),
  Io.println (inspect (Result.map-err (\e. "bad number") (Text.to-num "x"))),
},
```

```
Some 10
None
[(Pair 1 "a") (Pair 1 "b") (Pair 2 "a") (Pair 2 "b")]
0
Err "bad number"
```

1. `[3 5]` has no even number, so the second `<-` gets `None` and `sum-firsts` gives `None`.
2. `grid` combines every `n` with every `c`.
3. `get-or default r` gives the value of `Ok`, or `default` for `Err`. `Result.map-err f r` changes the error.

## 8. Input and output

```
project { entry: Main.main, },

main: do {
  Io.println "What is your name?",
  line <- Io.read-line,
  name: get-or "stranger" line,
  Io.println "Hello, \(name)! Your name has \(length name) characters.",
},
```

```bash
echo Rei | rana hello-name.rncl
```

```
What is your name?
Hello, Rei! Your name has 3 characters.
```

1. `Io.println "text"` does not print anything when it is evaluated. It is a value of type `Eff {Io} Unit`: a description of something to do. The description is carried out when it reaches the entry.
2. A `do` joins such computations. The type of `main` here is `Eff {Io} Unit` (also written `Io Unit`).
3. `Io.read-line` gives `None` at the end of input, so the program decides what to do then.
4. Lengths of text count characters as people see them: a flag emoji is one character.

`Io.read-lines` reads all remaining input as a list of lines, and `Io.args` gives the arguments after the file name:

```
project { entry: Main.main, },

main: do {
  lines <- Io.read-lines,
  Io.println "\(length lines) lines",
  Io.println (Text.join ", " (map Text.upper lines)),
  args <- Io.args,
  Io.println "arguments: \(inspect args)",
},
```

```bash
printf 'apple\npear\n' | rana count.rncl x y
```

```
2 lines
APPLE, PEAR
arguments: ["x" "y"]
```

## 9. Failure as an effect

`Eff {Io (Fail Error)} Num` is a computation that can do input and output (`Io`), can fail with an `Error` (`Fail Error`) and gives a `Num`:

```
project { entry: Main.main, },

read-number: Eff {Io (Fail Error)} Num,
read-number: do {
  line <- Io.read-line,
  s <- Fail.from-maybe (IoError "no input") line,
  n <- Text.to-num s,
  pure n,
},

main: do {
  n <- Fail.catch (\e. 0) read-number,
  Io.println "twice \(n) is \(* 2 n)",
},
```

With the input `21` it prints `twice 21 is 42`; with `abc` it prints `twice 0 is 0`.

1. In an effect `do`, `<-` on a `Result` turns `Err e` into the operation `Fail.fail e`.
2. `Fail.from-maybe err m` fails with `err` when `m` is `None`.
3. `Fail.catch handler computation` handles the failure, so `Fail Error` is no longer in the type of `main`.
4. The entry may only have `Io` left. If another effect can reach it, the check reports E0540.
5. Functions that read files or the environment fail with `Fail Error`, so they combine with `Fail.catch` and `Fail.to-result` in the same way.

The next program writes a file, then counts its lines and the lines of a file that does not exist:

```
project { entry: Main.main, },

count-lines: Text -> Eff {Io (Fail Error)} Num,
count-lines: \path. do {
  text <- Io.read-file path,
  pure (length (Text.lines text)),
},

main: do {
  Io.write-file "notes.txt" "one\ntwo\nthree\n" |> Fail.catch (\e. Unit),
  a <- Fail.to-result (count-lines "notes.txt"),
  b <- Fail.to-result (count-lines "missing.txt"),
  Io.println (inspect a),
  Io.println (inspect b),
  n <- Fail.catch (\e. -1) (count-lines "missing.txt"),
  Io.println "lines: \(n)",
},
```

```
Ok 3
Err (FileNotFound "missing.txt")
lines: -1
```

1. `Fail.to-result c` runs `c` and gives `Ok` with its result, or `Err` with the error it failed with. The program can then look at the error with `case`.
2. `Fail.catch` replaces a failure with a value. For `Io.write-file`, whose result is `Unit`, the handler gives `Unit` and so ignores a failed write.

## 10. Your own effects

An effect is a set of operations whose meaning is given by a handler:

```
project { entry: Main.main, },

effect Ask a { ask: Unit -> a, },

greet: do {
  name <- Ask.ask Unit,
  pure "hello, \(name)",
},

main: do {
  a: Eff.run (handle greet
    | Ask.ask _ -> resume "rei"),
  b: Eff.run (handle greet
    | Ask.ask _ -> resume "mai"),
  Io.println a,
  Io.println b,
},
```

```
hello, rei
hello, mai
```

1. `effect Ask a { ask: Unit -> a, }` declares the operation `Ask.ask`.
2. `handle computation | Effect.op patterns -> body` runs the computation; when it performs `Ask.ask`, the arm runs.
3. `resume v` continues the computation with `v` as the result of the operation. An arm that does not call `resume` ends the computation with the arm's value.
4. `Eff.run` takes the result of a computation that has no effects left.
5. The same `greet` gives different results under different handlers. This is how tests can replace input and output: `Test.run-io` runs a computation with given input lines and collects what it prints.

An arm without `resume` stops the computation, and an arm `| pure x ->` changes the final result. `Test.run-io` handles `Io` in the same way, without real input and output:

```
project { entry: Main.main, },

effect Ask a { ask: Unit -> a, },

greet: Eff {(Ask Text)} Text,
greet: do {
  name <- Ask.ask Unit,
  pure "hello, \(name)",
},

refuse: handle greet
  | Ask.ask _ -> "nobody to greet",

shout: handle greet
  | Ask.ask _ -> resume "rei"
  | pure s -> Text.upper s,

hello: Eff {Io} Unit,
hello: do {
  line <- Io.read-line,
  Io.println "hello, \(get-or "stranger" line)",
},

main: do {
  Io.println (Eff.run refuse),
  Io.println (Eff.run shout),
  Io.println (inspect (Test.run-io ["mai"] hello)),
},
```

```
nobody to greet
HELLO, REI
Pair ["hello, mai"] Unit
```

1. In `refuse`, the arm gives `"nobody to greet"` and the rest of `greet` never runs.
2. In `shout`, `greet` continues with `"rei"`, and its result `"hello, rei"` goes to the `pure` arm.
3. An arm gives a plain value, not `pure value`: Rana wraps it.
4. `Test.run-io ["mai"] hello` gives a `Pair` of the printed lines and the result of `hello`.
5. The annotation `Eff {(Ask Text)} Text` fixes the type of the answer to `Text`. Effect names with arguments are written in parentheses inside `{ }`.

## 11. Namespaces and implementations per type

```
project { entry: Main.main, },

Geo: {
  type Point: | Point Num Num,

  inspect @Point: \(Point x y). "(\(x), \(y))",

  dist2: Point -> Point -> Num,
  dist2: \(Point a b) (Point c d). + (_sq (- a c)) (_sq (- b d)),

  _sq: \x. * x x,
},

main: [(inspect (Geo.Point 1 2)) (inspect (Geo.dist2 (Geo.Point 0 0) (Geo.Point 3 4)))],
```

```
["(1, 2)" "25"]
```

1. `Name: { ... },` is a namespace. Outside it, its names are written `Geo.dist2`. Names starting with `_` are private to the namespace.
2. Bindings directly in a file, outside any namespace, belong to `Main`.
3. `inspect @Point: ...` is the implementation of `inspect` for `Point`. Names like `inspect`, `display`, `=`, `<`, `+` and `map` have one implementation per type, chosen from the types at each use.
4. `\(Point x y).` takes the argument apart with a pattern. This only works when the type has one constructor.

The files of a program can be split freely: `rana` with a folder reads every `.rncl` file in it.

Namespaces can be nested, and a binding whose value is a namespace gives it a shorter name. An implementation of `=` decides when two values are equal:

```
project { entry: Main.main, },

Geo: {
  type Point: | Point Num Num,

  = @Point: \(Point a b) (Point c d). and (= a c) (= b d),

  Shapes: {
    origin: (Point 0 0),
    unit-x: (Point 1 0),
  },
},

Main: {
  S: Geo.Shapes,
  main: do {
    Io.println (inspect (= S.origin S.unit-x)),
    Io.println (inspect (= S.origin (Geo.Point 0 0))),
    Io.println (inspect (List.contains? S.unit-x [S.origin S.unit-x])),
  },
},
```

```
False
True
True
```

1. `Geo.Shapes` is a namespace inside `Geo`. Inside `Geo`, its names are `Shapes.origin`; outside, `Geo.Shapes.origin`.
2. `S: Geo.Shapes,` lets `Main` write `S.origin`.
3. `Main: { ... },` can be written explicitly; it is the same namespace as the bindings outside any namespace.
4. `List.contains?` uses `=`, so it works for `Point` once `Point` has `=`.

A declaration can have more than one hole. Each implementation then names a type for every hole, in the order the holes appear:

```
project { entry: Main.main, },

convert: _a -> _b,
convert @Num @Text: \n. "#\(n)",
convert @Text @Num: \s. get-or 0 (Text.to-num s),

label: Text,
label: convert 7,
count: Num,
count: convert "41",

main: [label (display (+ count 1)) (convert @Num @Text 3)],
```

```
["#7" "42" "#3"]
```

1. The types of both holes choose the implementation: `label` must be `Text`, so `convert 7` is `convert @Num @Text`.
2. At a use, write `@` for every hole or for none. If a hole is not decided by the end of the definition, it is an error: `display (convert 7)` does not say which type to convert to.

## 12. Values chosen by what they can do

A list holds values of one type. When the values have different types but can all do the same things, write the type as `(has ...)` with the names they need:

```
project { entry: Main.main, },

Shape: {
  type Circle: | Circle Num,
  type Rect: | Rect Num Num,

  area: _a -> Num,
  area @Circle: \(Circle r). * 3 (* r r),
  area @Rect: \(Rect w h). * w h,

  display @Circle: \(Circle r). "circle \(r)",
  display @Rect: \(Rect w h). "rect \(w)x\(h)",
},

shapes: List (has Shape.area display),
shapes: [(Shape.Circle 2) (Shape.Rect 3 4) (Shape.Circle 1)],

main: do {
  Io.println (inspect (map Shape.area shapes)),
  Io.println (Text.join ", " (map display shapes)),
},
```

```
[12 12 3]
circle 2, rect 3x4, circle 1
```

1. `(has Shape.area display)` is the type of a value of any type that has an implementation of `Shape.area` and of `display`. Only those names can be used on it.
2. A value becomes `(has ...)` only where the type is written: here the annotation of `shapes`. Each element keeps its own implementations, chosen when it is put in the list.
3. A name can be listed when its type has the hole `_a` once as a whole argument and not in the result, like `area: _a -> Num`. `=` and `<` take two values of the same type, so they cannot be listed.
4. If an element has no implementation of a listed name, the error is at that element.

A parameter can have a `(has ...)` type too; each argument is wrapped where it is passed:

```
project { entry: Main.main, },

describe: (has display) -> Text,
describe: \x. "<\(display x)>",

main: do {
  Io.println (describe 42),
  Io.println (describe "hi"),
  Io.println (describe True),
},
```

```
<42>
<hi>
<True>
```

A program can use namespaces from other folders. `libs` in `project { }` lists them, starting from the folder of the file with `project { }`:

```
;; app/main.rncl, next to the folder geo-lib
project { entry: Main.main, libs: ["../geo-lib"], },
```

1. Every `.rncl` file directly in a library folder is read. It can only have namespaces such as `Geo: { ... },`.
2. The `libs` of a library are not read, and two libraries cannot bind the same namespace.

## 13. Tests

```
project { entry: Main.main, },

fact: Num -> Num,
fact: \n. case n
  | 0 -> 1
  | n -> * n (fact (- n 1)),

fact-5: Test.eq "fact 5 is 120" (fact 5) 120,
fact-0: Test.check "fact 0 is 1" (= (fact 0) 1),

main: fact 20,
```

```bash
rana test facts.rncl
```

```
ok   Main.fact-5
ok   Main.fact-0
;; tests: 2, passed: 2
```

1. Every definition of type `Test` is a test. `Test.eq name actual expected` compares two values; `Test.check name bool` checks a condition.
2. `rana test` exits with 1 when a test fails and with 3 when a test stops with a runtime error. The other tests still run.

A function that prints and reads is tested with `Test.run-io` (section 10). A failing test shows the actual and the expected value:

```
project { entry: Main.main, },

greet: Eff {Io} Unit,
greet: do {
  line <- Io.read-line,
  Io.println "hello, \(get-or "stranger" line)",
},

greet-rei: Test.eq "greets by name" (Test.run-io ["rei"] greet) (Pair ["hello, rei"] Unit),
greet-none: Test.eq "no input" (Test.run-io [] greet) (Pair ["hello, stranger"] Unit),
wrong: Test.eq "a wrong expectation" (+ 1 1) 3,

main: greet,
```

```bash
rana test greet.rncl
```

```
ok   Main.greet-rei
ok   Main.greet-none
FAIL Main.wrong: a wrong expectation: actual 2, expected 3
;; tests: 3, passed: 2
```

`rana test` exits with 1 here because `wrong` fails.

## 14. Reading error messages

Errors have the form `file:line:col: kind [code]: text`, followed by the line and a `^` under the position. The code is listed with its text in [errors.md](errors.md). For example, `rana check` of this program:

```
main: + 1 "two",
```

prints

```
add.rncl:1:11: type error [E0403]: the argument type does not match: where `Num` is expected, a value of type `Text` cannot be used
  main: + 1 "two",
            ^
```

The `^` points at `"two"`: `+ 1` fixed the type to `Num`, so a `Text` cannot be the second argument. Some messages that beginners meet often:

1. `expected `,` here (every item of a block, including the last one, ends with `,`)` (E0119): add the `,` at the end of the item.
2. `` `+` is written before its arguments: `+ a b`, not `a + b` `` (E0550): Rana writes the function first.
3. `the elements of a list must have the same type` (E0548): a list holds one type of value. To keep two kinds of values together, define a sum type or use `Pair`.
4. `` `f` takes 1 argument, but 2 are given `` (E0547): an argument too many, or two arguments that should be one application in parentheses (`f (g x)` instead of `f g x`).
5. `` `case` does not handle the case `B` `` (E0497): add an arm for `B`, or a last arm `| _ ->`.
6. `` `inspect` has no implementation for the type `Eff ...` `` (E0552): an effect computation is not its result. Take the result with `<-` inside a `do`.
7. Words from other languages such as `let`, `return` or `true` give a hint about what to write instead (E0546).
8. `` the name `fatc` is not defined (did you mean `fact`?) `` (E0553): a misspelled name; the suggestion is the closest defined name.
9. `` `inspect` has no implementation for the function type `Num -> Num` `` (E0554): an argument is missing, so the value is still a function.

## 15. Writing fast programs

Rana evaluates lazily: an argument is computed when it is first needed, and only once. This makes infinite lists like `List.iterate` possible, but it also means that a loop that only builds up an unevaluated sum keeps every step in memory. Some habits:

1. In a loop with an accumulator, evaluate the accumulator in each step with `strict acc next`: `strict a b` evaluates `a` and then gives `b`.

   ```
   sum-to: \n acc. strict acc (case n
     | 0 -> acc
     | _ -> sum-to (- n 1) (+ acc n)),
   ```

2. `strict` evaluates a value only as far as its outermost constructor. When the accumulator is a record, a list or another constructor whose fields keep growing, use `strict-deep`: it evaluates the whole value, including the fields inside constructors, and gives it back. It does not evaluate the bodies of functions.

   ```
   type P: | P Num Num,
   step: \n p. strict (strict-deep p) (case n
     | 0 -> p
     | _ -> case p | P x y -> step (- n 1) (P (+ x y) (- y 1))),
   ```

   `strict-deep` never finishes on data without an end, such as `List.iterate (+ 1) 0`, or on a value made by referring to itself, such as `ones: Cons 1 ones`: use it only on values that you know are finite.
3. Prefer the library functions (`fold`, `List.sum`, `length`, `List.sort`, `map`, `filter`) to hand-written recursion: many of them are built into Rana.
4. A recursive call in the last position of a function (or of a `case` arm) does not use stack.
5. `case` with constructor patterns such as `| [] ->` and `| [x ..rest] ->` inspects the value once, however many arms there are.
6. `rana check` shows when a function takes an implementation as a hidden argument (`;; required implementations`). Giving the function a type annotation with concrete types removes that cost.

The next program puts the loops of points 1 and 2 together with an infinite list. It finishes in well under a second; without `strict` and `strict-deep`, it would keep a million unevaluated additions in memory:

```
project { entry: Main.main, },

sum-to: \n acc. strict acc (case n
  | 0 -> acc
  | _ -> sum-to (- n 1) (+ acc n)),

type P: | P Num Num derive inspect,
step: \n p. strict (strict-deep p) (case n
  | 0 -> p
  | _ -> case p | P x y -> step (- n 1) (P (+ x y) (- y 1))),

naturals: List.iterate (+ 1) 0,

main: do {
  Io.println (inspect (sum-to 1000000 0)),
  Io.println (inspect (step 100000 (P 0 0))),
  Io.println (inspect (List.take 5 naturals)),
},
```

```
500000500000
Main.P -4999950000 -100000
[0 1 2 3 4]
```

`List.take 5 naturals` computes only the five elements it needs, so the infinite list is no problem here.
